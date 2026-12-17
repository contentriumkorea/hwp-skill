//! Restore a narrowly verified subset of native table placement in a candidate.
use crate::paragraph_audit::{attribute, records};
use flate2::read::DeflateDecoder;
use quick_xml::{
    events::{BytesStart, Event},
    Reader, Writer,
};
use std::{
    collections::{BTreeMap, HashSet},
    io::{Cursor, Read, Write},
};

const LIMIT: u64 = 128 * 1024 * 1024;
#[derive(Debug, Clone)]
struct Placement {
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

fn bounded(mut r: impl Read) -> Result<Vec<u8>, String> {
    let mut v = Vec::new();
    r.by_ref()
        .take(LIMIT + 1)
        .read_to_end(&mut v)
        .map_err(|_| "Cannot read table placement data")?;
    if v.len() as u64 > LIMIT {
        return Err("Table placement data exceeds limit".into());
    }
    Ok(v)
}
fn native(bytes: &[u8]) -> Result<Vec<Placement>, String> {
    let mut out = Vec::new();
    let mut ids = HashSet::new();
    let mut manuscript = false;
    for (tag, p) in records(bytes)? {
        if tag == 0x47 && crate::master::grid_flag(p) {
            manuscript = true;
        }
        if tag != 0x47 || !p.starts_with(b" lbt") {
            continue;
        }
        if p.len() < 40 || out.len() >= 100_000 {
            return Err("Invalid HWP table control".into());
        }
        let u = |i| u32::from_le_bytes(p[i..i + 4].try_into().unwrap());
        let n = |i| i32::from_le_bytes(p[i..i + 4].try_into().unwrap());
        let flags = u(4);
        let inline = flags & 1 != 0;
        // Bits 26-27 select numbering. Bit 28 is an internal layout
        // state, independent of size protection (20) and object lock (30).
        let paper = manuscript && flags == 0x182a_2000;
        if (!paper && flags & !0x1010_2105 != 0x082A0210)
            || (!inline && flags & 0x2000 == 0)
            || u(36) == 0
            || u(16) == 0
            || u(20) == 0
            || n(24) < 0
            || !ids.insert(u(36))
            || (inline && (n(8) != 0 || n(12) != 0))
        {
            return Err("Unsupported HWP table placement".into());
        }
        out.push(Placement {
            id: u(36),
            z: n(24),
            inline,
            flow: flags & 0x2000 != 0,
            affect: flags & 4 != 0,
            paragraph: flags & 0x100 != 0,
            paper,
            x: n(12),
            y: n(8),
            width: u(16),
            height: u(20),
            protect: flags & 0x10_0000 != 0,
        });
    }
    Ok(out)
}

pub(crate) fn rewrite(
    e: &BytesStart<'_>,
    replacements: &[(&str, String)],
    empty: bool,
) -> Result<Vec<u8>, String> {
    let name = e.name().as_ref().to_owned();
    let mut tag = BytesStart::new(name);
    let mut seen = HashSet::new();
    for a in e.attributes() {
        let a = a.map_err(|_| "Invalid candidate table attributes")?;
        let key = a.key.as_ref();
        if !seen.insert(key.to_owned()) {
            return Err("Duplicate candidate table attribute".into());
        }
        if let Some((_, value)) = replacements.iter().find(|(name, _)| *name == key) {
            tag.push_attribute((key, value.as_str()));
        } else {
            tag.push_attribute(a);
        }
    }
    if replacements.iter().any(|(key, _)| !seen.contains(*key)) {
        return Err("Missing candidate table attribute".into());
    }
    let mut writer = Writer::new(Vec::new());
    writer
        .write_event(if empty {
            Event::Empty(tag)
        } else {
            Event::Start(tag)
        })
        .map_err(|_| "Cannot rewrite table attribute")?;
    Ok(writer.into_inner())
}

fn patch_section(xml: &[u8], source: &[Placement]) -> Result<Vec<u8>, String> {
    let mut reader = Reader::from_reader(xml);
    let mut depth = 0usize;
    let mut stack: Vec<(usize, usize, bool, bool)> = Vec::new();
    let mut patches = Vec::new();
    let mut count = 0usize;
    loop {
        let start = reader.buffer_position() as usize;
        let ev = reader
            .read_event()
            .map_err(|_| "Invalid candidate table XML")?;
        match ev {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(ev, Event::Empty(_));
                if e.local_name().as_ref() == "tbl" {
                    let p = source.get(count).ok_or("Unexpected candidate table")?;
                    if empty || attribute(e, "id")?.parse::<u32>().ok() != Some(p.id) {
                        return Err("Candidate table identifier differs".into());
                    }
                    let replacements = [
                        ("zOrder", p.z.to_string()),
                        ("textWrap", "TOP_AND_BOTTOM".into()),
                        ("textFlow", "BOTH_SIDES".into()),
                    ];
                    patches.push((
                        start,
                        reader.buffer_position() as usize,
                        rewrite(e, &replacements, false)?,
                    ));
                    stack.push((depth, count, false, false));
                    count += 1;
                } else if e.local_name().as_ref() == "sz"
                    && stack.last().is_some_and(|(d, _, _, _)| depth == d + 1)
                {
                    let current = stack.last_mut().unwrap();
                    if current.3 {
                        return Err("Duplicate candidate table size".into());
                    }
                    if attribute(e, "widthRelTo")? != "ABSOLUTE"
                        || attribute(e, "heightRelTo")? != "ABSOLUTE"
                    {
                        return Err("Unsupported candidate table size reference".into());
                    }
                    let p = &source[current.1];
                    let replacements = [
                        ("width", p.width.to_string()),
                        ("height", p.height.to_string()),
                        ("protect", u8::from(p.protect).to_string()),
                    ];
                    patches.push((
                        start,
                        reader.buffer_position() as usize,
                        rewrite(e, &replacements, empty)?,
                    ));
                    current.3 = true;
                } else if e.local_name().as_ref() == "pos"
                    && stack.last().is_some_and(|(d, _, _, _)| depth == d + 1)
                {
                    let current = stack.last_mut().unwrap();
                    if current.2 {
                        return Err("Duplicate candidate table position".into());
                    }
                    let p = &source[current.1];
                    let replacements = [
                        ("treatAsChar", u8::from(p.inline).to_string()),
                        ("affectLSpacing", u8::from(p.affect).to_string()),
                        ("flowWithText", u8::from(p.flow).to_string()),
                        ("allowOverlap", "0".into()),
                        ("holdAnchorAndSO", "0".into()),
                        ("vertRelTo", if p.paper { "PAPER" } else { "PARA" }.into()),
                        (
                            "horzRelTo",
                            if p.paper {
                                "PAPER"
                            } else if p.paragraph {
                                "PARA"
                            } else {
                                "COLUMN"
                            }
                            .into(),
                        ),
                        ("vertAlign", "TOP".into()),
                        ("horzAlign", "LEFT".into()),
                        ("vertOffset", p.y.to_string()),
                        ("horzOffset", p.x.to_string()),
                    ];
                    patches.push((
                        start,
                        reader.buffer_position() as usize,
                        rewrite(e, &replacements, empty)?,
                    ));
                    current.2 = true;
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid table XML nesting")?;
                if e.local_name().as_ref() == "tbl" {
                    let (d, _, pos, size) = stack.pop().ok_or("Invalid table nesting")?;
                    if d != depth || !pos || !size {
                        return Err("Missing candidate table position or size".into());
                    }
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || !stack.is_empty() || count != source.len() {
        return Err("Candidate table count differs".into());
    }
    let mut output = Vec::new();
    let mut cursor = 0;
    for (start, end, replacement) in patches {
        if start < cursor || end > xml.len() || start > end {
            return Err("Invalid table XML range".into());
        }
        output.extend_from_slice(&xml[cursor..start]);
        output.extend_from_slice(&replacement);
        cursor = end;
    }
    output.extend_from_slice(&xml[cursor..]);
    Ok(output)
}

pub(crate) fn patch_archive(source: &[u8], candidate: &[u8]) -> Result<Vec<u8>, String> {
    let mut c =
        cfb::CompoundFile::open(Cursor::new(source)).map_err(|_| "Invalid HWP compound file")?;
    let h = bounded(
        c.open_stream("/FileHeader")
            .map_err(|_| "Missing HWP header")?,
    )?;
    if h.len() < 40 {
        return Err("Truncated HWP header".into());
    }
    let compressed = u32::from_le_bytes(h[36..40].try_into().unwrap()) & 1 != 0;
    let mut sections = BTreeMap::new();
    for e in c
        .read_storage("/BodyText")
        .map_err(|_| "Missing HWP body")?
    {
        if !e.is_stream() || sections.len() >= 4096 {
            return Err("Invalid HWP body storage".into());
        }
        let n = e.name();
        let suffix = n.strip_prefix("Section").ok_or("Invalid HWP section")?;
        let i: usize = suffix.parse().map_err(|_| "Invalid HWP section")?;
        if suffix != i.to_string() || sections.insert(i, format!("/BodyText/{n}")).is_some() {
            return Err("Ambiguous HWP section".into());
        }
    }
    if sections.is_empty() || sections.keys().enumerate().any(|(i, n)| i != *n) {
        return Err("Ambiguous HWP sections".into());
    }
    let mut placement = BTreeMap::new();
    let mut has_tables = false;
    for (i, path) in sections {
        let raw = bounded(c.open_stream(path).map_err(|_| "Missing HWP section")?)?;
        let body = if compressed {
            bounded(DeflateDecoder::new(raw.as_slice()))?
        } else {
            raw
        };
        let p = native(&body)?;
        has_tables |= !p.is_empty();
        let zones = crate::table_zones::native(&body)?;
        let wraps = crate::table_audit::cell_wraps(&body)?;
        placement.insert(format!("Contents/section{i}.xml"), (p, zones, wraps));
    }
    if !has_tables {
        return Ok(candidate.to_vec());
    }
    let mut zip =
        zip::ZipArchive::new(Cursor::new(candidate)).map_err(|_| "Invalid HWPX archive")?;
    if zip.len() > 100_000 {
        return Err("Too many HWPX entries".into());
    }
    let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
    let mut names = HashSet::new();
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i).map_err(|_| "Invalid HWPX entry")?;
        let name = entry.name().to_owned();
        if !names.insert(name.clone()) {
            return Err("Duplicate HWPX entry".into());
        }
        if let Some((expected, zones, wraps)) = placement.remove(&name) {
            let method = entry.compression();
            let xml = bounded(&mut entry)?;
            let patched = crate::table_zones::inject(&zones, patch_section(&xml, &expected)?)?;
            let patched = crate::table_audit::patch_wraps(patched, wraps)?;
            writer
                .start_file(
                    name,
                    zip::write::SimpleFileOptions::default().compression_method(method),
                )
                .map_err(|_| "Cannot write HWPX section")?;
            writer
                .write_all(&patched)
                .map_err(|_| "Cannot write HWPX section")?;
        } else if name.starts_with("Contents/section") && name.ends_with(".xml") {
            return Err("Unexpected HWPX section".into());
        } else {
            writer
                .raw_copy_file(entry)
                .map_err(|_| "Cannot copy HWPX entry")?;
        }
    }
    if !placement.is_empty() {
        return Err("Missing HWPX section".into());
    }
    Ok(writer
        .finish()
        .map_err(|_| "Cannot finish HWPX archive")?
        .into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn repairs_supported_position_and_rejects_wrong_identity() {
        let p = Placement {
            paper: false,
            id: 123,
            z: 4,
            inline: false,
            flow: true,
            affect: true,
            paragraph: true,
            x: 0,
            y: 1451,
            width: 21415,
            height: 3066,
            protect: false,
        };
        let xml=br#"<sec><tbl id="123" zOrder="0" textWrap="TOP_AND_BOTTOM" textFlow="BOTH_SIDES"><sz width="20000" height="2500" protect="0" widthRelTo="ABSOLUTE" heightRelTo="ABSOLUTE"/><pos treatAsChar="0" affectLSpacing="0" flowWithText="1" allowOverlap="0" holdAnchorAndSO="0" vertRelTo="PARA" horzRelTo="COLUMN" vertAlign="TOP" horzAlign="LEFT" vertOffset="0" horzOffset="0"/></tbl></sec>"#;
        let result = String::from_utf8(patch_section(xml, &[p.clone()]).unwrap()).unwrap();
        assert!(result.contains("zOrder=\"4\""));
        assert!(result.contains("vertOffset=\"1451\""));
        assert!(result.contains("affectLSpacing=\"1\""));
        assert!(result.contains("horzRelTo=\"PARA\""));
        assert!(result.contains("width=\"21415\""));
        assert!(result.contains("height=\"3066\""));
        let mut wrong = p;
        wrong.id = 124;
        assert!(patch_section(xml, &[wrong]).is_err());
    }
}
