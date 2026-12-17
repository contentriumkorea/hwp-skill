//! Round-trip simple, non-rotated horizontal rules. Native line controls
//! share the graphic anchor code with pictures, but have no binary asset.
use crate::paragraph_audit::leveled;
use quick_xml::{events::Event, Reader};
use std::collections::HashSet;

#[derive(Debug)]
pub(crate) struct Line {
    paragraph: usize,
    xml: String,
}

fn u(p: &[u8], n: usize) -> u32 {
    u32::from_le_bytes(p[n..n + 4].try_into().unwrap())
}

fn rule(h: &[u8], c: &[u8], l: &[u8], paragraph: usize) -> Result<Line, String> {
    if h.len() < 46
        || h[28..36] != [0; 8]
        || h[40..44] != [0; 4]
        || c.len() != 239
        || &c[..8] != b"nil$nil$"
        || c[8..16] != [0; 8]
        || u(c, 16) != 65536
        || u(c, 20) != 100
        || u(c, 24) != 100
        || c[40..42] != [0; 2]
        || u(c, 46) != 0
        || c[50..52] != [1, 0]
        || u(c, 196) != 0
        || c[208..221] != [0; 13]
        || c[225..233] != [0; 8]
        || c[237..] != [0; 2]
        || l.len() != 20
        || u(l, 0) != 0
        || u(l, 4) != 0
        || u(l, 8) != 100
        || u(l, 12) != 100
        || u(l, 16) != 0
    {
        return Err("Unsupported horizontal line structure".into());
    }
    let w = u(h, 16);
    let half = w / 2;
    let x = u(h, 12) as i32;
    let y = u(h, 8) as i32;
    let z = u(h, 24) as i32;
    let id = u(h, 36);
    let inst = u(c, 233);
    if id == 0
        || inst == 0
        || w == 0
        || w > 1_000_000
        || u(h, 20) > 1
        || z < 0
        || u(c, 28) != w
        || u(c, 32) != 0
        || u(c, 42) != half
    {
        return Err("Invalid line extent or identity".into());
    }
    let rotate = (u(c, 36) >> 19) & 1;
    let height = u(h, 20);
    let (vref, href, flow, align) = match u(h, 4) {
        0x046a4000 if u(c, 36) == 0x80000 => ("PAPER", "PAPER", 0, "LEFT"),
        0x146a6210 if u(c, 36) == 0x10000 => ("PARA", "COLUMN", 1, "LEFT"),
        0x046a6210 if u(c, 36) == 0 => ("PARA", "COLUMN", 1, "LEFT"),
        0x046a6610 if u(c, 36) == 0 => ("PARA", "COLUMN", 1, "CENTER"),
        _ => return Err("Unsupported horizontal line anchor".into()),
    };
    let stroke = u(c, 200);
    let style = match (u(c, 204), u(c, 221)) {
        (0xd1000041, 0xb2b2b2) => "SOLID",
        (0xd1000048, 0) => "DOUBLE_SLIM",
        _ => return Err("Unsupported horizontal line style".into()),
    };
    if stroke == 0 || stroke > 10000 {
        return Err("Invalid horizontal line width".into());
    }
    let scale = w as f64 / 100.0;
    let expected = [
        1., 0., 0., 0., 1., 0., scale, 0., 0., 0., 0., 0., 1., 0., 0., 0., 1., 0.,
    ];
    for (i, expect) in expected.iter().enumerate() {
        let v = f64::from_le_bytes(c[52 + i * 8..60 + i * 8].try_into().unwrap());
        if !v.is_finite() || (v - expect).abs() > 1e-6 {
            return Err("Unexpected horizontal line transform".into());
        }
    }
    let n = u16::from_le_bytes(h[44..46].try_into().unwrap()) as usize;
    if n > 1024 || !(h.len() == 46 + n * 2 || (n == 0 && h[46..] == [0, 0])) {
        return Err("Unverified horizontal line comment".into());
    }
    let comment = if n == 0 {
        String::new()
    } else {
        let units: Vec<_> = h[46..]
            .chunks_exact(2)
            .map(|b| u16::from_le_bytes([b[0], b[1]]))
            .collect();
        let text = String::from_utf16(&units).map_err(|_| "Invalid line comment")?;
        if text
            .chars()
            .any(|ch| ch.is_control() || matches!(ch, '\u{fffe}' | '\u{ffff}'))
        {
            return Err("Unsafe line description".into());
        }
        format!(
            "<hp:shapeComment>{}</hp:shapeComment>",
            quick_xml::escape::escape(&text)
        )
    };
    let shadow = if u(c, 221) == 0 { "#000000" } else { "#B2B2B2" };
    let factor = scale as f32;
    // Keep the native 100x100 source box and its zero Y scale. Replacing
    // it with a 100-unit-high path turns a horizontal rule into a slope.
    let xml = format!(
        r##"<hp:line id="{id}" zOrder="{z}" numberingType="PICTURE" textWrap="IN_FRONT_OF_TEXT" textFlow="BOTH_SIDES" lock="0" dropcapstyle="None" href="" groupLevel="0" instid="{inst}" isReverseHV="0"><hp:offset x="0" y="0"/><hp:orgSz width="100" height="100"/><hp:curSz width="{w}" height="0"/><hp:flip horizontal="0" vertical="0"/><hp:rotationInfo angle="0" centerX="{half}" centerY="0" rotateimage="{rotate}"/><hp:renderingInfo><hc:transMatrix e1="1" e2="0" e3="0" e4="0" e5="1" e6="0"/><hc:scaMatrix e1="{factor:.6}" e2="0" e3="0" e4="0" e5="0" e6="0"/><hc:rotMatrix e1="1" e2="0" e3="0" e4="0" e5="1" e6="0"/></hp:renderingInfo><hp:lineShape color="#000000" width="{stroke}" style="{style}" endCap="FLAT" headStyle="NORMAL" tailStyle="NORMAL" headfill="1" tailfill="1" headSz="MEDIUM_MEDIUM" tailSz="MEDIUM_MEDIUM" outlineStyle="NORMAL" alpha="0"/><hp:shadow type="NONE" color="{shadow}" offsetX="0" offsetY="0" alpha="0"/><hc:startPt x="0" y="0"/><hc:endPt x="100" y="100"/><hp:sz width="{w}" widthRelTo="ABSOLUTE" height="{height}" heightRelTo="ABSOLUTE" protect="0"/><hp:pos treatAsChar="0" affectLSpacing="0" flowWithText="{flow}" allowOverlap="1" holdAnchorAndSO="0" vertRelTo="{vref}" horzRelTo="{href}" vertAlign="TOP" horzAlign="{align}" vertOffset="{y}" horzOffset="{x}"/><hp:outMargin left="0" right="0" top="0" bottom="0"/>{comment}</hp:line>"##
    );
    Ok(Line { paragraph, xml })
}

fn anchors(mut b: &[u8]) -> Result<usize, String> {
    if !b.ends_with(&[13, 0]) {
        return Err("Unverified line anchor terminator".into());
    }
    b = &b[..b.len() - 2];
    let mut n = 0;
    let mut table = false;
    for unit in b.chunks(16) {
        if unit.len() != 16
            || unit[6..14] != [0; 8]
            || unit[14..] != unit[..2]
            || unit[1] != 0
            || table
        {
            return Err("Mixed line anchor paragraph".into());
        }
        match (unit[0], &unit[2..6]) {
            (2, b"dces" | b"dloc") if n == 0 => {}
            (11, b" osg") => n += 1,
            (11, b" lbt") => table = true,
            _ => return Err("Unsupported item in line anchor paragraph".into()),
        }
    }
    Ok(n)
}

pub(crate) fn source(data: &[u8]) -> Result<Vec<Line>, String> {
    let rec = leveled(data)?;
    if !rec.iter().any(|r| r.0 == 0x4e) {
        return Ok(Vec::new());
    }
    let mut lines = Vec::new();
    let mut ids = HashSet::new();
    let mut instances = HashSet::new();
    let mut p = 0usize;
    let mut expected = 0usize;
    let mut text = false;
    let mut count = 0usize;
    for (i, &(tag, level, b)) in rec.iter().enumerate() {
        if tag == 0x42 {
            if expected != lines.len() {
                return Err("Line anchor count differs".into());
            }
            p += 1;
            text = false;
        } else if tag == 0x43 && level == 1 && b.windows(4).any(|w| w == b" osg") {
            if text || p == 0 {
                return Err("Duplicate line anchor text".into());
            }
            text = true;
            expected += anchors(b)?;
        } else if tag == 0x47 && b.starts_with(b" osg") {
            let Some(&[(0x4c, 2, c), (0x4e, 3, l)]) = rec.get(i + 1..i + 3) else {
                return Err("Mixed or nested line objects".into());
            };
            if level != 1 || !text || lines.len() >= expected || lines.len() >= 1024 {
                return Err("Unanchored HWP line".into());
            }
            let item = rule(b, c, l, p - 1)?;
            if !ids.insert(u(b, 36)) || !instances.insert(u(c, 233)) {
                return Err("Duplicate horizontal line identity".into());
            }
            lines.push(item);
        } else if tag == 0x4e {
            count += 1;
        } else if tag == 0x55
            || (tag == 0x4c
                && (i == 0 || rec[i - 1].0 != 0x47 || !rec[i - 1].2.starts_with(b" osg")))
        {
            return Err("Unexpected shape component in line section".into());
        }
    }
    if lines.len() != expected || count != expected {
        return Err("Inconsistent line anchors or objects".into());
    }
    Ok(lines)
}

pub(crate) fn process(xml: &[u8], lines: &[Line], repair: bool) -> Result<Vec<u8>, String> {
    let mut reader = Reader::from_reader(xml);
    let mut next = 0usize;
    let mut para = 0usize;
    let mut stack = Vec::<String>::new();
    let mut active = None;
    let mut occupied = false;
    let mut out = Vec::new();
    let mut cursor = 0;
    loop {
        let pos = reader.buffer_position() as usize;
        let event = reader.read_event().map_err(|_| "Invalid HWPX line XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                let local = e.local_name();
                let name = local.as_ref();
                if name == "p" {
                    para += 1;
                    occupied = false;
                }
                if name == "line" {
                    let item = lines.get(next).ok_or("Unexpected HWPX line")?;
                    if empty
                        || active.is_some()
                        || stack.len() != 3
                        || stack[0] != "sec"
                        || stack[1] != "p"
                        || stack[2] != "run"
                        || occupied
                        || para != item.paragraph + 1
                    {
                        return Err("Moved or nested HWPX line".into());
                    }
                    active = Some(pos);
                } else if active.is_none() && name == "pic" {
                    return Err("Unexpected picture in line section".into());
                } else if active.is_none() && stack.len() == 3 && !matches!(name, "ctrl" | "secPr")
                {
                    occupied = true;
                }
                if active.is_some()
                    && matches!(
                        name,
                        "p" | "run" | "t" | "pic" | "tbl" | "ctrl" | "drawText" | "subList"
                    )
                {
                    return Err("Unexpected line object content".into());
                }
                if !empty {
                    if stack.len() >= 128 {
                        return Err("HWPX line nesting limit".into());
                    }
                    stack.push(name.to_owned());
                }
            }
            Event::End(e) => {
                if stack.pop().as_deref() != Some(e.local_name().as_ref()) {
                    return Err("Invalid line XML nesting".into());
                }
                if e.local_name().as_ref() == "line" {
                    let begin = active.take().ok_or("Unmatched line")?;
                    let end = reader.buffer_position() as usize;
                    let item = lines[next].xml.as_bytes();
                    if repair {
                        out.extend_from_slice(&xml[cursor..begin]);
                        out.extend_from_slice(item);
                        cursor = end;
                    } else if &xml[begin..end] != item {
                        return Err("Horizontal line properties differ".into());
                    }
                    next += 1;
                }
            }
            Event::DocType(_) => return Err("Line DTD not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if !stack.is_empty() || active.is_some() || next != lines.len() {
        return Err("Incomplete HWPX horizontal line".into());
    }
    if repair {
        out.extend_from_slice(&xml[cursor..]);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn put(p: &mut [u8], at: usize, n: u32) {
        p[at..at + 4].copy_from_slice(&n.to_le_bytes());
    }

    #[test]
    fn horizontal_rule_with_one_unit_box_keeps_zero_y_scale() {
        let mut header = [0u8; 46];
        header[..4].copy_from_slice(b" osg");
        for (offset, value) in [(4, 0x146a6210), (16, 14358), (20, 1), (36, 18)] {
            put(&mut header, offset, value);
        }
        let mut shape = [0u8; 239];
        shape[..8].copy_from_slice(b"nil$nil$");
        for (offset, value) in [
            (16, 65536),
            (20, 100),
            (24, 100),
            (28, 14358),
            (36, 0x10000),
            (42, 7179),
            (50, 1),
            (200, 20),
            (204, 0xd1000048),
            (233, 99),
        ] {
            put(&mut shape, offset, value);
        }
        for (i, value) in [(0, 1.0f64), (4, 1.), (6, 143.58), (12, 1.), (16, 1.)] {
            shape[52 + i * 8..60 + i * 8].copy_from_slice(&value.to_le_bytes());
        }
        let mut end = [0u8; 20];
        put(&mut end, 8, 100);
        put(&mut end, 12, 100);
        let line = rule(&header, &shape, &end, 0).unwrap();
        assert!(line.xml.contains("<hp:curSz width=\"14358\" height=\"0\""));
        assert!(line.xml.contains("height=\"1\" heightRelTo=\"ABSOLUTE\""));
        assert!(line.xml.contains("style=\"DOUBLE_SLIM\""));
        header[20] = 2;
        assert!(rule(&header, &shape, &end, 0).is_err());
        header[20] = 1;
        shape[132..140].copy_from_slice(&1.0f64.to_le_bytes());
        assert!(rule(&header, &shape, &end, 0).is_err());
    }
}
