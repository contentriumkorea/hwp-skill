//! Restore verified column transitions in an unpromoted HWPX.
use crate::column_audit::{self, Column};
use flate2::read::DeflateDecoder;
use quick_xml::{events::Event, Reader};
use std::{
    collections::{BTreeMap, HashSet},
    io::{Cursor, Read, Write},
};
const LIMIT: u64 = 128 * 1024 * 1024;
fn bounded(mut input: impl Read) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    input
        .by_ref()
        .take(LIMIT + 1)
        .read_to_end(&mut out)
        .map_err(|_| "Cannot read column data")?;
    if out.len() as u64 > LIMIT {
        return Err("Column data exceeds limit".into());
    }
    Ok(out)
}
fn markup(c: &Column) -> String {
    let equal = if c.widths.is_empty() { 1 } else { 0 };
    let start=format!("<hp:ctrl><hp:colPr id=\"\" type=\"NEWSPAPER\" layout=\"LEFT\" colCount=\"{}\" sameSz=\"{}\" sameGap=\"{}\"",c.count,equal,c.gap);
    if !c.widths.is_empty() {
        let cols = c
            .widths
            .iter()
            .map(|(width, gap)| format!("<hp:colSz width=\"{width}\" gap=\"{gap}\"/>"))
            .collect::<String>();
        return format!("{start}>{cols}</hp:colPr></hp:ctrl>");
    }
    match &c.line {
        None => format!("{start}/></hp:ctrl>"),
        Some(line) => format!(
            "{start}><hp:colLine type=\"{}\" width=\"{}\" color=\"{}\"/></hp:colPr></hp:ctrl>",
            line.kind, line.width, line.color
        ),
    }
}
fn patch_section(xml: &[u8], source: &[Column]) -> Result<Vec<u8>, String> {
    if source.is_empty() {
        return Err("Missing source column".into());
    }
    let existing = column_audit::xml(xml)?;
    if existing.len() != 1 || existing[0].paragraph != 0 {
        return Err("Initial HWPX column missing or transitions already exist".into());
    }
    if existing[0] != source[0] {
        let mut reader = Reader::from_reader(xml);
        let mut start = None;
        let mut end = None;
        let mut inside = 0usize;
        loop {
            let before = reader.buffer_position() as usize;
            let event = reader
                .read_event()
                .map_err(|_| "Invalid candidate column XML")?;
            match event {
                Event::Start(ref e) if e.local_name().as_ref() == "colPr" && start.is_none() => {
                    start = Some(before);
                    inside = 1;
                }
                Event::Empty(ref e) if e.local_name().as_ref() == "colPr" && start.is_none() => {
                    start = Some(before);
                    end = Some(reader.buffer_position() as usize);
                    break;
                }
                Event::Start(_) if inside > 0 => inside += 1,
                Event::End(_) if inside > 0 => {
                    inside -= 1;
                    if inside == 0 {
                        end = Some(reader.buffer_position() as usize);
                        break;
                    }
                }
                Event::Eof => break,
                _ => {}
            }
        }
        let (start, end) = (
            start.ok_or("Missing initial column")?,
            end.ok_or("Unclosed initial column")?,
        );
        let wrapped = markup(&source[0]);
        let raw = wrapped
            .strip_prefix("<hp:ctrl>")
            .and_then(|s| s.strip_suffix("</hp:ctrl>"))
            .ok_or("Invalid column markup")?;
        let mut replaced = Vec::new();
        replaced.extend_from_slice(&xml[..start]);
        replaced.extend_from_slice(raw.as_bytes());
        replaced.extend_from_slice(&xml[end..]);
        if column_audit::xml(&replaced)? != source[..1] {
            return Err("Initial HWPX column restoration failed".into());
        }
        return patch_section(&replaced, source);
    }
    if source.len() == 1 {
        return Ok(xml.to_vec());
    }
    let mut reader = Reader::from_reader(xml);
    let mut depth = 0usize;
    let mut count = 0usize;
    let mut stack: Vec<(usize, usize)> = Vec::new();
    let mut wanted: BTreeMap<usize, &Column> =
        source.iter().skip(1).map(|c| (c.paragraph, c)).collect();
    if wanted.len() != source.len() - 1 {
        return Err("Ambiguous HWP column anchor".into());
    }
    let mut insertions: Vec<(usize, Vec<u8>)> = Vec::new();
    loop {
        let event = reader
            .read_event()
            .map_err(|_| "Invalid candidate column XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                match e.local_name().as_ref() {
                    "p" => {
                        if empty {
                            return Err("Empty candidate paragraph".into());
                        }
                        stack.push((count, depth));
                        count += 1;
                    }
                    "run" if stack.last().is_some_and(|(_, pdepth)| depth == pdepth + 1) => {
                        let para = stack.last().unwrap().0;
                        if let Some(column) = wanted.remove(&para) {
                            if empty {
                                return Err("Column anchor has an empty run".into());
                            }
                            insertions.push((
                                reader.buffer_position() as usize,
                                markup(column).into_bytes(),
                            ));
                        }
                    }
                    _ => {}
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth
                    .checked_sub(1)
                    .ok_or("Invalid candidate column nesting")?;
                if e.local_name().as_ref() == "p"
                    && stack.pop().is_none_or(|(_, pdepth)| pdepth != depth)
                {
                    return Err("Invalid candidate paragraph closure".into());
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || !stack.is_empty() || !wanted.is_empty() {
        return Err("Missing HWPX column anchor".into());
    }
    let mut out = Vec::new();
    let mut at = 0;
    for (pos, data) in insertions {
        if pos < at || pos > xml.len() {
            return Err("Invalid HWPX column insertion".into());
        }
        out.extend_from_slice(&xml[at..pos]);
        out.extend_from_slice(&data);
        at = pos;
    }
    out.extend_from_slice(&xml[at..]);
    if column_audit::xml(&out)? != source {
        return Err("Restored HWPX columns do not match source".into());
    }
    Ok(out)
}
pub(crate) fn patch_archive(source: &[u8], candidate: &[u8]) -> Result<Vec<u8>, String> {
    let mut c =
        cfb::CompoundFile::open(Cursor::new(source)).map_err(|_| "Invalid HWP compound file")?;
    let header = bounded(
        c.open_stream("/FileHeader")
            .map_err(|_| "Missing HWP header")?,
    )?;
    if header.len() < 40 {
        return Err("Truncated HWP header".into());
    }
    let compressed = u32::from_le_bytes(header[36..40].try_into().unwrap()) & 1 != 0;
    let mut sections = BTreeMap::new();
    for e in c
        .read_storage("/BodyText")
        .map_err(|_| "Missing HWP body")?
    {
        if !e.is_stream() || sections.len() >= 4096 {
            return Err("Invalid HWP body storage".into());
        }
        let name = e.name();
        let suffix = name.strip_prefix("Section").ok_or("Invalid HWP section")?;
        let i: usize = suffix.parse().map_err(|_| "Invalid HWP section")?;
        if suffix != i.to_string() || sections.insert(i, format!("/BodyText/{name}")).is_some() {
            return Err("Ambiguous HWP sections".into());
        }
    }
    if sections.is_empty() || sections.keys().enumerate().any(|(i, n)| i != *n) {
        return Err("Ambiguous HWP sections".into());
    }
    let mut mapped = BTreeMap::new();
    let mut changed = false;
    for (i, path) in sections {
        let raw = bounded(c.open_stream(path).map_err(|_| "Missing HWP section")?)?;
        let body = if compressed {
            bounded(DeflateDecoder::new(raw.as_slice()))?
        } else {
            raw
        };
        let columns = column_audit::native(&body)?;
        changed |= columns.len() > 1
            || !columns[0].widths.is_empty()
            || (columns[0].count == 1 && columns[0].gap != 0);
        mapped.insert(format!("Contents/section{i}.xml"), columns);
    }
    if !changed {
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
        let mut e = zip.by_index(i).map_err(|_| "Invalid HWPX entry")?;
        let name = e.name().to_owned();
        if !names.insert(name.clone()) {
            return Err("Duplicate HWPX entry".into());
        }
        if let Some(columns) = mapped.remove(&name) {
            let method = e.compression();
            let xml = bounded(&mut e)?;
            let patched = patch_section(&xml, &columns)?;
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
                .raw_copy_file(e)
                .map_err(|_| "Cannot copy HWPX entry")?;
        }
    }
    if !mapped.is_empty() {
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
    use crate::column_audit::Line;
    #[test]
    fn restores_column_transitions_at_paragraph_start() {
        let source = vec![
            Column {
                in_cell: false,
                paragraph: 0,
                count: 1,
                gap: 0,
                widths: vec![],
                line: None,
            },
            Column {
                in_cell: false,
                paragraph: 1,
                count: 2,
                gap: 2268,
                widths: vec![],
                line: Some(Line {
                    kind: "DASH_DOT".into(),
                    width: "0.4 mm".into(),
                    color: "#00FF00".into(),
                }),
            },
            Column {
                in_cell: false,
                paragraph: 2,
                count: 1,
                gap: 2268,
                widths: vec![],
                line: None,
            },
        ];
        let xml=br#"<sec><p><run><colPr type="NEWSPAPER" layout="LEFT" colCount="1" sameSz="1" sameGap="0"/></run></p><p><run><t>one</t></run></p><p><run><t>two</t></run></p></sec>"#;
        let output = patch_section(xml, &source).unwrap();
        assert_eq!(column_audit::xml(&output).unwrap(), source);
        let text = String::from_utf8(output).unwrap();
        assert!(text.contains("</hp:ctrl><t>one</t>"));
        assert!(text.contains("</hp:ctrl><t>two</t>"));
        let mut wrong = source.clone();
        wrong[1].paragraph = 5;
        assert!(patch_section(xml, &wrong).is_err());
        let mut unequal = source.clone();
        unequal[1].gap = 0;
        unequal[1].line = None;
        unequal[1].widths = vec![(10339, 1747), (20682, 0)];
        let output = patch_section(xml, &unequal).unwrap();
        assert_eq!(column_audit::xml(&output).unwrap(), unequal);
        assert!(String::from_utf8(output)
            .unwrap()
            .contains("<hp:colSz width=\"10339\" gap=\"1747\"/>"));
        let initial = vec![Column {
            in_cell: false,
            paragraph: 0,
            count: 2,
            gap: 0,
            widths: vec![(10339, 1747), (20682, 0)],
            line: None,
        }];
        let initial_xml=br#"<sec><p><run><ctrl><colPr type="NEWSPAPER" layout="LEFT" colCount="2" sameSz="1" sameGap="0"/></ctrl><t>text</t></run></p></sec>"#;
        let result = patch_section(initial_xml, &initial).unwrap();
        assert_eq!(column_audit::xml(&result).unwrap(), initial);
    }
}
