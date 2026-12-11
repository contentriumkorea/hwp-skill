//! Compare narrowly verified section page-number controls without using layout caches.
use quick_xml::{events::Event, Reader};

#[derive(Debug, PartialEq, Eq)]
struct PageNumber {
    position: &'static str,
    format: &'static str,
    decoration: &'static str,
}

fn native(bytes: &[u8]) -> Result<Option<PageNumber>, String> {
    let mut found = None;
    let mut at = 0usize;
    while at < bytes.len() {
        let read = |pos: usize| -> Result<u32, String> {
            let value = bytes.get(pos..pos + 4).ok_or("Truncated HWP page-number record")?;
            Ok(u32::from_le_bytes(value.try_into().unwrap()))
        };
        let word = read(at)?;
        at += 4;
        let mut size = (word >> 20) as usize;
        if size == 0xfff { size = read(at)? as usize; at += 4; }
        let end = at.checked_add(size).filter(|v| *v <= bytes.len()).ok_or("Invalid HWP page-number record size")?;
        let data = &bytes[at..end];
        if word & 0x3ff == 0x47 && data.starts_with(b"pngp") {
            if found.is_some() || (word >> 10) & 0x3ff != 1 || data.len() != 16 || data[6..14] != [0; 8] || data[14..16] != [45, 0] {
                return Err("Unsupported HWP page-number control".into());
            }
            let (format, position) = match (data[4], data[5]) {
                (0, 5) => ("DIGIT", "BOTTOM_CENTER"),
                (2, 9) => ("ROMAN_CAPITAL", "INSIDE_TOP"),
                _ => return Err("Unverified HWP page-number format or position".into()),
            };
            found = Some(PageNumber { position, format, decoration: "-" });
        }
        at = end;
    }
    Ok(found)
}

fn xml(bytes: &[u8]) -> Result<Option<PageNumber>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut stack: Vec<String> = Vec::new();
    let mut found = None;
    loop {
        match reader.read_event().map_err(|_| "Invalid HWPX page-number XML")? {
            Event::Start(e) => {
                if e.local_name().as_ref() == "pageNum" { return Err("Nonempty HWPX page number is unverified".into()); }
                stack.push(e.local_name().as_ref().to_owned());
            }
            Event::Empty(e) if e.local_name().as_ref() == "pageNum" => {
                if found.is_some() || stack.len() != 4 || stack[0] != "sec" || stack[1] != "p" || stack[2] != "run" || stack[3] != "ctrl" {
                    return Err("Ambiguous HWPX page number".into());
                }
                let mut attrs = std::collections::HashMap::new();
                for attr in e.attributes() {
                    let attr = attr.map_err(|_| "Invalid HWPX page-number attribute")?;
                    let name = attr.key.as_ref().to_owned();
                    let value = attr.value.to_string();
                    if attrs.insert(name, value).is_some() { return Err("Duplicate HWPX page-number attribute".into()); }
                }
                if attrs.len() != 3 || attrs.get("sideChar").map(String::as_str) != Some("-") {
                    return Err("Unsupported HWPX page-number attributes".into());
                }
                let (format, position) = match (attrs.get("formatType").map(String::as_str), attrs.get("pos").map(String::as_str)) {
                    (Some("DIGIT"), Some("BOTTOM_CENTER")) => ("DIGIT", "BOTTOM_CENTER"),
                    (Some("ROMAN_CAPITAL"), Some("INSIDE_TOP")) => ("ROMAN_CAPITAL", "INSIDE_TOP"),
                    _ => return Err("Unverified HWPX page-number format or position".into()),
                };
                found = Some(PageNumber { position, format, decoration: "-" });
            }
            Event::End(e) => {
                if stack.pop().as_deref() != Some(e.local_name().as_ref()) { return Err("Invalid HWPX page-number nesting".into()); }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if !stack.is_empty() { return Err("Incomplete HWPX page-number XML".into()); }
    Ok(found)
}

pub(crate) fn compare_section(source: &[u8], target: &[u8]) -> Result<(), String> {
    if native(source)? != xml(target)? { return Err("HWP and HWPX page numbers differ".into()); }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn source(format: u8, position: u8) -> Vec<u8> {
        let mut result = (0x47u32 | (1 << 10) | (16 << 20)).to_le_bytes().to_vec();
        result.extend_from_slice(&[b'p', b'n', b'g', b'p', format, position, 0, 0, 0, 0, 0, 0, 0, 0, b'-', 0]);
        result
    }
    fn target(format: &str, position: &str) -> String {
        format!("<sec><p><run><ctrl><pageNum pos=\"{position}\" formatType=\"{format}\" sideChar=\"-\"/></ctrl></run></p></sec>")
    }
    #[test]
    fn compares_verified_page_numbers_and_rejects_changes() {
        let a = source(0, 5);
        let x = target("DIGIT", "BOTTOM_CENTER");
        compare_section(&a, x.as_bytes()).unwrap();
        assert!(compare_section(&a, target("ROMAN_CAPITAL", "INSIDE_TOP").as_bytes()).is_err());
        assert!(compare_section(&a, x.replace("sideChar=\"-\"", "sideChar=\"+\"").as_bytes()).is_err());
        assert!(compare_section(&a, b"<sec/>").is_err());
        assert!(compare_section(&[], x.as_bytes()).is_err());
        let mut changed = a.clone(); changed[10] = 1;
        assert!(compare_section(&changed, x.as_bytes()).is_err());
        let mut duplicate = a.clone(); duplicate.extend_from_slice(&a);
        assert!(compare_section(&duplicate, x.as_bytes()).is_err());
        compare_section(&source(2, 9), target("ROMAN_CAPITAL", "INSIDE_TOP").as_bytes()).unwrap();
        assert!(compare_section(&source(3, 5), x.as_bytes()).is_err());
    }

    #[test]
    fn compares_available_hancom_page_number_examples() {
        use std::io::{Cursor, Read};
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../tmp/hwpforge-rust-engine-0.16.11/tests/fixtures");
        for file in ["user_samples/sample-field-page-number-basic.hwp", "user_samples/pages/sample-pagenu-roman.hwp"] {
            let path = root.join(file);
            if !path.is_file() { continue; }
            let input = std::fs::read(path).unwrap();
            let mut cfb = cfb::CompoundFile::open(Cursor::new(&input)).unwrap();
            let mut header = Vec::new(); cfb.open_stream("/FileHeader").unwrap().read_to_end(&mut header).unwrap();
            let mut raw = Vec::new(); cfb.open_stream("/BodyText/Section0").unwrap().read_to_end(&mut raw).unwrap();
            let mut body = Vec::new();
            if u32::from_le_bytes(header[36..40].try_into().unwrap()) & 1 != 0 {
                flate2::read::DeflateDecoder::new(raw.as_slice()).read_to_end(&mut body).unwrap();
            } else { body = raw; }
            let converted = hwpforge_convert::ops::convert_hwp5(&input, &Default::default()).unwrap();
            assert!(converted.warnings.is_empty());
            let mut zip = zip::ZipArchive::new(Cursor::new(&converted.bytes)).unwrap();
            let mut section = String::new(); zip.by_name("Contents/section0.xml").unwrap().read_to_string(&mut section).unwrap();
            compare_section(&body, section.as_bytes()).unwrap();
            assert!(compare_section(&body, section.replace("sideChar=\"-\"", "sideChar=\"+\"").as_bytes()).is_err());
        }
    }
}
