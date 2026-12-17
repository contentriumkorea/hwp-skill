//! Compare font resources at each visible UTF-16 text position.
use crate::{
    font_resources::{self, Font},
    paragraph_audit::{id, records},
};
use quick_xml::{events::Event, Reader, XmlVersion};
use std::collections::HashMap;

#[derive(Default)]
struct SourcePara<'a> {
    text: Option<&'a [u8]>,
    runs: Option<&'a [u8]>,
}

fn position_map(bytes: &[u8]) -> Result<(Vec<usize>, usize), String> {
    if bytes.len() % 2 != 0 {
        return Err("Invalid HWP paragraph text".into());
    }
    let mut map = vec![0usize; bytes.len() / 2 + 1];
    let mut pos = 0usize;
    let mut visible = 0usize;
    while pos < bytes.len() / 2 {
        let code = u16::from_le_bytes([bytes[2 * pos], bytes[2 * pos + 1]]);
        let count = if matches!(code, 1..=9 | 11 | 12 | 14..=23) {
            8
        } else {
            1
        };
        if pos + count > bytes.len() / 2 {
            return Err("Truncated HWP text control".into());
        }
        for i in 0..count {
            map[pos + i] = visible;
        }
        if code >= 32 || matches!(code, 9 | 10 | 24 | 30 | 31) {
            visible += 1;
        }
        pos += count;
        map[pos] = visible;
    }
    Ok((map, visible))
}

fn native_paragraphs(bytes: &[u8]) -> Result<Vec<(usize, Vec<(usize, u32)>, bool)>, String> {
    let mut paras: Vec<SourcePara> = Vec::new();
    for (tag, payload) in records(bytes)? {
        match tag {
            0x42 => {
                if paras.len() >= 1_000_000 {
                    return Err("Too many HWP paragraphs".into());
                }
                paras.push(SourcePara::default());
            }
            0x43 | 0x44 => {
                let p = paras
                    .last_mut()
                    .ok_or("HWP font record without paragraph")?;
                let slot = if tag == 0x43 {
                    &mut p.text
                } else {
                    &mut p.runs
                };
                if slot.replace(payload).is_some() {
                    return Err("Duplicate HWP font record".into());
                }
            }
            _ => {}
        }
    }
    let mut out = Vec::new();
    for p in paras {
        let text = p.text.unwrap_or(&[]);
        let begins_with_object = text
            .get(..2)
            .is_some_and(|b| matches!(u16::from_le_bytes([b[0], b[1]]), 11 | 12));
        let (map, len) = position_map(text)?;
        let bytes = p.runs.ok_or("Missing HWP font runs")?;
        if bytes.len() % 8 != 0 || bytes.is_empty() {
            return Err("Invalid HWP font runs".into());
        }
        let mut runs = Vec::new();
        let mut previous = 0usize;
        for (i, chunk) in bytes.chunks_exact(8).enumerate() {
            let start = u32::from_le_bytes(chunk[..4].try_into().unwrap()) as usize;
            let style = u32::from_le_bytes(chunk[4..8].try_into().unwrap());
            if (i == 0 && start != 0) || (i > 0 && start < previous) || start >= map.len() {
                return Err("Invalid HWP font run position".into());
            }
            previous = start;
            runs.push((map[start], style));
        }
        out.push((len, runs, begins_with_object));
    }
    Ok(out)
}

#[derive(Default)]
struct XmlPara {
    inline: bool,
    fonts: Vec<u32>,
    len: usize,
    runs: Vec<(usize, u32)>,
}

// Report property names only: font names and document text can be private.
fn font_differences(a: &Font, b: &Font) -> Vec<&'static str> {
    let mut fields = Vec::new();
    macro_rules! check {
        ($field:ident) => {
            if a.$field != b.$field {
                fields.push(stringify!($field));
            }
        };
    }
    check!(names);
    check!(height);
    check!(bold);
    check!(italic);
    check!(effects);
    check!(text_color);
    check!(shade_color);
    check!(underline);
    check!(strikeout);
    check!(ratio);
    check!(spacing);
    check!(relative);
    check!(offset);
    fields
}

fn xml_paragraphs(bytes: &[u8]) -> Result<Vec<XmlPara>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut paras: Vec<XmlPara> = Vec::new();
    let mut stack: Vec<(usize, usize)> = Vec::new();
    let mut depth = 0usize;
    let mut text_depth = 0usize;
    loop {
        let event = reader
            .read_event()
            .map_err(|_| "Invalid HWPX section XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                let local = e.local_name();
                if local.as_ref() == "p" {
                    if paras.len() >= 1_000_000 {
                        return Err("Too many HWPX paragraphs".into());
                    }
                    paras.push(XmlPara::default());
                    if !empty {
                        stack.push((paras.len() - 1, depth));
                    }
                } else if local.as_ref() == "run"
                    && stack.last().is_some_and(|(_, parent)| depth == *parent + 1)
                {
                    let p = &mut paras[stack.last().unwrap().0];
                    p.runs.push((p.len, id(e, "charPrIDRef")?));
                } else if !stack.is_empty()
                    && matches!(
                        local.as_ref(),
                        "compose" | "dutmal" | "indexmark" | "bookmark" | "autoNum" | "fieldBegin"
                    )
                {
                    paras[stack.last().unwrap().0].inline = true;
                } else if local.as_ref() == "charPr" && !stack.is_empty() {
                    let font = id(e, "prIDRef")?;
                    if font != u32::MAX {
                        paras[stack.last().unwrap().0].fonts.push(font);
                    }
                } else if local.as_ref() == "t" && !stack.is_empty() && !empty {
                    text_depth += 1;
                } else if text_depth > 0
                    && !stack.is_empty()
                    && empty
                    && matches!(
                        local.as_ref(),
                        "tab" | "lineBreak" | "nbSpace" | "fwSpace" | "hypen"
                    )
                {
                    paras[stack.last().unwrap().0].len += 1;
                } else if text_depth > 0 && !stack.is_empty() {
                    return Err("Unverified HWPX inline text element".into());
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(ref e) => {
                depth = depth
                    .checked_sub(1)
                    .ok_or("Invalid HWPX paragraph nesting")?;
                if e.local_name().as_ref() == "p" {
                    if stack.pop().is_none_or(|(_, parent)| parent != depth) {
                        return Err("Invalid HWPX paragraph nesting".into());
                    }
                } else if e.local_name().as_ref() == "t" && text_depth > 0 {
                    text_depth -= 1;
                }
            }
            Event::Text(e) if text_depth > 0 && !stack.is_empty() => {
                let text = e.xml_content(XmlVersion::Explicit1_0);
                let decoded =
                    quick_xml::escape::unescape(&text).map_err(|_| "Invalid HWPX text")?;
                paras[stack.last().unwrap().0].len += decoded.encode_utf16().count();
            }
            Event::CData(e) if text_depth > 0 && !stack.is_empty() => {
                paras[stack.last().unwrap().0].len += e
                    .xml_content(XmlVersion::Explicit1_0)
                    .encode_utf16()
                    .count();
            }
            Event::GeneralRef(e) if text_depth > 0 && !stack.is_empty() => {
                let c = match e
                    .resolve_char_ref()
                    .map_err(|_| "Invalid HWPX character reference")?
                {
                    Some(c) => c,
                    None => match e.as_ref() {
                        "amp" => '&',
                        "lt" => '<',
                        "gt" => '>',
                        "quot" => '"',
                        "apos" => '\'',
                        _ => return Err("Unknown HWPX entity".into()),
                    },
                };
                paras[stack.last().unwrap().0].len += c.len_utf16();
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || text_depth != 0 || !stack.is_empty() {
        return Err("Incomplete HWPX paragraph XML".into());
    }
    Ok(paras)
}

pub(crate) struct Styles {
    source: Vec<Font>,
    target: HashMap<u32, Font>,
}
impl Styles {
    pub(crate) fn parse(source: &[u8], target: &[u8]) -> Result<Self, String> {
        Ok(Self {
            source: font_resources::native(source)?,
            target: font_resources::hwpx(target)?,
        })
    }
    pub(crate) fn compare_section(&self, source: &[u8], target: &[u8]) -> Result<(), String> {
        let left = native_paragraphs(source)?;
        let right = xml_paragraphs(target)?;
        if left.len() != right.len() {
            return Err("HWP and HWPX font paragraph count differs".into());
        }
        for (paragraph, ((len, a, begins_with_object), b)) in left.iter().zip(&right).enumerate() {
            if *len != b.len || a.is_empty() || b.runs.is_empty() || a[0].0 != 0 || b.runs[0].0 != 0
            {
                return Err("Invalid paragraph font runs".into());
            }
            // A compose/annotation may have no ordinary text at all. Projection
            // verifies its exact style IDs, so validate the resources too.
            if b.inline {
                for &key in b.fonts.iter().chain(b.runs.iter().map(|(_, key)| key)) {
                    let src = self
                        .source
                        .get(key as usize)
                        .ok_or("Missing HWP inline font")?;
                    let dest = self.target.get(&key).ok_or("Missing HWPX inline font")?;
                    if src != dest {
                        return Err("Inline font resources differ".into());
                    }
                }
            }
            let mut points: Vec<usize> = a
                .iter()
                .chain(b.runs.iter())
                .map(|(p, _)| *p)
                .filter(|p| *p < *len)
                .collect();
            if points.is_empty() && *len == 0 {
                points.push(0);
            }
            // For an object-first empty paragraph, keep the object run's font
            // as well as the separate terminal mark. A missing second run may
            // be folded only if both source fonts are semantically identical.
            if *len == 0 && *begins_with_object && a.len() > 1 {
                let first = self
                    .source
                    .get(a[0].1 as usize)
                    .ok_or("Missing HWP font style")?;
                let last = self
                    .source
                    .get(a[a.len() - 1].1 as usize)
                    .ok_or("Missing HWP font style")?;
                if first != last {
                    if b.runs.len() < 2 {
                        return Err("HWPX object and paragraph mark fonts are not independently represented".into());
                    }
                    let actual = self
                        .target
                        .get(&b.runs[0].1)
                        .ok_or("Missing HWPX font style")?;
                    if first != actual {
                        return Err("HWP and HWPX object run font properties differ".into());
                    }
                }
            }
            points.sort_unstable();
            points.dedup();
            // A paragraph can have control-only runs before its paragraph mark.
            // For an empty paragraph, the final run styles that mark; comparing
            // the first run instead mistakes an invisible control's font for it.
            let (mut ai, mut bi) = if *len == 0 {
                (a.len() - 1, b.runs.len() - 1)
            } else {
                (0usize, 0usize)
            };
            for p in points {
                if *len > 0 {
                    while ai + 1 < a.len() && a[ai + 1].0 <= p {
                        ai += 1;
                    }
                    while bi + 1 < b.runs.len() && b.runs[bi + 1].0 <= p {
                        bi += 1;
                    }
                }
                let lhs = self
                    .source
                    .get(a[ai].1 as usize)
                    .ok_or("Missing HWP font style")?;
                let rhs = self
                    .target
                    .get(&b.runs[bi].1)
                    .ok_or("Missing HWPX font style")?;
                if lhs != rhs {
                    return Err(format!("HWP and HWPX font properties differ: {}; paragraph={paragraph}; empty={}; offset={p}; source_style={}; target_style={}", font_differences(lhs, rhs).join(","), *len == 0, a[ai].1, b.runs[bi].1));
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn maps_positions_over_controls_and_surrogate_pairs() {
        let mut bytes = vec![b'A', 0, 3, 0];
        bytes.extend_from_slice(&[0; 14]);
        bytes.extend_from_slice(&[0x3d, 0xd8, 0x80, 0xde, 13, 0]);
        let (map, len) = position_map(&bytes).unwrap();
        assert_eq!(len, 3);
        assert_eq!(map[1], 1);
        assert_eq!(map[8], 1);
        assert_eq!(map[9], 1);
        assert_eq!(map[11], 3);
    }
    #[test]
    fn compares_each_visible_font_run_across_hidden_controls() {
        let base = Font {
            names: std::array::from_fn(|_| "Font".into()),
            height: 1000,
            bold: false,
            italic: false,
            effects: 0,
            text_color: Some(0),
            shade_color: None,
            underline: Default::default(),
            strikeout: None,
            ratio: [100; 7],
            spacing: [0; 7],
            relative: [100; 7],
            offset: [0; 7],
        };
        let mut large = base.clone();
        large.height = 1500;
        let styles = Styles {
            source: vec![base.clone(), large.clone()],
            target: [(10, base), (20, large)].into_iter().collect(),
        };
        let mut body = Vec::new();
        let mut record = |tag: u32, payload: &[u8]| {
            body.extend_from_slice(&((payload.len() as u32) << 20 | tag).to_le_bytes());
            body.extend_from_slice(payload);
        };
        record(0x42, &[0; 22]);
        let mut text = vec![b'A', 0, 3, 0];
        text.extend_from_slice(&[0; 14]);
        text.extend_from_slice(&[b'B', 0, 13, 0]);
        record(0x43, &text);
        let mut runs = Vec::new();
        for value in [0u32, 0, 9, 1] {
            runs.extend_from_slice(&value.to_le_bytes());
        }
        record(0x44, &runs);
        let good = br#"<s><p><run charPrIDRef="10"><t>A</t></run><run charPrIDRef="20"><t>B</t></run></p></s>"#;
        styles.compare_section(&body, good).unwrap();
        let bad = br#"<s><p><run charPrIDRef="10"><t>A</t></run><run charPrIDRef="10"><t>B</t></run></p></s>"#;
        assert!(styles
            .compare_section(&body, bad)
            .unwrap_err()
            .starts_with("HWP and HWPX font properties differ: height;"));

        // A control has one font but the final paragraph mark has another.
        // Hancom-saved HWP/HWPX examples have this shape around a table.
        let mut body = Vec::new();
        let mut record = |tag: u32, payload: &[u8]| {
            body.extend_from_slice(&((payload.len() as u32) << 20 | tag).to_le_bytes());
            body.extend_from_slice(payload);
        };
        record(0x42, &[0; 22]);
        let mut text = vec![11, 0];
        text.extend_from_slice(&[0; 14]);
        text.extend_from_slice(&[13, 0]);
        record(0x43, &text);
        let mut runs = Vec::new();
        for value in [0u32, 0, 8, 1] {
            runs.extend_from_slice(&value.to_le_bytes());
        }
        record(0x44, &runs);
        let good =
            br#"<s><p><run charPrIDRef="10"><tbl/></run><run charPrIDRef="20"><t/></run></p></s>"#;
        styles.compare_section(&body, good).unwrap();
        // The first control run matches, but the paragraph mark does not.
        let bad =
            br#"<s><p><run charPrIDRef="10"><tbl/></run><run charPrIDRef="10"><t/></run></p></s>"#;
        assert!(styles
            .compare_section(&body, bad)
            .unwrap_err()
            .contains("empty=true"));
        let bad_object =
            br#"<s><p><run charPrIDRef="20"><tbl/></run><run charPrIDRef="20"><t/></run></p></s>"#;
        assert!(styles
            .compare_section(&body, bad_object)
            .unwrap_err()
            .contains("object run"));
        let missing_object_font = br#"<s><p><run charPrIDRef="20"><tbl/></run></p></s>"#;
        assert!(styles
            .compare_section(&body, missing_object_font)
            .unwrap_err()
            .contains("independently represented"));
    }
}
