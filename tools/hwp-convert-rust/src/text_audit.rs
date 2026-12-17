//! Independent, bounded comparison of HWP and HWPX paragraph text.
//! This is a minimum check, not certification of table layout or styling.
use flate2::read::DeflateDecoder;
use quick_xml::{events::Event, Reader, XmlVersion};
use std::io::{Cursor, Read};

#[path = "auto_spacing.rs"]
pub(crate) mod auto_spacing;

const LIMIT: usize = 128 * 1024 * 1024;

fn read_bounded(mut source: impl Read, limit: usize) -> Result<Vec<u8>, String> {
    let mut bytes = Vec::new();
    source
        .by_ref()
        .take(limit as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "Cannot read bounded document stream")?;
    if bytes.len() > limit {
        return Err("Document stream exceeds text audit limit".into());
    }
    Ok(bytes)
}

fn native_text(bytes: &[u8]) -> Result<Vec<u16>, String> {
    if bytes.len() % 2 != 0 {
        return Err("Odd HWP paragraph text length".into());
    }
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < bytes.len() {
        let code = u16::from_le_bytes([bytes[i], bytes[i + 1]]);
        if code >= 32 {
            out.push(code);
            i += 2;
            continue;
        }
        match code {
            9 => out.push(9),
            10 => out.push(10),
            24 => out.push(24),
            30 | 31 => out.push(code),
            _ => {}
        }
        let extended = matches!(code, 1..=9 | 11 | 12 | 14..=23);
        let n = if extended { 16 } else { 2 };
        if i + n > bytes.len() {
            return Err("Truncated HWP paragraph control".into());
        }
        i += n;
    }
    String::from_utf16(&out).map_err(|_| "Invalid HWP paragraph UTF-16")?;
    Ok(out)
}

#[derive(Default)]
struct SectionFeatures {
    master: bool,
    fields: bool,
    lines: bool,
    rectangles: bool,
}

fn native_paragraphs(
    bytes: &[u8],
    features: &mut SectionFeatures,
) -> Result<Vec<Vec<u16>>, String> {
    let mut out: Vec<Vec<u16>> = Vec::new();
    let mut offset = 0usize;
    let mut has_text = false;
    while offset < bytes.len() {
        let head = bytes
            .get(offset..offset + 4)
            .ok_or("Truncated HWP record")?;
        let word = u32::from_le_bytes(head.try_into().unwrap());
        let tag = word & 0x3ff;
        let mut size = (word >> 20) as usize;
        offset += 4;
        if size == 0xfff {
            let extra = bytes
                .get(offset..offset + 4)
                .ok_or("Truncated HWP record size")?;
            size = u32::from_le_bytes(extra.try_into().unwrap()) as usize;
            offset += 4;
        }
        let end = offset
            .checked_add(size)
            .filter(|end| *end <= bytes.len())
            .ok_or("HWP record exceeds stream")?;
        match tag {
            0x42 => {
                if out.len() >= 1_000_000 {
                    return Err("Too many HWP paragraphs".into());
                }
                out.push(Vec::new());
                has_text = false;
            }
            0x43 => {
                if out.is_empty() || has_text {
                    return Err("Ambiguous HWP paragraph text record".into());
                }
                *out.last_mut().unwrap() = native_text(&bytes[offset..end])?;
                has_text = true;
            }
            0x47 => {
                let b = &bytes[offset..end];
                features.master |= crate::master::declared(b);
                features.fields |=
                    matches!(b.get(..4), Some(b"rsu%" | b"tdd%" | b"etd%" | b"klc%"))
                        || crate::inline_marks::supported(b);
            }
            0x4e => features.lines = true,
            0x4f => features.rectangles = true,
            _ => {}
        }
        offset = end;
    }
    Ok(out)
}

fn xml_paragraphs(bytes: &[u8]) -> Result<Vec<Vec<u16>>, String> {
    let mut reader = Reader::from_reader(bytes);
    reader.config_mut().trim_text(false);
    let mut out: Vec<Vec<u16>> = Vec::new();
    let mut stack: Vec<usize> = Vec::new();
    let mut text_depth = 0usize;
    loop {
        match reader
            .read_event()
            .map_err(|_| "Invalid HWPX section XML")?
        {
            Event::Start(e) if e.local_name().as_ref() == "p" => {
                if out.len() >= 1_000_000 {
                    return Err("Too many HWPX paragraphs".into());
                }
                out.push(Vec::new());
                stack.push(out.len() - 1);
            }
            Event::End(e) if e.local_name().as_ref() == "p" => {
                if stack.pop().is_none() {
                    return Err("Unmatched HWPX paragraph".into());
                }
            }
            Event::Empty(e) if e.local_name().as_ref() == "p" => {
                if out.len() >= 1_000_000 {
                    return Err("Too many HWPX paragraphs".into());
                }
                out.push(Vec::new());
            }
            Event::Start(e) if e.local_name().as_ref() == "t" && !stack.is_empty() => {
                text_depth += 1;
            }
            Event::End(e) if e.local_name().as_ref() == "t" && text_depth > 0 => {
                text_depth -= 1;
            }
            Event::Text(e) if text_depth > 0 && !stack.is_empty() => {
                let text = e.xml_content(XmlVersion::Explicit1_0);
                let decoded =
                    quick_xml::escape::unescape(&text).map_err(|_| "Invalid HWPX text entity")?;
                out[*stack.last().unwrap()].extend(decoded.encode_utf16());
            }
            Event::CData(e) if text_depth > 0 && !stack.is_empty() => {
                let text = e.xml_content(XmlVersion::Explicit1_0);
                out[*stack.last().unwrap()].extend(text.encode_utf16());
            }
            Event::GeneralRef(e) if text_depth > 0 && !stack.is_empty() => {
                let ch = match e
                    .resolve_char_ref()
                    .map_err(|_| "Invalid HWPX character reference")?
                {
                    Some(ch) => ch,
                    None => match e.as_ref() {
                        "amp" => '&',
                        "lt" => '<',
                        "gt" => '>',
                        "quot" => '"',
                        "apos" => '\'',
                        _ => return Err("Unknown HWPX entity".into()),
                    },
                };
                out[*stack.last().unwrap()].extend(ch.encode_utf16(&mut [0; 2]).iter().copied());
            }
            Event::Empty(e)
                if text_depth > 0 && !stack.is_empty() && e.local_name().as_ref() == "tab" =>
            {
                out[*stack.last().unwrap()].push(9)
            }
            Event::Empty(e)
                if text_depth > 0
                    && !stack.is_empty()
                    && e.local_name().as_ref() == "lineBreak" =>
            {
                out[*stack.last().unwrap()].push(10)
            }
            Event::Empty(e)
                if text_depth > 0 && !stack.is_empty() && e.local_name().as_ref() == "nbSpace" =>
            {
                out[*stack.last().unwrap()].push(30)
            }
            Event::Empty(e)
                if text_depth > 0 && !stack.is_empty() && e.local_name().as_ref() == "fwSpace" =>
            {
                out[*stack.last().unwrap()].push(31)
            }
            Event::Empty(e)
                if text_depth > 0 && !stack.is_empty() && e.local_name().as_ref() == "hypen" =>
            {
                out[*stack.last().unwrap()].push(24)
            }
            Event::Start(_) | Event::Empty(_) if text_depth > 0 => {
                return Err("Unverified HWPX inline text element".into())
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if !stack.is_empty() || text_depth != 0 {
        return Err("Incomplete HWPX paragraph XML".into());
    }
    Ok(out)
}

pub(crate) fn compare(
    source: &[u8],
    target: &[u8],
) -> Result<(bool, usize, bool, bool, bool), String> {
    let mut compound =
        cfb::CompoundFile::open(Cursor::new(source)).map_err(|_| "Invalid HWP compound file")?;
    let header = read_bounded(
        compound
            .open_stream("/FileHeader")
            .map_err(|_| "Missing HWP header")?,
        1024 * 1024,
    )?;
    if header.len() < 40 {
        return Err("Truncated HWP header".into());
    }
    let compressed = u32::from_le_bytes(header[36..40].try_into().unwrap()) & 1 != 0;
    let raw_info = read_bounded(
        compound
            .open_stream("/DocInfo")
            .map_err(|_| "Missing HWP DocInfo")?,
        LIMIT,
    )?;
    let docinfo = if compressed {
        read_bounded(DeflateDecoder::new(raw_info.as_slice()), LIMIT)?
    } else {
        raw_info
    };
    let mut sections: Vec<(usize, String)> = Vec::new();
    if crate::paragraph_audit::records(&docinfo)?
        .iter()
        .any(|(tag, _)| matches!(tag, 0x60 | 0x61))
    {
        return Err("Tracked HWP revision records cannot be preserved".into());
    }
    for entry in compound
        .read_storage("/BodyText")
        .map_err(|_| "Missing HWP body")?
    {
        if !entry.is_stream() {
            return Err("Unexpected nested HWP body storage".into());
        }
        let name = entry.name();
        let suffix = name
            .strip_prefix("Section")
            .ok_or("Unexpected HWP body stream")?;
        let n: usize = suffix.parse().map_err(|_| "Invalid HWP section name")?;
        if suffix != n.to_string() {
            return Err("Noncanonical HWP section name".into());
        }
        if sections.len() >= 4096 {
            return Err("Too many HWP sections".into());
        }
        sections.push((n, format!("/BodyText/{name}")));
    }
    sections.sort_by_key(|s| s.0);
    if sections.is_empty() || sections.iter().enumerate().any(|(i, s)| i != s.0) {
        return Err("Ambiguous HWP sections".into());
    }
    let mut zip = zip::ZipArchive::new(Cursor::new(target)).map_err(|_| "Invalid HWPX archive")?;
    if zip.len() > 100_000 {
        return Err("Too many HWPX archive entries".into());
    }
    let assets = crate::image_assets::compare(&mut compound, &docinfo, compressed, &mut zip)?;
    let mut field_ids = std::collections::HashSet::new();
    let mut marks = 0usize;
    let mut pictures = crate::image_refs::Seen::default();
    let mut names = std::collections::HashMap::<String, usize>::new();
    let mut header_count = 0usize;
    for i in 0..zip.len() {
        let entry = zip.by_index_raw(i).map_err(|_| "Invalid HWPX entry")?;
        let name = entry.name();
        if name == "Contents/header.xml" {
            header_count += 1;
        }
        if name.starts_with("Contents/section") && name.ends_with(".xml") {
            *names.entry(name.to_owned()).or_default() += 1;
        }
    }
    let target_section_count: usize = names.values().sum();
    if target_section_count != sections.len() {
        return Err("HWPX section count differs".into());
    }
    if header_count != 1 {
        return Err("Missing or duplicate HWPX header".into());
    }
    let target_header = read_bounded(
        zip.by_name("Contents/header.xml")
            .map_err(|_| "Missing HWPX header")?,
        LIMIT,
    )?;
    auto_spacing::verify(&docinfo, &target_header)?;
    crate::char_effects::process(&docinfo, &target_header, false)?;
    let brushes = crate::image_brush::compare(&docinfo, &target_header, &assets)?;
    let image_fills = !brushes.is_empty();
    pictures.include_brushes(brushes);
    let paragraph_styles = crate::paragraph_audit::Styles::parse(&docinfo, &target_header)?;
    let wrap_styles = crate::wrap_audit::Styles::parse(&docinfo, &target_header)?;
    let spacing_styles = crate::spacing_audit::Styles::parse(&docinfo, &target_header)?;
    let font_styles = crate::font_audit::Styles::parse(&docinfo, &target_header)?;
    let mut has_hyphen = false;
    let mut transient_cells = 0usize;
    let mut has_lines = false;
    let mut has_rectangles = false;
    let single = sections.len() == 1;
    for (index, path) in sections {
        let raw = read_bounded(
            compound
                .open_stream(&path)
                .map_err(|_| "Missing HWP section")?,
            LIMIT,
        )?;
        let body = if compressed {
            read_bounded(DeflateDecoder::new(raw.as_slice()), LIMIT)?
        } else {
            raw
        };
        let mut features = SectionFeatures::default();
        let source_paras = native_paragraphs(&body, &mut features)?;
        has_hyphen |= source_paras.iter().any(|p| p.contains(&24));
        let name = format!("Contents/section{index}.xml");
        let matches = names.get(&name).copied().unwrap_or(0);
        if matches != 1 {
            return Err("Missing or duplicate HWPX section".into());
        }
        let xml = read_bounded(
            zip.by_name(&name).map_err(|_| "Missing HWPX section")?,
            LIMIT,
        )?;
        crate::section_presentation::compare_section(&body, &xml)?;
        // Feed both trees to every paragraph, field, table and style check
        // in native record order, after checking the actual ZIP relationship.
        let xml = if features.master {
            if !single {
                return Err("Mixed master sections".into());
            }
            let part = read_bounded(
                zip.by_name(crate::master::PATH)
                    .map_err(|_| "Missing master page")?,
                LIMIT,
            )?;
            let manifest = read_bounded(
                zip.by_name("Contents/content.hpf")
                    .map_err(|_| "Missing master manifest")?,
                LIMIT,
            )?;
            crate::master::source(&body)?.join(&xml, &part, &manifest)?
        } else {
            xml
        };
        if features.fields {
            let fields = crate::dynamic_fields::source(&body, &mut field_ids, &mut marks)?;
            if !fields.is_empty() {
                crate::dynamic_fields::process(&xml, &fields, false)?;
            }
        }
        let target_paras = xml_paragraphs(&xml)?;
        if source_paras != target_paras {
            return Err("HWP and HWPX paragraph text differs".into());
        }
        crate::page_audit::compare_section(&body, &xml)?;
        crate::column_audit::compare_section(&body, &xml)?;
        crate::page_number_audit::compare_section(&body, &xml)?;
        crate::break_audit::compare_section(&body, &xml)?;
        paragraph_styles.compare_section(&body, &xml)?;
        wrap_styles.compare_section(&body, &xml)?;
        spacing_styles.compare_section(&body, &xml)?;
        font_styles.compare_section(&body, &xml)?;
        if features.rectangles {
            if !features.master {
                let rect = crate::rectangle::source(&body)?.ok_or("Missing HWP rectangle")?;
                crate::rectangle::process(&xml, &rect, false)?;
            }
            has_rectangles = true;
        } else if !features.lines {
            pictures.compare_section(&body, &xml, &assets)?;
            crate::image_geometry::compare_section(&body, &xml)?;
            crate::image_transform::compare_section(&body, &xml)?;
            crate::image_placement::compare_section(&body, &xml)?;
        } else {
            let lines = crate::horizontal_line::source(&body)?;
            crate::horizontal_line::process(&xml, &lines, false)?;
            has_lines = true;
        }
        crate::table_margin_audit::compare_section(&body, &xml)?;
        crate::table_placement_audit::compare_section(&body, &xml)?;
        crate::table_zones::verify(&body, &xml)?;
        transient_cells = transient_cells
            .checked_add(crate::table_audit::compare_section(&body, &xml)?)
            .ok_or("Too many transient table cells")?;
    }
    pictures.finish(&assets)?;
    Ok((
        has_hyphen,
        transient_cells,
        image_fills,
        has_lines,
        has_rectangles,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn rewrite_section(bytes: &[u8], change: impl FnOnce(&str) -> String) -> Vec<u8> {
        rewrite_entry(bytes, "Contents/section0.xml", change)
    }
    fn rewrite_entry(
        bytes: &[u8],
        entry_name: &str,
        change: impl FnOnce(&str) -> String,
    ) -> Vec<u8> {
        use std::io::Write;
        let mut input = zip::ZipArchive::new(Cursor::new(bytes)).unwrap();
        let mut output = zip::ZipWriter::new(Cursor::new(Vec::new()));
        let mut change = Some(change);
        for i in 0..input.len() {
            let mut entry = input.by_index(i).unwrap();
            let name = entry.name().to_string();
            let mut data = Vec::new();
            entry.read_to_end(&mut data).unwrap();
            if name == entry_name {
                let text = String::from_utf8(data).unwrap();
                data = change.take().unwrap()(&text).into_bytes();
            }
            output
                .start_file(name, zip::write::SimpleFileOptions::default())
                .unwrap();
            output.write_all(&data).unwrap();
        }
        assert!(change.is_none());
        output.finish().unwrap().into_inner()
    }
    #[test]
    fn native_text_decodes_inline_controls_and_rejects_truncation() {
        let mut input = vec![b'A', 0, 3, 0];
        input.extend_from_slice(&[0; 14]);
        input.extend_from_slice(&[b'B', 0, 13, 0]);
        assert_eq!(
            native_text(&input).unwrap(),
            "AB".encode_utf16().collect::<Vec<_>>()
        );
        assert!(native_text(&[3, 0]).is_err());
        assert!(native_text(&[0x00, 0xd8]).is_err());
    }
    #[test]
    fn xml_text_keeps_nested_paragraphs_and_entities_separate() {
        let xml = br#"<s><p><run><t>A&amp;B</t><tbl><p><run><t>C</t></run></p></tbl><t>D</t></run></p></s>"#;
        assert_eq!(
            xml_paragraphs(xml).unwrap(),
            vec!["A&BD".encode_utf16().collect::<Vec<_>>(), vec![67]]
        );
        assert_eq!(
            xml_paragraphs(br#"<s><p><t>&#x1F680;<tab/>&lt;</t></p></s>"#).unwrap(),
            vec!["🚀\t<".encode_utf16().collect::<Vec<_>>()]
        );
        assert!(xml_paragraphs(br#"<s><p><t><unknown/></t></p></s>"#).is_err());
        assert!(
            xml_paragraphs(br#"<!DOCTYPE s [<!ENTITY x 'z'>]><s><p><t>&x;</t></p></s>"#).is_err()
        );
    }
    #[test]
    fn checks_special_spaces_by_kind_and_position() {
        let source = native_text(&[b'A', 0, 30, 0, b'B', 0, 31, 0, b'C', 0]).unwrap();
        let same = xml_paragraphs(br#"<s><p><t>A<nbSpace/>B<fwSpace/>C</t></p></s>"#).unwrap();
        assert_eq!(source, same[0]);
        let exchanged = xml_paragraphs(br#"<s><p><t>A<fwSpace/>B<nbSpace/>C</t></p></s>"#).unwrap();
        assert_ne!(source, exchanged[0]);
        let plain = xml_paragraphs(br#"<s><p><t>A B C</t></p></s>"#).unwrap();
        assert_ne!(source, plain[0]);
        assert_ne!(
            native_text(&[24, 0]).unwrap(),
            xml_paragraphs(br#"<s><p><t><nbSpace/></t></p></s>"#).unwrap()[0]
        );
        assert_eq!(
            native_text(&[24, 0]).unwrap(),
            xml_paragraphs(br#"<s><p><t><hypen/></t></p></s>"#).unwrap()[0]
        );
        assert_ne!(
            native_text(&[24, 0]).unwrap(),
            xml_paragraphs(br#"<s><p><t>-</t></p></s>"#).unwrap()[0]
        );
    }
    #[test]
    fn native_to_hwpx_comparison_rejects_modified_field_value() {
        let source = include_bytes!("../../../tests/fixtures/source/native-fixture.hwp");
        let mut converted =
            hwpforge_convert::ops::convert_hwp5(source, &Default::default()).unwrap();
        converted.bytes =
            crate::table_placement_patch::patch_archive(source, &converted.bytes).unwrap();
        compare(source, &converted.bytes).unwrap();
        let changed = rewrite_section(&converted.bytes, |text| {
            assert!(text.contains("시험 담당자"));
            text.replacen("시험 담당자", "변경", 1)
        });
        assert!(compare(source, &changed).is_err());
    }
    #[test]
    fn native_to_hwpx_comparison_rejects_table_geometry_change() {
        let source = include_bytes!("../../../tests/fixtures/source/native-fixture.hwp");
        let mut converted =
            hwpforge_convert::ops::convert_hwp5(source, &Default::default()).unwrap();
        converted.bytes =
            crate::table_placement_patch::patch_archive(source, &converted.bytes).unwrap();
        compare(source, &converted.bytes).unwrap();
        let changed = rewrite_section(&converted.bytes, |text| {
            let needle = "<hp:cellSz width=\"25230\"";
            assert!(text.contains(needle));
            text.replacen(needle, "<hp:cellSz width=\"25231\"", 1)
        });
        assert_eq!(
            compare(source, &changed).unwrap_err(),
            "HWP and HWPX table structure differs"
        );
        let changed = rewrite_section(&converted.bytes, |text| {
            let needle = "lineWrap=\"BREAK\" vertAlign=\"CENTER\"";
            assert!(text.contains(needle));
            text.replacen(needle, "lineWrap=\"BREAK\" vertAlign=\"TOP\"", 1)
        });
        assert_eq!(
            compare(source, &changed).unwrap_err(),
            "HWP and HWPX table structure differs"
        );
    }
    #[test]
    fn native_to_hwpx_comparison_rejects_page_changes() {
        let source = include_bytes!("../../../tests/fixtures/source/native-fixture.hwp");
        let mut converted =
            hwpforge_convert::ops::convert_hwp5(source, &Default::default()).unwrap();
        converted.bytes =
            crate::table_placement_patch::patch_archive(source, &converted.bytes).unwrap();
        compare(source, &converted.bytes).unwrap();
        for (old, new) in [
            ("landscape=\"WIDELY\"", "landscape=\"NARROWLY\""),
            ("gutterType=\"LEFT_ONLY\"", "gutterType=\"LEFT_RIGHT\""),
        ] {
            let changed = rewrite_section(&converted.bytes, |text| {
                assert!(text.contains(old));
                text.replacen(old, new, 1)
            });
            assert!(compare(source, &changed).is_err());
        }
        let changed = rewrite_section(&converted.bytes, |text| {
            let start = text.find("<hp:pagePr ").unwrap();
            let width = text[start..].find("width=\"").unwrap() + start + 7;
            let end = text[width..].find('"').unwrap() + width;
            let altered = text[width..end].parse::<u32>().unwrap() + 1;
            format!("{}{altered}{}", &text[..width], &text[end..])
        });
        assert_eq!(
            compare(source, &changed).unwrap_err(),
            "HWP and HWPX page settings differ"
        );
    }
    #[test]
    fn native_to_hwpx_comparison_rejects_changed_paragraph_break() {
        let source = include_bytes!("../../../tests/fixtures/source/native-fixture.hwp");
        let mut converted =
            hwpforge_convert::ops::convert_hwp5(source, &Default::default()).unwrap();
        converted.bytes =
            crate::table_placement_patch::patch_archive(source, &converted.bytes).unwrap();
        compare(source, &converted.bytes).unwrap();
        let changed = rewrite_section(&converted.bytes, |text| {
            assert!(text.contains("pageBreak=\"0\""));
            text.replacen("pageBreak=\"0\"", "pageBreak=\"1\"", 1)
        });
        assert_eq!(
            compare(source, &changed).unwrap_err(),
            "HWP and HWPX paragraph breaks differ"
        );
    }
    #[test]
    fn native_to_hwpx_comparison_rejects_changed_table_outer_margin() {
        let source = include_bytes!("../../../tests/fixtures/source/native-fixture.hwp");
        let mut converted =
            hwpforge_convert::ops::convert_hwp5(source, &Default::default()).unwrap();
        converted.bytes =
            crate::table_placement_patch::patch_archive(source, &converted.bytes).unwrap();
        compare(source, &converted.bytes).unwrap();
        let changed = rewrite_section(&converted.bytes, |text| {
            let start = text.find("<hp:outMargin left=\"").unwrap() + "<hp:outMargin left=\"".len();
            let end = text[start..].find('"').unwrap() + start;
            let replacement = text[start..end].parse::<u32>().unwrap() + 1;
            format!("{}{replacement}{}", &text[..start], &text[end..])
        });
        assert_eq!(
            compare(source, &changed).unwrap_err(),
            "HWP and HWPX table outer margins differ"
        );
    }
    #[test]
    fn native_to_hwpx_comparison_rejects_changed_paragraph_alignment() {
        let source = include_bytes!("../../../tests/fixtures/source/native-fixture.hwp");
        let mut converted =
            hwpforge_convert::ops::convert_hwp5(source, &Default::default()).unwrap();
        converted.bytes =
            crate::table_placement_patch::patch_archive(source, &converted.bytes).unwrap();
        compare(source, &converted.bytes).unwrap();
        let mut zip = zip::ZipArchive::new(Cursor::new(&converted.bytes)).unwrap();
        let mut section = String::new();
        zip.by_name("Contents/section0.xml")
            .unwrap()
            .read_to_string(&mut section)
            .unwrap();
        let start = section.find("paraPrIDRef=\"").unwrap() + "paraPrIDRef=\"".len();
        let end = section[start..].find('"').unwrap() + start;
        let style_id = &section[start..end];
        let changed = rewrite_entry(&converted.bytes, "Contents/header.xml", |text| {
            let marker = format!("<hh:paraPr id=\"{style_id}\"");
            let style = text.find(&marker).unwrap();
            let start =
                text[style..].find("horizontal=\"").unwrap() + style + "horizontal=\"".len();
            let end = text[start..].find('"').unwrap() + start;
            let new = if &text[start..end] == "LEFT" {
                "RIGHT"
            } else {
                "LEFT"
            };
            format!("{}{new}{}", &text[..start], &text[end..])
        });
        assert_eq!(
            compare(source, &changed).unwrap_err(),
            "HWP and HWPX paragraph alignment differs"
        );
    }
    #[test]
    fn native_to_hwpx_comparison_rejects_changed_line_spacing() {
        let source = include_bytes!("../../../tests/fixtures/source/native-fixture.hwp");
        let mut converted =
            hwpforge_convert::ops::convert_hwp5(source, &Default::default()).unwrap();
        converted.bytes =
            crate::table_placement_patch::patch_archive(source, &converted.bytes).unwrap();
        compare(source, &converted.bytes).unwrap();
        let mut zip = zip::ZipArchive::new(Cursor::new(&converted.bytes)).unwrap();
        let mut section = String::new();
        zip.by_name("Contents/section0.xml")
            .unwrap()
            .read_to_string(&mut section)
            .unwrap();
        let start = section.find("paraPrIDRef=\"").unwrap() + "paraPrIDRef=\"".len();
        let end = section[start..].find('"').unwrap() + start;
        let style_id = &section[start..end];
        let changed = rewrite_entry(&converted.bytes, "Contents/header.xml", |text| {
            let marker = format!("<hh:paraPr id=\"{style_id}\"");
            let style = text.find(&marker).unwrap();
            let spacing = text[style..].find("<hh:lineSpacing ").unwrap() + style;
            let value = text[spacing..].find("value=\"").unwrap() + spacing + "value=\"".len();
            let end = text[value..].find('"').unwrap() + value;
            let new = text[value..end].parse::<u32>().unwrap() + 1;
            format!("{}{new}{}", &text[..value], &text[end..])
        });
        assert_eq!(
            compare(source, &changed).unwrap_err(),
            "HWP and HWPX paragraph spacing differs"
        );
    }
    #[test]
    fn native_to_hwpx_comparison_rejects_changed_word_wrap() {
        let source = include_bytes!("../../../tests/fixtures/source/native-fixture.hwp");
        let mut converted =
            hwpforge_convert::ops::convert_hwp5(source, &Default::default()).unwrap();
        converted.bytes =
            crate::table_placement_patch::patch_archive(source, &converted.bytes).unwrap();
        compare(source, &converted.bytes).unwrap();
        let mut zip = zip::ZipArchive::new(Cursor::new(&converted.bytes)).unwrap();
        let mut section = String::new();
        zip.by_name("Contents/section0.xml")
            .unwrap()
            .read_to_string(&mut section)
            .unwrap();
        let start = section.find("paraPrIDRef=\"").unwrap() + "paraPrIDRef=\"".len();
        let end = section[start..].find('"').unwrap() + start;
        let style_id = &section[start..end];
        for attr in ["breakLatinWord", "breakNonLatinWord"] {
            let changed = rewrite_entry(&converted.bytes, "Contents/header.xml", |text| {
                let marker = format!("<hh:paraPr id=\"{style_id}\"");
                let style = text.find(&marker).unwrap();
                let setting = text[style..].find("<hh:breakSetting ").unwrap() + style;
                let name = format!("{attr}=\"");
                let start = text[setting..].find(&name).unwrap() + setting + name.len();
                let end = text[start..].find('"').unwrap() + start;
                let new = if &text[start..end] == "KEEP_WORD" {
                    "BREAK_WORD"
                } else {
                    "KEEP_WORD"
                };
                format!("{}{new}{}", &text[..start], &text[end..])
            });
            assert_eq!(
                compare(source, &changed).unwrap_err(),
                "HWP and HWPX paragraph wrap differs"
            );
        }
    }
    #[test]
    fn native_to_hwpx_comparison_rejects_changed_font_height_and_name() {
        let source = include_bytes!("../../../tests/fixtures/source/native-fixture.hwp");
        let mut converted =
            hwpforge_convert::ops::convert_hwp5(source, &Default::default()).unwrap();
        converted.bytes =
            crate::table_placement_patch::patch_archive(source, &converted.bytes).unwrap();
        compare(source, &converted.bytes).unwrap();
        let mut zip = zip::ZipArchive::new(Cursor::new(&converted.bytes)).unwrap();
        let mut section = String::new();
        zip.by_name("Contents/section0.xml")
            .unwrap()
            .read_to_string(&mut section)
            .unwrap();
        let start = section.find("charPrIDRef=\"").unwrap() + "charPrIDRef=\"".len();
        let end = section[start..].find('"').unwrap() + start;
        let style_id = &section[start..end];
        let height_change = rewrite_entry(&converted.bytes, "Contents/header.xml", |text| {
            let marker = format!("<hh:charPr id=\"{style_id}\"");
            let style = text.find(&marker).unwrap();
            let start = text[style..].find("height=\"").unwrap() + style + "height=\"".len();
            let end = text[start..].find('"').unwrap() + start;
            let new = text[start..end].parse::<u32>().unwrap() + 1;
            format!("{}{new}{}", &text[..start], &text[end..])
        });
        assert!(compare(source, &height_change)
            .unwrap_err()
            .starts_with("HWP and HWPX font properties differ: height;"));
        let name_change = rewrite_entry(&converted.bytes, "Contents/header.xml", |text| {
            let marker = format!("<hh:charPr id=\"{style_id}\"");
            let style = text.find(&marker).unwrap();
            let font_ref = text[style..].find("<hh:fontRef hangul=\"").unwrap()
                + style
                + "<hh:fontRef hangul=\"".len();
            let ref_end = text[font_ref..].find('"').unwrap() + font_ref;
            let font_id = &text[font_ref..ref_end];
            let face_group = text.find("<hh:fontface lang=\"HANGUL\"").unwrap();
            let font_marker = format!("<hh:font id=\"{font_id}\"");
            let font = text[face_group..].find(&font_marker).unwrap() + face_group;
            let start = text[font..].find("face=\"").unwrap() + font + "face=\"".len();
            let end = text[start..].find('"').unwrap() + start;
            format!("{}ChangedFont{}", &text[..start], &text[end..])
        });
        assert!(compare(source, &name_change)
            .unwrap_err()
            .starts_with("HWP and HWPX font properties differ: names;"));
        let color_change = rewrite_entry(&converted.bytes, "Contents/header.xml", |text| {
            let marker = format!("<hh:charPr id=\"{style_id}\"");
            let style = text.find(&marker).unwrap();
            let start = text[style..].find("textColor=\"").unwrap() + style + "textColor=\"".len();
            let end = text[start..].find('"').unwrap() + start;
            let color = if &text[start..end] == "#123456" {
                "#654321"
            } else {
                "#123456"
            };
            format!("{}{color}{}", &text[..start], &text[end..])
        });
        assert!(compare(source, &color_change)
            .unwrap_err()
            .starts_with("HWP and HWPX font properties differ: text_color;"));
        let underline_change = rewrite_entry(&converted.bytes, "Contents/header.xml", |text| {
            let marker = format!("<hh:charPr id=\"{style_id}\"");
            let style = text.find(&marker).unwrap();
            let start = text[style..].find("<hh:underline type=\"").unwrap()
                + style
                + "<hh:underline type=\"".len();
            let end = text[start..].find('"').unwrap() + start;
            let kind = if &text[start..end] == "NONE" {
                "BOTTOM"
            } else {
                "NONE"
            };
            format!("{}{kind}{}", &text[..start], &text[end..])
        });
        assert!(compare(source, &underline_change)
            .unwrap_err()
            .starts_with("HWP and HWPX font properties differ: underline;"));
    }
}
