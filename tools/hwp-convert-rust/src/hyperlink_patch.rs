//! Reconstruct independently recognized HWP hyperlink metadata in HWPX candidates.
use crate::hyperlink_wire::Hyperlink;
use quick_xml::{events::{BytesStart, Event}, Reader, XmlVersion};
use std::io::{Cursor, Read, Write};

fn attribute(element: &BytesStart<'_>, key: &str) -> Result<String, String> {
    let mut result = None;
    for item in element.attributes() {
        let item = item.map_err(|_| "Invalid hyperlink XML attribute")?;
        if item.key.as_ref() == key && result.replace(item.value.to_string()).is_some() {
            return Err("Duplicate hyperlink XML attribute".into());
        }
    }
    result.ok_or_else(|| "Missing hyperlink XML attribute".into())
}

fn replacements(link: &Hyperlink) -> Result<(Vec<u8>, Vec<u8>, Vec<u8>), String> {
    let shape = link.char_shape.ok_or("Missing source hyperlink character style")?;
    let run = format!("<hp:run charPrIDRef=\"{shape}\">");
    let command = quick_xml::escape::escape(&link.command);
    let path = quick_xml::escape::escape(&link.url);
    let begin = format!(concat!(
        "<hp:fieldBegin id=\"{id}\" type=\"HYPERLINK\" name=\"\" editable=\"0\" dirty=\"1\" zorder=\"-1\" fieldid=\"627600491\" metaTag=\"\">",
        "<hp:parameters cnt=\"6\" name=\"\"><hp:integerParam name=\"Prop\">0</hp:integerParam>",
        "<hp:stringParam name=\"Command\">{command}</hp:stringParam><hp:stringParam name=\"Path\">{path}</hp:stringParam>",
        "<hp:stringParam name=\"Category\">HWPHYPERLINK_TYPE_URL</hp:stringParam>",
        "<hp:stringParam name=\"TargetType\">HWPHYPERLINK_TARGET_BOOKMARK</hp:stringParam>",
        "<hp:stringParam name=\"DocOpenType\">HWPHYPERLINK_JUMP_CURRENTTAB</hp:stringParam></hp:parameters></hp:fieldBegin>"
    ), id=link.id, command=command, path=path);
    let end = format!("<hp:fieldEnd beginIDRef=\"{}\" fieldid=\"627600491\"/>", link.id);
    Ok((run.into_bytes(), begin.into_bytes(), end.into_bytes()))
}

pub(crate) fn patch_section(xml: &[u8], links: &[Hyperlink]) -> Result<Vec<u8>, String> {
    if links.is_empty() || links.len() > 1024 { return Err("Invalid hyperlink count".into()); }
    let mut reader = Reader::from_reader(xml);
    let mut patches: Vec<(usize, usize, Vec<u8>)> = Vec::new();
    let mut current_run = None;
    let mut active: Option<((usize, usize), String, String)> = None;
    let mut completed = 0usize;
    let mut used_runs = std::collections::HashSet::new();
    let mut old_ids = std::collections::HashSet::new();
    let mut new_ids = std::collections::HashSet::new();
    if links.iter().any(|link| !new_ids.insert(link.id)) { return Err("Duplicate source hyperlink ID".into()); }
    loop {
        let start = reader.buffer_position() as usize;
        match reader.read_event().map_err(|_| "Invalid candidate XML")? {
            Event::Start(e) if e.local_name().as_ref() == "run" => {
                if current_run.is_some() || e.name().as_ref() != "hp:run" || e.attributes().count() != 1 || attribute(&e, "charPrIDRef")?.parse::<u32>().is_err() { return Err("Unsupported candidate hyperlink run".into()); }
                current_run = Some((start, reader.buffer_position() as usize));
            }
            Event::End(e) if e.local_name().as_ref() == "run" => {
                if active.is_some() { return Err("Hyperlink spans multiple candidate runs".into()); }
                current_run = None;
            }
            Event::Start(e) if e.local_name().as_ref() == "fieldBegin" => {
                if active.is_some() || attribute(&e, "type")? != "HYPERLINK" { return Err("Ambiguous candidate hyperlink".into()); }
                let link = links.get(completed).ok_or("Unexpected candidate hyperlink")?;
                let run = current_run.ok_or("Missing candidate hyperlink run")?;
                if !used_runs.insert(run.0) { return Err("Multiple hyperlinks share one candidate run".into()); }
                let id = attribute(&e, "id")?;
                let field_id = attribute(&e, "fieldid")?;
                if id.parse::<u32>().ok().filter(|v| *v > 0).is_none() || field_id.parse::<u32>().ok().filter(|v| *v > 0).is_none() || !old_ids.insert(id.clone()) { return Err("Invalid candidate hyperlink ID".into()); }
                let mut depth = 1usize; let mut path_depth = None; let mut path_value = None;
                while depth > 0 {
                    match reader.read_event().map_err(|_| "Invalid candidate hyperlink XML")? {
                        Event::Start(child) => {
                            depth += 1;
                            if child.local_name().as_ref() == "fieldBegin" { return Err("Nested candidate field".into()); }
                            if child.local_name().as_ref() == "stringParam" && attribute(&child, "name")? == "Path" {
                                if path_depth.is_some() || path_value.is_some() { return Err("Duplicate candidate hyperlink path".into()); }
                                path_depth = Some(depth);
                            }
                        }
                        Event::Text(text) if path_depth == Some(depth) => {
                            if path_value.is_some() { return Err("Ambiguous candidate hyperlink path".into()); }
                            let decoded = text.xml_content(XmlVersion::Explicit1_0);
                            path_value = Some(quick_xml::escape::unescape(&decoded).map_err(|_| "Invalid hyperlink path entity")?.into_owned());
                        }
                        Event::End(_) => { if path_depth == Some(depth) { path_depth = None; } depth = depth.checked_sub(1).ok_or("Invalid hyperlink XML depth")?; }
                        Event::DocType(_) | Event::Eof => return Err("Invalid candidate hyperlink XML".into()),
                        _ => {}
                    }
                }
                if path_value.as_deref() != Some(link.url.as_str()) { return Err("Candidate hyperlink destination differs".into()); }
                let (run_xml, begin_xml, _) = replacements(link)?;
                patches.push((run.0, run.1, run_xml));
                patches.push((start, reader.buffer_position() as usize, begin_xml));
                active = Some((run, id, field_id));
            }
            Event::Empty(e) if e.local_name().as_ref() == "fieldEnd" => {
                let (run, id, field_id) = active.take().ok_or("Unexpected candidate hyperlink end")?;
                if current_run != Some(run) || attribute(&e, "beginIDRef")? != id || attribute(&e, "fieldid")? != field_id { return Err("Mismatched candidate hyperlink IDs".into()); }
                let (_, _, end_xml) = replacements(&links[completed])?;
                patches.push((start, reader.buffer_position() as usize, end_xml));
                completed += 1;
            }
            Event::DocType(_) => return Err("Candidate XML DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if active.is_some() || completed != links.len() { return Err("Candidate hyperlink count differs".into()); }
    let mut out = Vec::new(); let mut cursor = 0usize;
    for (start, end, replacement) in patches {
        if start < cursor || start > end || end > xml.len() { return Err("Invalid candidate hyperlink ranges".into()); }
        out.extend_from_slice(&xml[cursor..start]); out.extend_from_slice(&replacement); cursor = end;
    }
    out.extend_from_slice(&xml[cursor..]);
    Ok(out)
}

pub(crate) fn patch_archive(source: &[u8], links: &[Hyperlink]) -> Result<Vec<u8>, String> {
    let mut input = zip::ZipArchive::new(Cursor::new(source)).map_err(|_| "Invalid candidate archive")?;
    if input.len() > 100_000 { return Err("Too many candidate entries".into()); }
    let mut output = zip::ZipWriter::new(Cursor::new(Vec::new()));
    let mut names = std::collections::HashSet::new(); let mut found = false;
    for i in 0..input.len() {
        let mut entry = input.by_index(i).map_err(|_| "Invalid candidate entry")?;
        let name = entry.name().to_owned();
        if !names.insert(name.clone()) { return Err("Duplicate candidate entry".into()); }
        if name.starts_with("Contents/section") && name.ends_with(".xml") && name != "Contents/section0.xml" { return Err("Multiple candidate sections are not yet supported".into()); }
        if name == "Contents/section0.xml" {
            if found || entry.size() > 128 * 1024 * 1024 { return Err("Invalid candidate section".into()); }
            found = true; let method = entry.compression(); let mut xml = Vec::new();
            entry.by_ref().take(128 * 1024 * 1024 + 1).read_to_end(&mut xml).map_err(|_| "Cannot read candidate section")?;
            if xml.len() > 128 * 1024 * 1024 { return Err("Candidate section exceeds limit".into()); }
            let patched = patch_section(&xml, links)?;
            output.start_file(name, zip::write::SimpleFileOptions::default().compression_method(method)).map_err(|_| "Cannot write candidate section")?;
            output.write_all(&patched).map_err(|_| "Cannot write candidate section")?;
        } else { output.raw_copy_file(entry).map_err(|_| "Cannot copy candidate entry")?; }
    }
    if !found { return Err("Missing candidate section".into()); }
    Ok(output.finish().map_err(|_| "Cannot finish candidate archive")?.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reconstructs_confirmed_options_and_rejects_changed_destination() {
        let link = Hyperlink { id: 123, url: "https://example.com".into(), command: "https\\://example.com;1;0;0;".into(), char_shape: Some(7) };
        let xml = br#"<sec xmlns:hp="urn:test"><hp:run charPrIDRef="0"><hp:fieldBegin id="1" type="HYPERLINK" fieldid="2"><hp:parameters><hp:stringParam name="Path">https://example.com</hp:stringParam></hp:parameters></hp:fieldBegin><hp:t>label</hp:t><hp:fieldEnd beginIDRef="1" fieldid="2"/></hp:run></sec>"#;
        let patched = String::from_utf8(patch_section(xml, std::slice::from_ref(&link)).unwrap()).unwrap();
        assert!(patched.contains("https\\://example.com;1;0;0;"));
        assert!(patched.contains("HWPHYPERLINK_JUMP_CURRENTTAB"));
        assert!(patched.contains("beginIDRef=\"123\" fieldid=\"627600491\""));
        assert!(patched.contains("<hp:run charPrIDRef=\"7\">"));
        let changed = String::from_utf8(xml.to_vec()).unwrap().replace("https://example.com", "https://other.example");
        assert!(patch_section(changed.as_bytes(), std::slice::from_ref(&link)).is_err());
        let changed = String::from_utf8(xml.to_vec()).unwrap().replace("beginIDRef=\"1\"", "beginIDRef=\"9\"");
        assert!(patch_section(changed.as_bytes(), std::slice::from_ref(&link)).is_err());
    }
    #[test]
    fn keeps_multiple_links_separate_and_rejects_swapped_destinations() {
        let mut links = vec![
            Hyperlink { id: 123, url: "https://example.com".into(), command: "https\\://example.com;1;0;0;".into(), char_shape: Some(7) },
            Hyperlink { id: 456, url: "https://example.net".into(), command: "https\\://example.net;1;0;0;".into(), char_shape: Some(8) },
        ];
        let xml = br#"<sec xmlns:hp="urn:test"><hp:run charPrIDRef="0"><hp:fieldBegin id="1" type="HYPERLINK" fieldid="2"><hp:parameters><hp:stringParam name="Path">https://example.com</hp:stringParam></hp:parameters></hp:fieldBegin><hp:t>A</hp:t><hp:fieldEnd beginIDRef="1" fieldid="2"/></hp:run><hp:run charPrIDRef="0"><hp:fieldBegin id="3" type="HYPERLINK" fieldid="4"><hp:parameters><hp:stringParam name="Path">https://example.net</hp:stringParam></hp:parameters></hp:fieldBegin><hp:t>B</hp:t><hp:fieldEnd beginIDRef="3" fieldid="4"/></hp:run></sec>"#;
        let result = String::from_utf8(patch_section(xml, &links).unwrap()).unwrap();
        assert!(result.contains("<hp:run charPrIDRef=\"7\">"));
        assert!(result.contains("<hp:run charPrIDRef=\"8\">"));
        assert!(result.contains("beginIDRef=\"123\""));
        assert!(result.contains("beginIDRef=\"456\""));
        links.swap(0, 1);
        assert!(patch_section(xml, &links).is_err());
        links[1].id = links[0].id;
        assert!(patch_section(xml, &links).is_err());
    }
    #[test]
    fn reconstructs_hancom_hyperlink_candidate() {
        let source = include_bytes!("../../../tests/fixtures/source/native-hyperlink-fixture.hwp");
        let links = crate::hyperlink_wire::collect(source).unwrap();
        assert_eq!(links.len(), 1);
        let converted = hwpforge_convert::ops::convert_hwp5(source, &Default::default()).unwrap();
        assert!(converted.warnings.is_empty());
        let archive = patch_archive(&converted.bytes, &links).unwrap();
        crate::text_audit::compare(source, &archive).unwrap();
        let mut original = zip::ZipArchive::new(Cursor::new(&converted.bytes)).unwrap();
        let mut rebuilt = zip::ZipArchive::new(Cursor::new(&archive)).unwrap();
        assert_eq!(original.len(), rebuilt.len());
        for i in 0..original.len() {
            let mut a = original.by_index(i).unwrap(); let mut b = rebuilt.by_index(i).unwrap();
            assert_eq!(a.name(), b.name()); assert_eq!(a.compression(), b.compression());
            if a.name() != "Contents/section0.xml" {
                let mut av = Vec::new(); let mut bv = Vec::new(); a.read_to_end(&mut av).unwrap(); b.read_to_end(&mut bv).unwrap(); assert_eq!(av, bv);
            }
        }
    }
}
