//! Preserve and verify HWP paragraph automatic spacing for every style.
use crate::paragraph_audit::{attribute, id, records};
use flate2::read::DeflateDecoder;
use quick_xml::{events::Event, Reader};
use std::{collections::HashSet, io::{Cursor, Read, Write}};

const LIMIT: u64 = 128 * 1024 * 1024;

fn bounded(mut input: impl Read) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    input.by_ref().take(LIMIT + 1).read_to_end(&mut out).map_err(|_| "Cannot read spacing data")?;
    if out.len() as u64 > LIMIT { return Err("Spacing data exceeds limit".into()); }
    Ok(out)
}

fn source_styles(docinfo: &[u8]) -> Result<Vec<(bool, bool)>, String> {
    let mut styles = Vec::new();
    for (tag, payload) in records(docinfo)? {
        if tag != 0x19 { continue; }
        if payload.len() < 42 { return Err("Truncated HWP paragraph style".into()); }
        let flags = if payload.len() >= 46 { u32::from_le_bytes(payload[42..46].try_into().unwrap()) } else { 0 };
        styles.push((flags & 0x10 != 0, flags & 0x20 != 0));
    }
    if styles.is_empty() { return Err("Missing HWP paragraph styles".into()); }
    Ok(styles)
}

// The converter emits one sequential HWPX paragraph style per source style.
// Reject a changed mapping, a duplicate, or unexpected markup rather than guessing.
fn header_xml(xml: &[u8], styles: &[(bool, bool)], repair: bool) -> Result<Vec<u8>, String> {
    let mut reader = Reader::from_reader(xml);
    let mut depth = 0usize;
    let mut current: Option<(usize, usize, bool)> = None;
    let mut seen = HashSet::new();
    let mut edits = Vec::new();
    loop {
        let before = reader.buffer_position() as usize;
        let event = reader.read_event().map_err(|_| "Invalid HWPX spacing XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                if e.local_name().as_ref() == "paraPr" {
                    if empty || current.is_some() { return Err("Invalid HWPX paragraph style".into()); }
                    let key = id(e, "id")? as usize;
                    if key >= styles.len() || !seen.insert(key) { return Err("Ambiguous HWPX paragraph style IDs".into()); }
                    current = Some((key, depth, false));
                } else if e.local_name().as_ref() == "autoSpacing" {
                    if let Some((key, parent, found)) = current.as_mut() {
                        if depth == *parent + 1 {
                            if *found || !empty { return Err("Invalid HWPX automatic spacing".into()); }
                            *found = true;
                            let parse = |name| -> Result<bool, String> {
                                match attribute(e, name)?.as_str() { "0" | "false" => Ok(false), "1" | "true" => Ok(true), _ => Err("Invalid HWPX spacing flag".into()) }
                            };
                            if e.attributes().count() != 2 { return Err("Unexpected HWPX automatic spacing attributes".into()); }
                            let actual = (parse("eAsianEng")?, parse("eAsianNum")?);
                            let expected = styles[*key];
                            if repair {
                                if actual != (false, false) { return Err("Unexpected candidate automatic spacing".into()); }
                                let name = e.name().as_ref().to_owned();
                                let replacement = format!("<{name} eAsianEng=\"{}\" eAsianNum=\"{}\"/>", u8::from(expected.0), u8::from(expected.1));
                                edits.push((before, reader.buffer_position() as usize, replacement.into_bytes()));
                            } else if actual != expected { return Err("HWP and HWPX automatic spacing differs".into()); }
                        }
                    }
                }
                if !empty { depth += 1; }
            }
            Event::End(ref e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX header nesting")?;
                if e.local_name().as_ref() == "paraPr" {
                    let (_, parent, found) = current.take().ok_or("Missing HWPX paragraph style")?;
                    if parent != depth || !found { return Err("Missing HWPX automatic spacing".into()); }
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || current.is_some() || seen.len() != styles.len() { return Err("Incomplete HWPX paragraph styles".into()); }
    if !repair { return Ok(Vec::new()); }
    let mut output = Vec::new(); let mut cursor = 0usize;
    for (start, end, replacement) in edits {
        if start < cursor || end < start || end > xml.len() { return Err("Invalid HWPX spacing edit".into()); }
        output.extend_from_slice(&xml[cursor..start]); output.extend_from_slice(&replacement); cursor = end;
    }
    output.extend_from_slice(&xml[cursor..]);
    header_xml(&output, styles, false)?;
    Ok(output)
}

pub(crate) fn verify(docinfo: &[u8], target_header: &[u8]) -> Result<(), String> {
    header_xml(target_header, &source_styles(docinfo)?, false).map(|_| ())
}

pub(crate) fn patch_archive(source: &[u8], candidate: &[u8]) -> Result<Vec<u8>, String> {
    let mut c = cfb::CompoundFile::open(Cursor::new(source)).map_err(|_| "Invalid HWP compound file")?;
    let header = bounded(c.open_stream("/FileHeader").map_err(|_| "Missing HWP header")?)?;
    if header.len() < 40 { return Err("Truncated HWP header".into()); }
    let compressed = u32::from_le_bytes(header[36..40].try_into().unwrap()) & 1 != 0;
    let raw = bounded(c.open_stream("/DocInfo").map_err(|_| "Missing HWP DocInfo")?)?;
    let docinfo = if compressed { bounded(DeflateDecoder::new(raw.as_slice()))? } else { raw };
    let styles = source_styles(&docinfo)?;
    if !styles.iter().any(|&(english, number)| english || number) { return Err("Spacing warning without source flags".into()); }
    let mut zip = zip::ZipArchive::new(Cursor::new(candidate)).map_err(|_| "Invalid HWPX archive")?;
    if zip.len() > 100_000 { return Err("Too many HWPX entries".into()); }
    let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
    let mut names = HashSet::new(); let mut found = false;
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i).map_err(|_| "Invalid HWPX entry")?;
        let name = entry.name().to_owned();
        if !names.insert(name.clone()) { return Err("Duplicate HWPX entry".into()); }
        if name == "Contents/header.xml" {
            found = true; let method = entry.compression();
            let xml = bounded(&mut entry)?; let patched = header_xml(&xml, &styles, true)?;
            writer.start_file(name, zip::write::SimpleFileOptions::default().compression_method(method)).map_err(|_| "Cannot write HWPX header")?;
            writer.write_all(&patched).map_err(|_| "Cannot write HWPX header")?;
        } else { writer.raw_copy_file(entry).map_err(|_| "Cannot copy HWPX entry")?; }
    }
    if !found { return Err("Missing HWPX header".into()); }
    Ok(writer.finish().map_err(|_| "Cannot finish HWPX archive")?.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn restores_each_spacing_combination_and_rejects_ambiguous_styles() {
        let styles = [(false,false), (true,false), (false,true), (true,true)];
        let xml = br#"<h><paraPr id="0"><autoSpacing eAsianEng="0" eAsianNum="0"/></paraPr><paraPr id="1"><autoSpacing eAsianEng="0" eAsianNum="0"/></paraPr><paraPr id="2"><autoSpacing eAsianEng="0" eAsianNum="0"/></paraPr><paraPr id="3"><autoSpacing eAsianEng="0" eAsianNum="0"/></paraPr></h>"#;
        let output = header_xml(xml, &styles, true).unwrap();
        assert!(header_xml(&output, &styles, false).is_ok());
        assert!(header_xml(xml, &styles, false).is_err());
        let damaged = String::from_utf8(output).unwrap().replacen("eAsianEng=\"1\"", "eAsianEng=\"0\"", 1);
        assert!(header_xml(damaged.as_bytes(), &styles, false).is_err());
        assert!(header_xml(br#"<h><paraPr id="1"><autoSpacing eAsianEng="0" eAsianNum="0"/></paraPr></h>"#, &styles, true).is_err());
        let duplicate = String::from_utf8(xml.to_vec()).unwrap().replacen("id=\"3\"", "id=\"2\"", 1);
        assert!(header_xml(duplicate.as_bytes(), &styles, true).is_err());
        let unknown = String::from_utf8(xml.to_vec()).unwrap().replacen("eAsianNum=\"0\"", "eAsianNum=\"0\" vendor=\"1\"", 1);
        assert!(header_xml(unknown.as_bytes(), &styles, true).is_err());
        let nonzero = String::from_utf8(xml.to_vec()).unwrap().replacen("eAsianEng=\"0\"", "eAsianEng=\"1\"", 1);
        assert!(header_xml(nonzero.as_bytes(), &styles, true).is_err());
    }
}
