//! Restore one narrowly identified HWP section-presentation configuration.
use flate2::read::DeflateDecoder;
use quick_xml::{events::Event, Reader};
use std::{
    collections::{BTreeMap, HashSet},
    io::{Cursor, Read, Write},
};

const LIMIT: u64 = 128 * 1024 * 1024;
const PRESENTATION: &str = r##"<hp:presentation xmlns:hp="http://www.hancom.co.kr/hwpml/2011/paragraph" xmlns:hc="http://www.hancom.co.kr/hwpml/2011/core" effect="none" soundIDRef="" invertText="1" autoshow="0" showtime="0" applyto="WholeDoc"><hc:fillBrush><hc:gradation type="LINEAR" angle="0" centerX="50" centerY="0" step="100" colorNum="2" stepCenter="50" alpha="0"><hc:color value="#0000FF"/><hc:color value="#000000"/></hc:gradation></hc:fillBrush></hp:presentation>"##;

fn bounded(mut reader: impl Read) -> Result<Vec<u8>, String> {
    let mut bytes = Vec::new();
    reader
        .by_ref()
        .take(LIMIT + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "Cannot read section presentation")?;
    if bytes.len() as u64 > LIMIT {
        return Err("Section presentation data exceeds limit".into());
    }
    Ok(bytes)
}

/// Locate exactly one section definition and its existing presentation child.
/// When injecting, a preexisting presentation is always rejected.
fn inspect(xml: &[u8], expected: bool, insert: bool) -> Result<Vec<u8>, String> {
    let mut reader = Reader::from_reader(xml);
    let (mut depth, mut sec_depth, mut sections, mut presentations) =
        (0usize, None, 0usize, 0usize);
    let (mut begin, mut end, mut insertion) = (None, None, None);
    loop {
        let at = reader.buffer_position() as usize;
        let event = reader
            .read_event()
            .map_err(|_| "Invalid section presentation XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                if e.local_name().as_ref() == "secPr" {
                    if empty || sec_depth.is_some() {
                        return Err("Invalid HWPX section definition".into());
                    }
                    sections += 1;
                    sec_depth = Some(depth);
                } else if e.local_name().as_ref() == "presentation"
                    && sec_depth.is_some_and(|d| depth == d + 1)
                {
                    if empty || begin.is_some() {
                        return Err("Invalid HWPX section presentation".into());
                    }
                    presentations += 1;
                    begin = Some(at);
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(ref e) => {
                depth = depth.checked_sub(1).ok_or("Invalid section XML nesting")?;
                if e.local_name().as_ref() == "presentation"
                    && sec_depth.is_some_and(|d| depth == d + 1)
                {
                    end = Some(reader.buffer_position() as usize);
                }
                if e.local_name().as_ref() == "secPr" {
                    if sec_depth != Some(depth) {
                        return Err("Invalid section definition nesting".into());
                    }
                    insertion = Some(at);
                    sec_depth = None;
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || sec_depth.is_some() || sections != 1 {
        return Err("Missing or duplicate HWPX section definition".into());
    }
    if insert {
        if presentations != 0 {
            return Err("Unexpected candidate section presentation".into());
        }
        if !expected {
            return Ok(xml.to_vec());
        }
        let at = insertion.ok_or("Missing HWPX section definition")?;
        let mut output = Vec::with_capacity(xml.len() + PRESENTATION.len());
        output.extend_from_slice(&xml[..at]);
        output.extend_from_slice(PRESENTATION.as_bytes());
        output.extend_from_slice(&xml[at..]);
        Ok(output)
    } else {
        if expected {
            if presentations != 1
                || begin.zip(end).and_then(|(a, b)| xml.get(a..b)) != Some(PRESENTATION.as_bytes())
            {
                return Err("HWP and HWPX section presentation differs".into());
            }
        } else if presentations != 0 {
            return Err("Unexpected HWPX section presentation".into());
        }
        Ok(Vec::new())
    }
}

pub(crate) fn compare_section(source: &[u8], xml: &[u8]) -> Result<(), String> {
    crate::section_options::process(xml, crate::section_options::source(source)?, false)?;
    inspect(xml, crate::section_data_audit::check(source)?, false).map(|_| ())
}

pub(crate) fn patch_archive(
    source: &[u8],
    candidate: &[u8],
    field_count: usize,
    mark_count: usize,
    click_count: usize,
) -> Result<(Vec<u8>, usize, usize, bool), String> {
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
    let mut paths = BTreeMap::new();
    for e in c
        .read_storage("/BodyText")
        .map_err(|_| "Missing HWP body")?
    {
        if !e.is_stream() || paths.len() >= 4096 {
            return Err("Invalid HWP body storage".into());
        }
        let n = e.name();
        let suffix = n.strip_prefix("Section").ok_or("Invalid HWP section")?;
        let i: usize = suffix.parse().map_err(|_| "Invalid HWP section")?;
        if suffix != i.to_string() || paths.insert(i, format!("/BodyText/{n}")).is_some() {
            return Err("Ambiguous HWP section".into());
        }
    }
    if paths.is_empty() || paths.keys().enumerate().any(|(i, n)| i != *n) {
        return Err("Ambiguous HWP sections".into());
    }
    let single = paths.len() == 1;
    let mut master = None;
    let mut sections = BTreeMap::new();
    let mut any = false;
    let mut field_ids = HashSet::new();
    let mut marks = 0;
    let mut prompts = 0;
    let mut legacy = 0;
    for (i, path) in paths {
        let raw = bounded(c.open_stream(path).map_err(|_| "Missing HWP section")?)?;
        let body = if compressed {
            bounded(DeflateDecoder::new(raw.as_slice()))?
        } else {
            raw
        };
        let options = crate::section_options::source(&body)?;
        let expected = crate::section_data_audit::check(&body)?;
        any |= expected || options.needs_patch();
        let records = crate::paragraph_audit::records(&body)?;
        if records
            .iter()
            .any(|(t, p)| *t == 0x47 && crate::master::declared(p))
        {
            if !single || expected || field_count != 0 || click_count != 0 {
                return Err("Master pages require a single unmixed template".into());
            }
            master = Some(crate::master::source(&body)?);
            any = true;
        }
        let lines = if records.iter().any(|(t, _)| *t == 0x4e) {
            crate::horizontal_line::source(&body)?
        } else {
            Vec::new()
        };
        let rect = if master.is_none() && records.iter().any(|(t, _)| *t == 0x4f) {
            crate::rectangle::source(&body)?
        } else {
            None
        };
        any |= !lines.is_empty() || rect.is_some();
        let mut local_prompts = 0;
        if click_count != 0 {
            local_prompts = records
                .iter()
                .filter(|(t, b)| *t == 0x47 && crate::dynamic_fields::is_prompt(b))
                .count();
            prompts += local_prompts;
            legacy += records
                .iter()
                .filter(|(tag, b)| {
                    *tag == 0x47
                        && crate::dynamic_fields::is_prompt(b)
                        && b.len() >= 21
                        && &b[b.len() - 10..b.len() - 8] == b";\0"
                })
                .count();
        }
        let fields = if field_count > 0 || mark_count > 0 || local_prompts != 0 {
            crate::dynamic_fields::source(&body, &mut field_ids, &mut marks)?
        } else {
            BTreeMap::new()
        };
        any |= !fields.is_empty();
        sections.insert(
            format!("Contents/section{i}.xml"),
            (expected, options, lines, fields, rect),
        );
    }
    if (prompts != 0 || field_count != 0 || mark_count != 0) && prompts != click_count {
        return Err("Mixed filled and blank fields need separate verification".into());
    }
    if field_count + prompts != field_ids.len() || marks != mark_count {
        return Err("Automatic field census differs".into());
    }
    if !any {
        return Ok((candidate.to_vec(), prompts, legacy, false));
    }
    let mut zip =
        zip::ZipArchive::new(Cursor::new(candidate)).map_err(|_| "Invalid HWPX archive")?;
    if zip.len() > 100_000 {
        return Err("Too many HWPX entries".into());
    }
    let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
    let mut names = HashSet::new();
    let mut emitted = false;
    let mut linked = false;
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i).map_err(|_| "Invalid HWPX entry")?;
        let name = entry.name().to_owned();
        if !names.insert(name.clone()) {
            return Err("Duplicate HWPX entry".into());
        }
        if master.is_some() {
            if name == crate::master::PATH {
                return Err("Unexpected existing master".into());
            }
            if name == "Contents/content.hpf" {
                let options = zip::write::SimpleFileOptions::default()
                    .compression_method(entry.compression());
                let hpf = crate::master::manifest(&bounded(&mut entry)?)?;
                writer
                    .start_file(name, options)
                    .map_err(|_| "Cannot write master manifest")?;
                writer
                    .write_all(&hpf)
                    .map_err(|_| "Cannot write master manifest")?;
                linked = true;
                continue;
            }
        }
        if let Some((expected, options, lines, fields, rect)) = sections.remove(&name) {
            let method = entry.compression();
            let xml = bounded(&mut entry)?;
            let patched = inspect(&xml, expected, true)?;
            let patched = if options.needs_patch() {
                crate::section_options::process(&patched, options, true)?
            } else {
                patched
            };
            let patched = if !lines.is_empty() {
                crate::horizontal_line::process(&patched, &lines, true)?
            } else {
                patched
            };
            let patched = if let Some(r) = rect {
                crate::rectangle::process(&patched, &r, true)?
            } else {
                patched
            };
            let patched = if let Some(m) = &master {
                m.separate(&patched)?
            } else {
                patched
            };
            let patched = if !fields.is_empty() {
                crate::dynamic_fields::process(&patched, &fields, true)?
            } else {
                patched
            };
            let patched = if let Some(m) = &master {
                let (body, part) = m.split(&patched)?;
                writer
                    .start_file(
                        crate::master::PATH,
                        zip::write::SimpleFileOptions::default().compression_method(method),
                    )
                    .map_err(|_| "Cannot write master part")?;
                writer
                    .write_all(&part)
                    .map_err(|_| "Cannot write master part")?;
                emitted = true;
                body
            } else {
                patched
            };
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
    if master.is_some() && (!linked || !emitted) {
        return Err("Missing master page output".into());
    }
    if !sections.is_empty() {
        return Err("Missing HWPX section".into());
    }
    Ok((
        writer
            .finish()
            .map_err(|_| "Cannot finish HWPX archive")?
            .into_inner(),
        prompts,
        legacy,
        emitted,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn inserts_expected_presentation_and_detects_changes() {
        let source = br#"<sec><secPr><grid/></secPr></sec>"#;
        let patched = inspect(source, true, true).unwrap();
        assert!(inspect(&patched, true, false).is_ok());
        let changed = String::from_utf8(patched.clone())
            .unwrap()
            .replace("#0000FF", "#FF0000");
        assert!(inspect(changed.as_bytes(), true, false).is_err());
        assert!(inspect(&patched, false, false).is_err());
        assert!(inspect(&patched, true, true).is_err());
        assert!(inspect(source, true, false).is_err());
    }
}
