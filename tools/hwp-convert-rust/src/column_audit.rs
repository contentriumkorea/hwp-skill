//! Compare supported HWP column transitions and their paragraph anchors.
use crate::paragraph_audit::attribute;
use quick_xml::{events::Event, Reader};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Column {
    pub paragraph: usize,
    pub in_cell: bool,
    pub count: u16,
    pub gap: u16,
    pub widths: Vec<(u16, u16)>,
    pub line: Option<Line>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Line {
    pub kind: String,
    pub width: String,
    pub color: String,
}

fn begins_with_column_marker(text: &[u8]) -> bool {
    let mut at = 0;
    while at + 16 <= text.len() && text[at..at + 2] == [2, 0] && text[at + 14..at + 16] == [2, 0] {
        match &text[at + 2..at + 6] {
            b"dloc" => return true,
            b"dces" => at += 16,
            _ => return false,
        }
    }
    false
}

pub(crate) fn native(bytes: &[u8]) -> Result<Vec<Column>, String> {
    let mut at = 0usize;
    let mut para = None;
    let mut text_marker = false;
    let mut out: Vec<Column> = Vec::new();
    let mut cell_header = false;
    let mut in_cell = false;
    let mut paragraph_level = None;
    let mut manuscript = false;
    while at < bytes.len() {
        let get = |p: usize| -> Result<u32, String> {
            Ok(u32::from_le_bytes(
                bytes
                    .get(p..p + 4)
                    .ok_or("Truncated HWP column record")?
                    .try_into()
                    .unwrap(),
            ))
        };
        let word = get(at)?;
        at += 4;
        let tag = word & 0x3ff;
        let level = (word >> 10) & 0x3ff;
        let mut len = (word >> 20) as usize;
        if len == 0xfff {
            len = get(at)? as usize;
            at += 4;
        }
        let end = at
            .checked_add(len)
            .filter(|x| *x <= bytes.len())
            .ok_or("HWP column record exceeds stream")?;
        let p = &bytes[at..end];
        at = end;
        if tag == 0x47 && crate::master::grid_flag(p) {
            // In a manuscript the section's ordinary first column control
            // follows its complete nested master list, not its last cell.
            crate::master::source(bytes)?;
            manuscript = true;
        }
        if manuscript && level >= 2 {
            continue;
        }
        let previous_cell_header = cell_header;
        cell_header = tag == 0x48 && level == 2 && len == 47;
        if tag == 0x42 {
            para = Some(para.map_or(0, |n: usize| n + 1));
            paragraph_level = Some(level);
            in_cell = level == 2 && previous_cell_header;
            text_marker = false;
        } else if tag == 0x43 {
            text_marker = if in_cell {
                level == 3 && p.starts_with(b"\x02\0dloc\0\0\0\0\0\0\0\0\x02\0")
            } else {
                level == 1 && paragraph_level == Some(0) && begins_with_column_marker(p)
            };
        } else if tag == 0x47 && p.starts_with(b"dloc") {
            let paragraph = para.ok_or("HWP column has no paragraph")?;
            if in_cell && (level != 3 || p != b"dloc\x04\x10\0\0\0\0\0\0\0\0\0\0") {
                return Err("Unsupported HWP cell column definition".into());
            }
            if (!in_cell && level != 1)
                || !text_marker
                || p.len() < 16
                || out.last().is_some_and(|c| c.paragraph == paragraph)
            {
                return Err("Unsupported HWP column anchor".into());
            }
            let props = u16::from_le_bytes([p[4], p[5]]);
            let count = (props >> 2) & 255;
            let gap = u16::from_le_bytes([p[6], p[7]]);
            if count == 0 || count > 16 {
                return Err("Unsupported HWP column definition".into());
            }
            let mut widths = Vec::new();
            let line_start =
                if props == (0x1000 | (count << 2)) && p.len() == 16 && p[8..10] == [0, 0] {
                    10
                } else if props == count << 2
                    && count == 2
                    && gap == 0
                    && p.len() == 22
                    && p[14..16] == [0, 0]
                {
                    let first = u16::from_le_bytes([p[8], p[9]]);
                    let between = u16::from_le_bytes([p[10], p[11]]);
                    let second = u16::from_le_bytes([p[12], p[13]]);
                    if first == 0 || second == 0 {
                        return Err("Invalid HWP column width".into());
                    }
                    widths.push((first, between));
                    widths.push((second, 0));
                    16
                } else {
                    return Err("Unsupported HWP column definition".into());
                };
            let line = match (
                p[line_start],
                p[line_start + 1],
                &p[line_start + 2..line_start + 6],
            ) {
                (0, 0, [0, 0, 0, 0]) => None,
                (kind, width, [r, g, b, 0]) if count > 1 => {
                    let (kind, width) = match (kind, width) {
                        (4, 6) => ("DASH_DOT", "0.4 mm"),
                        (4, 1) => ("DASH_DOT", "0.12 mm"),
                        (8, 9) => ("DOUBLE_SLIM", "0.7 mm"),
                        _ => return Err("Unsupported HWP column separator".into()),
                    };
                    Some(Line {
                        kind: kind.into(),
                        width: width.into(),
                        color: format!("#{r:02X}{g:02X}{b:02X}"),
                    })
                }
                _ => return Err("Unsupported HWP column separator".into()),
            };
            if !widths.is_empty() && line.is_some() {
                return Err("Unsupported unequal-column separator".into());
            }
            out.push(Column {
                paragraph,
                in_cell,
                count,
                gap,
                widths,
                line,
            });
            text_marker = false;
        }
    }
    if out.is_empty() || out[0].paragraph != 0 || out[0].in_cell {
        return Err("Missing initial HWP column definition".into());
    }
    Ok(out)
}

pub(crate) fn xml(bytes: &[u8]) -> Result<Vec<Column>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut depth = 0usize;
    let mut p_count = 0usize;
    let mut cells = Vec::new();
    let mut paragraphs: Vec<(usize, usize, bool)> = Vec::new();
    let mut active: Option<(usize, usize, bool)> = None;
    let mut out: Vec<Column> = Vec::new();
    loop {
        let ev = reader.read_event().map_err(|_| "Invalid HWPX column XML")?;
        match ev {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(ev, Event::Empty(_));
                match e.local_name().as_ref() {
                    "tc" if !empty && active.is_none() => cells.push((depth, p_count)),
                    "p" => {
                        if empty {
                            return Err("Empty HWPX paragraph".into());
                        }
                        paragraphs.push((p_count, depth, false));
                        p_count += 1;
                    }
                    "colPr" => {
                        let (paragraph, _, visible) =
                            *paragraphs.last().ok_or("HWPX column has no paragraph")?;
                        if visible {
                            return Err("HWPX column follows paragraph content".into());
                        }
                        if active.is_some()
                            || attribute(e, "type")? != "NEWSPAPER"
                            || attribute(e, "layout")? != "LEFT"
                        {
                            return Err("Unsupported HWPX column definition".into());
                        }
                        let equal = attribute(e, "sameSz")?;
                        if equal != "0" && equal != "1" {
                            return Err("Unsupported HWPX column sizing".into());
                        }
                        let count = attribute(e, "colCount")?
                            .parse::<u16>()
                            .map_err(|_| "Invalid HWPX column count")?;
                        let gap = attribute(e, "sameGap")?
                            .parse::<u16>()
                            .map_err(|_| "Invalid HWPX column gap")?;
                        if count == 0
                            || count > 16
                            || out.last().is_some_and(|c| c.paragraph == paragraph)
                        {
                            return Err("Unsupported HWPX column count or anchor".into());
                        }
                        if equal == "0" && (count != 2 || gap != 0 || empty) {
                            return Err("Unsupported HWPX column sizing".into());
                        }
                        let in_cell = !cells.is_empty();
                        if cells.last().is_some_and(|(_, first)| *first != paragraph) {
                            return Err(
                                "HWPX cell column reset must start its first paragraph".into()
                            );
                        }
                        out.push(Column {
                            paragraph,
                            in_cell,
                            count,
                            gap,
                            widths: Vec::new(),
                            line: None,
                        });
                        if !empty {
                            active = Some((out.len() - 1, depth, equal == "0"));
                        }
                    }
                    "colSz" if active.is_some() => {
                        let (i, d, unequal) = active.unwrap();
                        if !unequal
                            || depth != d + 1
                            || !empty
                            || out[i].widths.len() >= 2
                            || out[i].line.is_some()
                        {
                            return Err("Invalid HWPX column width".into());
                        }
                        let width = attribute(e, "width")?
                            .parse::<u16>()
                            .map_err(|_| "Invalid HWPX column width")?;
                        let gap = attribute(e, "gap")?
                            .parse::<u16>()
                            .map_err(|_| "Invalid HWPX column gap")?;
                        if width == 0 || (out[i].widths.len() == 1 && gap != 0) {
                            return Err("Invalid HWPX column width".into());
                        }
                        out[i].widths.push((width, gap));
                    }
                    "colLine" if active.is_some() => {
                        let (i, d, _) = active.unwrap();
                        if depth != d + 1 || !empty || out[i].line.is_some() {
                            return Err("Invalid HWPX column separator".into());
                        }
                        out[i].line = Some(Line {
                            kind: attribute(e, "type")?,
                            width: attribute(e, "width")?,
                            color: attribute(e, "color")?,
                        });
                    }
                    "t" | "tbl" | "pic" | "equation" | "container" | "line" | "rect"
                    | "ellipse" | "polygon" | "arc" | "curve" | "textart" => {
                        if active.is_some() {
                            return Err("Unsupported HWPX column child".into());
                        }
                        if let Some(current) = paragraphs.last_mut() {
                            current.2 = true;
                        }
                    }
                    _ if active.is_some() => return Err("Unsupported HWPX column child".into()),
                    _ => {}
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX column nesting")?;
                if e.local_name().as_ref() == "colPr" {
                    let (i, d, unequal) = active.take().ok_or("Invalid HWPX column closure")?;
                    if d != depth || (unequal && out[i].widths.len() != 2) {
                        return Err("Invalid HWPX column closure".into());
                    }
                } else if e.local_name().as_ref() == "tc" {
                    if cells.pop().is_none_or(|(d, _)| d != depth) {
                        return Err("Invalid HWPX cell closure".into());
                    }
                } else if e.local_name().as_ref() == "p" {
                    if paragraphs.pop().is_none_or(|(_, d, _)| d != depth) {
                        return Err("Invalid HWPX paragraph closure".into());
                    }
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || !cells.is_empty() || !paragraphs.is_empty() || active.is_some() {
        return Err("Incomplete HWPX column XML".into());
    }
    Ok(out)
}

pub(crate) fn compare_section(source: &[u8], target: &[u8]) -> Result<(), String> {
    let mut expected = native(source)?;
    if expected.len() == 1
        && expected[0].paragraph == 0
        && target.windows(14).any(|s| s == b"<hp:masterPage")
        && crate::master::source(source)?.has_column()
    {
        let mut col = expected[0].clone();
        col.paragraph = 1;
        expected.push(col);
    }
    if expected != xml(target)? {
        return Err("HWP and HWPX column definitions differ".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn record(tag: u32, level: u32, payload: &[u8]) -> Vec<u8> {
        let mut out = (tag | (level << 10) | ((payload.len() as u32) << 20))
            .to_le_bytes()
            .to_vec();
        out.extend_from_slice(payload);
        out
    }
    fn section() -> Vec<u8> {
        let mut out = Vec::new();
        for (count, gap, line) in [(1u16, 0u16, false), (2, 2268, true), (1, 2268, false)] {
            out.extend(record(0x42, 0, &[]));
            out.extend(record(0x43, 1, b"\x02\0dloc\0\0\0\0\0\0\0\0\x02\0"));
            let mut ctrl = Vec::from(&b"dloc"[..]);
            ctrl.extend_from_slice(&(0x1000u16 | (count << 2)).to_le_bytes());
            ctrl.extend_from_slice(&gap.to_le_bytes());
            ctrl.extend_from_slice(&[0, 0]);
            if line {
                ctrl.extend_from_slice(&[4, 6, 0, 255, 0, 0]);
            } else {
                ctrl.extend_from_slice(&[0; 6]);
            }
            out.extend(record(0x47, 1, &ctrl));
        }
        out
    }
    #[test]
    fn verifies_every_column_transition_and_anchor() {
        let source = section();
        let xml=br##"<sec><p><run><colPr type="NEWSPAPER" layout="LEFT" colCount="1" sameSz="1" sameGap="0"/></run></p><p><run><colPr type="NEWSPAPER" layout="LEFT" colCount="2" sameSz="1" sameGap="2268"><colLine type="DASH_DOT" width="0.4 mm" color="#00FF00"/></colPr></run></p><p><run><colPr type="NEWSPAPER" layout="LEFT" colCount="1" sameSz="1" sameGap="2268"/></run></p></sec>"##;
        compare_section(&source, xml).unwrap();
        for (a, b) in [
            ("sameGap=\"2268\"", "sameGap=\"0\""),
            ("#00FF00", "#FF0000"),
            ("colCount=\"2\"", "colCount=\"3\""),
        ] {
            let changed = String::from_utf8(xml.to_vec()).unwrap().replacen(a, b, 1);
            assert!(compare_section(&source, changed.as_bytes()).is_err());
        }
        let missing = String::from_utf8(xml.to_vec()).unwrap().replace(
            "<colLine type=\"DASH_DOT\" width=\"0.4 mm\" color=\"#00FF00\"/>",
            "",
        );
        assert!(compare_section(&source, missing.as_bytes()).is_err());
        let child = String::from_utf8(xml.to_vec()).unwrap().replace(
            "<colLine type=\"DASH_DOT\" width=\"0.4 mm\" color=\"#00FF00\"/>",
            "<t>text</t><colLine type=\"DASH_DOT\" width=\"0.4 mm\" color=\"#00FF00\"/>",
        );
        assert!(compare_section(&source, child.as_bytes()).is_err());
        let late = String::from_utf8(xml.to_vec()).unwrap().replacen(
            "<colPr type=\"NEWSPAPER\" layout=\"LEFT\" colCount=\"2\"",
            "<t>text</t><colPr type=\"NEWSPAPER\" layout=\"LEFT\" colCount=\"2\"",
            1,
        );
        assert!(compare_section(&source, late.as_bytes()).is_err());
    }
    #[test]
    fn verifies_unequal_two_column_widths_and_gaps() {
        let mut source = section();
        source.extend(record(0x42, 0, &[]));
        source.extend(record(0x43, 1, b"\x02\0dloc\0\0\0\0\0\0\0\0\x02\0"));
        let mut data = Vec::from(&b"dloc\x08\0\0\0"[..]);
        for n in [10339u16, 1747, 20682, 0, 0, 0, 0] {
            data.extend(n.to_le_bytes());
        }
        source.extend(record(0x47, 1, &data));
        let parsed = native(&source).unwrap();
        assert_eq!(
            parsed.last().unwrap().widths,
            vec![(10339, 1747), (20682, 0)]
        );
        let target=br##"<sec><p><run><colPr type="NEWSPAPER" layout="LEFT" colCount="1" sameSz="1" sameGap="0"/></run></p><p><run><colPr type="NEWSPAPER" layout="LEFT" colCount="2" sameSz="1" sameGap="2268"><colLine type="DASH_DOT" width="0.4 mm" color="#00FF00"/></colPr></run></p><p><run><colPr type="NEWSPAPER" layout="LEFT" colCount="1" sameSz="1" sameGap="2268"/></run></p><p><run><colPr type="NEWSPAPER" layout="LEFT" colCount="2" sameSz="0" sameGap="0"><colSz width="10339" gap="1747"/><colSz width="20682" gap="0"/></colPr></run></p></sec>"##;
        compare_section(&source, target).unwrap();
        for (from, to) in [
            ("10339", "10340"),
            ("1747", "1746"),
            ("gap=\"0\"/>", "gap=\"1\"/>"),
        ] {
            let mutated = String::from_utf8(target.to_vec())
                .unwrap()
                .replacen(from, to, 1);
            assert!(compare_section(&source, mutated.as_bytes()).is_err());
        }
        data[14] = 1;
        let mut bad = source.clone();
        let len = bad.len();
        bad[len - 22..].copy_from_slice(&data);
        assert!(native(&bad).is_err());
    }
}
