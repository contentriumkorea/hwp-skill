//! Independently compare the supported table placement subset.
use crate::paragraph_audit::{attribute, id, records};
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};
use std::collections::HashSet;

#[derive(Debug, PartialEq, Eq)]
struct Position {
    id: u32,
    z: i32,
    inline: bool,
    flow: bool,
    affect: bool,
    paragraph: bool,
    paper: bool,
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    protect: bool,
}

fn native(bytes: &[u8]) -> Result<Vec<Position>, String> {
    let mut out = Vec::new();
    let mut ids = HashSet::new();
    let mut master = false;
    for (tag, p) in records(bytes)? {
        if tag == 0x47 && crate::master::grid_flag(p) {
            master = true;
        }
        if tag != 0x47 || !p.starts_with(b" lbt") {
            continue;
        }
        if p.len() < 40 || out.len() >= 100_000 {
            return Err("Invalid HWP table control".into());
        }
        let word = |n| u32::from_le_bytes(p[n..n + 4].try_into().unwrap());
        let signed = |n| i32::from_le_bytes(p[n..n + 4].try_into().unwrap());
        let flags = word(4);
        let inline = flags & 1 != 0;
        let id = word(36);
        let x = signed(12);
        let y = signed(8);
        let z = signed(24);
        let width = word(16);
        let height = word(20);
        let paper = master && flags == 0x182a_2000;
        if (!paper && flags & !0x1010_2105 != 0x082A0210)
            || (!inline && flags & 0x2000 == 0)
            || id == 0
            || width == 0
            || height == 0
            || !ids.insert(id)
            || z < 0
            || (inline && (x != 0 || y != 0))
        {
            return Err("Unsupported HWP table placement".into());
        }
        out.push(Position {
            id,
            z,
            inline,
            flow: flags & 0x2000 != 0,
            affect: flags & 4 != 0,
            paragraph: flags & 0x100 != 0,
            paper,
            x,
            y,
            width,
            height,
            protect: flags & (1 << 20) != 0,
        });
    }
    Ok(out)
}
fn signed(e: &BytesStart<'_>, name: &str) -> Result<i32, String> {
    let value: i64 = attribute(e, name)?
        .parse()
        .map_err(|_| "Invalid HWPX table offset")?;
    if let Ok(v) = i32::try_from(value) {
        return Ok(v);
    }
    Ok(u32::try_from(value).map_err(|_| "Invalid HWPX table offset")? as i32)
}
fn xml(bytes: &[u8]) -> Result<Vec<Position>, String> {
    let mut r = Reader::from_reader(bytes);
    let mut depth = 0usize;
    let mut out: Vec<Option<Position>> = Vec::new();
    let mut sizes: Vec<Option<(u32, u32, bool)>> = Vec::new();
    let mut stack: Vec<(usize, usize, u32, i32)> = Vec::new();
    let mut ids = HashSet::new();
    loop {
        let ev = r.read_event().map_err(|_| "Invalid HWPX table XML")?;
        match ev {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(ev, Event::Empty(_));
                if e.local_name().as_ref() == "tbl" {
                    let tid = id(e, "id")?;
                    let z = signed(e, "zOrder")?;
                    if attribute(e, "lock")? != "0"
                        || attribute(e, "numberingType")? != "TABLE"
                        || empty
                        || tid == 0
                        || z < 0
                        || !ids.insert(tid)
                        || out.len() >= 100_000
                        || attribute(e, "textWrap")? != "TOP_AND_BOTTOM"
                        || attribute(e, "textFlow")? != "BOTH_SIDES"
                    {
                        return Err("Unsupported HWPX table placement".into());
                    }
                    out.push(None);
                    sizes.push(None);
                    stack.push((depth, out.len() - 1, tid, z));
                } else if e.local_name().as_ref() == "sz"
                    && stack.last().is_some_and(|(d, _, _, _)| depth == d + 1)
                {
                    let (_, index, _, _) = *stack.last().unwrap();
                    if attribute(e, "widthRelTo")? != "ABSOLUTE"
                        || attribute(e, "heightRelTo")? != "ABSOLUTE"
                    {
                        return Err("Unsupported HWPX table size reference".into());
                    }
                    let width = attribute(e, "width")?
                        .parse::<u32>()
                        .map_err(|_| "Invalid HWPX table width")?;
                    let height = attribute(e, "height")?
                        .parse::<u32>()
                        .map_err(|_| "Invalid HWPX table height")?;
                    let protect = match attribute(e, "protect")?.as_str() {
                        "0" => false,
                        "1" => true,
                        _ => return Err("Invalid HWPX table size protection".into()),
                    };
                    if width == 0
                        || height == 0
                        || sizes[index].replace((width, height, protect)).is_some()
                    {
                        return Err("Invalid or duplicate HWPX table size".into());
                    }
                } else if e.local_name().as_ref() == "pos"
                    && stack.last().is_some_and(|(d, _, _, _)| depth == d + 1)
                {
                    let (_, index, tid, z) = *stack.last().unwrap();
                    for (key, expected) in [
                        ("allowOverlap", "0"),
                        ("holdAnchorAndSO", "0"),
                        ("vertAlign", "TOP"),
                        ("horzAlign", "LEFT"),
                    ] {
                        if attribute(e, key)? != expected {
                            return Err("Unsupported HWPX table position".into());
                        }
                    }
                    let inline = match attribute(e, "treatAsChar")?.as_str() {
                        "0" => false,
                        "1" => true,
                        _ => return Err("Invalid HWPX table inline flag".into()),
                    };
                    let affect = match attribute(e, "affectLSpacing")?.as_str() {
                        "0" => false,
                        "1" => true,
                        _ => return Err("Invalid HWPX table spacing flag".into()),
                    };
                    let (paragraph, paper) = match (
                        attribute(e, "vertRelTo")?.as_str(),
                        attribute(e, "horzRelTo")?.as_str(),
                    ) {
                        ("PARA", "COLUMN") => (false, false),
                        ("PARA", "PARA") => (true, false),
                        ("PAPER", "PAPER") => (false, true),
                        _ => return Err("Unsupported HWPX horizontal reference".into()),
                    };
                    let flow = match attribute(e, "flowWithText")?.as_str() {
                        "0" => false,
                        "1" => true,
                        _ => return Err("Invalid HWPX table flow flag".into()),
                    };
                    let value = Position {
                        id: tid,
                        z,
                        inline,
                        flow,
                        affect,
                        paragraph,
                        paper,
                        x: signed(e, "horzOffset")?,
                        y: signed(e, "vertOffset")?,
                        width: 0,
                        height: 0,
                        protect: false,
                    };
                    if out[index].replace(value).is_some() {
                        return Err("Duplicate HWPX table position".into());
                    }
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX nesting")?;
                if e.local_name().as_ref() == "tbl" {
                    if stack.pop().is_none_or(|(d, _, _, _)| d != depth) {
                        return Err("Invalid HWPX table nesting".into());
                    }
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || !stack.is_empty() {
        return Err("Incomplete HWPX table XML".into());
    }
    out.into_iter()
        .zip(sizes)
        .map(|(p, s)| {
            let mut p = p.ok_or("Missing HWPX table position")?;
            let (width, height, protect) = s.ok_or("Missing HWPX table size")?;
            p.width = width;
            p.height = height;
            p.protect = protect;
            Ok(p)
        })
        .collect()
}
pub(crate) fn compare_section(source: &[u8], target: &[u8]) -> Result<(), String> {
    if native(source)? != xml(target)? {
        return Err("HWP and HWPX table position differs".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_moved_table_and_unsupported_flags() {
        let mut payload = vec![0u8; 40];
        payload[..4].copy_from_slice(b" lbt");
        payload[4..8].copy_from_slice(&0x082A2210u32.to_le_bytes());
        payload[8..12].copy_from_slice(&1451i32.to_le_bytes());
        payload[16..20].copy_from_slice(&21415u32.to_le_bytes());
        payload[20..24].copy_from_slice(&3066u32.to_le_bytes());
        payload[24..28].copy_from_slice(&2i32.to_le_bytes());
        payload[36..40].copy_from_slice(&123u32.to_le_bytes());
        let mut source = (0x47u32 | ((payload.len() as u32) << 20))
            .to_le_bytes()
            .to_vec();
        source.extend(payload);
        let xml=br#"<sec><tbl id="123" zOrder="2" lock="0" numberingType="TABLE" textWrap="TOP_AND_BOTTOM" textFlow="BOTH_SIDES"><sz width="21415" height="3066" protect="0" widthRelTo="ABSOLUTE" heightRelTo="ABSOLUTE"/><pos treatAsChar="0" affectLSpacing="0" flowWithText="1" allowOverlap="0" holdAnchorAndSO="0" vertRelTo="PARA" horzRelTo="COLUMN" vertAlign="TOP" horzAlign="LEFT" vertOffset="1451" horzOffset="0"/></tbl></sec>"#;
        assert!(compare_section(&source, xml).is_ok());
        for (original, modified) in [
            ("protect=\"0\"", "protect=\"1\""),
            ("lock=\"0\"", "lock=\"1\""),
            ("numberingType=\"TABLE\"", "numberingType=\"PICTURE\""),
            ("vertOffset=\"1451\"", "vertOffset=\"0\""),
            ("affectLSpacing=\"0\"", "affectLSpacing=\"1\""),
            ("horzRelTo=\"COLUMN\"", "horzRelTo=\"PARA\""),
            ("width=\"21415\"", "width=\"20000\""),
            ("height=\"3066\"", "height=\"2500\""),
        ] {
            let changed = String::from_utf8(xml.to_vec())
                .unwrap()
                .replace(original, modified);
            assert!(compare_section(&source, changed.as_bytes()).is_err());
        }
        source[8] ^= 2;
        assert!(native(&source).is_err());
    }
}
