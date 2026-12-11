//! Bounded recognition of HWP hyperlink commands; this does not certify conversion.
use flate2::read::DeflateDecoder;
use std::{collections::HashSet, io::{Cursor, Read}};

const LIMIT: usize = 128 * 1024 * 1024;

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Hyperlink {
    pub(crate) id: u32,
    pub(crate) command: String,
    pub(crate) url: String,
    pub(crate) char_shape: Option<u32>,
}

fn read_bounded(mut reader: impl Read) -> Result<Vec<u8>, String> {
    let mut result = Vec::new();
    reader.by_ref().take(LIMIT as u64 + 1).read_to_end(&mut result).map_err(|_| "Cannot read HWP hyperlink stream")?;
    if result.len() > LIMIT { return Err("HWP hyperlink stream exceeds limit".into()); }
    Ok(result)
}

fn parse_header(bytes: &[u8]) -> Result<Hyperlink, String> {
    if bytes.len() < 19 || !bytes.starts_with(b"klh%") { return Err("Invalid HWP hyperlink header".into()); }
    if u32::from_le_bytes(bytes[4..8].try_into().unwrap()) != 0x8000 || bytes[8] != 0 {
        return Err("Unverified HWP hyperlink attributes".into());
    }
    let units = u16::from_le_bytes([bytes[9], bytes[10]]) as usize;
    let tail = 11usize.checked_add(units.checked_mul(2).ok_or("Invalid HWP hyperlink length")?).ok_or("Invalid HWP hyperlink length")?;
    if units == 0 || units > 4096 || tail.checked_add(8) != Some(bytes.len()) { return Err("Invalid HWP hyperlink length".into()); }
    let id = u32::from_le_bytes(bytes[tail..tail + 4].try_into().unwrap());
    if id == 0 || id > i32::MAX as u32 || bytes[tail + 4..tail + 8] != [0; 4] { return Err("Unverified HWP hyperlink identifier".into()); }
    let text: Vec<u16> = bytes[11..tail].chunks_exact(2).map(|x| u16::from_le_bytes([x[0], x[1]])).collect();
    let command = String::from_utf16(&text).map_err(|_| "Invalid HWP hyperlink UTF-16")?;
    let path = command.strip_suffix(";1;0;0;").ok_or("Unverified HWP hyperlink command options")?;
    let (scheme, rest) = if let Some(rest) = path.strip_prefix("https\\://") { ("https://", rest) }
        else if let Some(rest) = path.strip_prefix("http\\://") { ("http://", rest) }
        else { return Err("Unverified HWP hyperlink scheme".into()); };
    let (host, path) = rest.split_once('/').map_or((rest, ""), |(host, path)| (host, path));
    if host.is_empty() || !host.split('.').all(|part| !part.is_empty() && !part.starts_with('-') && !part.ends_with('-') && part.bytes().all(|x| x.is_ascii_alphanumeric() || x == b'-')) {
        return Err("Unverified HWP hyperlink host".into());
    }
    let p = path.as_bytes();
    let mut i = 0;
    while i < p.len() {
        let ch = p[i];
        if ch == b'%' {
            if i + 2 >= p.len() || !p[i + 1].is_ascii_hexdigit() || !p[i + 2].is_ascii_hexdigit() { return Err("Invalid HWP hyperlink escape".into()); }
            i += 3;
        } else if ch.is_ascii_alphanumeric() || b"-._~/".contains(&ch) {
            i += 1;
        } else { return Err("Unverified HWP hyperlink path".into()); }
    }
    Ok(Hyperlink { id, url: format!("{scheme}{rest}"), command, char_shape: None })
}

fn link_text_shapes(text: &[u8], runs: &[u8]) -> Result<Vec<u32>, String> {
    if text.len() % 2 != 0 { return Err("Invalid hyperlink text".into()); }
    let count = text.len() / 2;
    let mut pos = 0usize; let mut start = None; let mut ranges = Vec::new();
    while pos < count {
        let code = u16::from_le_bytes([text[pos * 2], text[pos * 2 + 1]]);
        let width = if matches!(code, 1..=9 | 11 | 12 | 14..=23) { 8 } else { 1 };
        if pos + width > count { return Err("Truncated hyperlink text control".into()); }
        if start.is_some() {
            if code == 4 {
                let begin = start.take().unwrap();
                if begin >= pos { return Err("Empty hyperlink text".into()); }
                ranges.push((begin, pos));
                if ranges.len() > 1024 { return Err("Too many hyperlinks in one paragraph".into()); }
            }
            else if code < 32 { return Err("Unsupported control inside hyperlink text".into()); }
        } else if code == 3 && &text[pos * 2 + 2..pos * 2 + 6] == b"klh%" {
            start = Some(pos + width);
        } else if code == 4 {
            return Err("Unmatched field end in hyperlink document".into());
        }
        pos += width;
    }
    if start.is_some() { return Err("Incomplete hyperlink text".into()); }
    if ranges.is_empty() { return Ok(Vec::new()); }
    if runs.is_empty() || runs.len() % 8 != 0 { return Err("Invalid hyperlink character runs".into()); }
    let mut styles = Vec::new();
    for chunk in runs.chunks_exact(8) {
        let at = u32::from_le_bytes(chunk[..4].try_into().unwrap()) as usize;
        let shape = u32::from_le_bytes(chunk[4..].try_into().unwrap());
        if at > count || styles.last().is_some_and(|(previous, _)| *previous > at) { return Err("Invalid hyperlink character run position".into()); }
        styles.push((at, shape));
    }
    if styles.first().map(|v| v.0) != Some(0) { return Err("Missing initial character run".into()); }
    let mut result = Vec::with_capacity(ranges.len());
    for (start, end) in ranges {
        let shape = styles.iter().rev().find(|(at, _)| *at <= start).ok_or("Missing hyperlink character style")?.1;
        if styles.iter().any(|(at, value)| *at > start && *at < end && *value != shape) { return Err("Mixed hyperlink character styles are unverified".into()); }
        result.push(shape);
    }
    Ok(result)
}

fn finish_paragraph(text: Option<&[u8]>, runs: Option<&[u8]>, headers: &mut Vec<Hyperlink>, links: &mut Vec<Hyperlink>) -> Result<(), String> {
    let shapes = link_text_shapes(text.unwrap_or(&[]), runs.unwrap_or(&[]))?;
    if shapes.len() != headers.len() { return Err("Hyperlink markers and headers differ".into()); }
    for (mut link, shape) in headers.drain(..).zip(shapes) {
        link.char_shape = Some(shape);
        links.push(link);
    }
    Ok(())
}

pub(crate) fn collect(source: &[u8]) -> Result<Vec<Hyperlink>, String> {
    let mut compound = cfb::CompoundFile::open(Cursor::new(source)).map_err(|_| "Invalid HWP compound file")?;
    let header = read_bounded(compound.open_stream("/FileHeader").map_err(|_| "Missing HWP header")?)?;
    if header.len() < 40 { return Err("Truncated HWP header".into()); }
    let compressed = u32::from_le_bytes(header[36..40].try_into().unwrap()) & 1 != 0;
    let mut sections = Vec::new();
    for entry in compound.read_storage("/BodyText").map_err(|_| "Missing HWP body")? {
        if !entry.is_stream() || sections.len() >= 4096 { return Err("Unsupported HWP body storage".into()); }
        let name = entry.name();
        let suffix = name.strip_prefix("Section").ok_or("Unsupported HWP section name")?;
        let index: usize = suffix.parse().map_err(|_| "Invalid HWP section name")?;
        if suffix != index.to_string() { return Err("Invalid HWP section name".into()); }
        sections.push((index, format!("/BodyText/{name}")));
    }
    sections.sort_by_key(|v| v.0);
    if sections.is_empty() || sections.iter().enumerate().any(|(i, v)| i != v.0) { return Err("Ambiguous HWP sections".into()); }
    let mut ids = HashSet::new();
    let mut links = Vec::new();
    for (_, path) in sections {
        let raw = read_bounded(compound.open_stream(&path).map_err(|_| "Missing HWP section")?)?;
        let body = if compressed { read_bounded(DeflateDecoder::new(raw.as_slice()))? } else { raw };
        let mut text = None; let mut runs = None; let mut headers = Vec::new();
        for (tag, payload) in crate::paragraph_audit::records(&body)? {
            if tag == 0x42 { finish_paragraph(text.take(), runs.take(), &mut headers, &mut links)?; }
            if tag == 0x43 && text.replace(payload).is_some() { return Err("Duplicate hyperlink paragraph text".into()); }
            if tag == 0x44 && runs.replace(payload).is_some() { return Err("Duplicate hyperlink character runs".into()); }
            if tag == 0x47 && payload.starts_with(b"klh%") {
                let link = parse_header(payload)?;
                if !ids.insert(link.id) { return Err("Duplicate HWP hyperlink identifier".into()); }
                if ids.len() > 1024 { return Err("Too many HWP hyperlinks".into()); }
                headers.push(link);
            }
        }
        finish_paragraph(text, runs, &mut headers, &mut links)?;
    }
    if ids.is_empty() { return Err("Missing HWP hyperlink header".into()); }
    Ok(links)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn header(command: &str) -> Vec<u8> {
        let units: Vec<_> = command.encode_utf16().collect();
        let mut b = b"klh%".to_vec(); b.extend_from_slice(&0x8000u32.to_le_bytes()); b.push(0);
        b.extend_from_slice(&(units.len() as u16).to_le_bytes());
        for u in units { b.extend_from_slice(&u.to_le_bytes()); }
        b.extend_from_slice(&123u32.to_le_bytes()); b.extend_from_slice(&0u32.to_le_bytes()); b
    }
    #[test]
    fn recognizes_a_bounded_web_link_without_losing_command() {
        let link = parse_header(&header("https\\://example.com/path;1;0;0;")).unwrap();
        assert_eq!(link.url, "https://example.com/path");
        assert_eq!(link.command, "https\\://example.com/path;1;0;0;");
        assert_eq!(link.id, 123);
        for value in ["https\\://example.com;1;1;0;", "file\\://example.com;1;0;0;", "https\\://example.com/a%XZ;1;0;0;", "https\\://example.com/a\\;b;1;0;0;", "https\\://;1;0;0;"] {
            assert!(parse_header(&header(value)).is_err(), "{value}");
        }
        let mut changed = header("https\\://example.com;1;0;0;"); changed[5] = 0;
        assert!(parse_header(&changed).is_err());
        let mut truncated = header("https\\://example.com;1;0;0;"); truncated.pop();
        assert!(parse_header(&truncated).is_err());
    }
    #[test]
    fn resolves_uniform_style_after_wire_control_and_rejects_mixed_styles() {
        let mut text = vec![3, 0, b'k', b'l', b'h', b'%', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        text.extend_from_slice(&[b'A', 0, b'B', 0]);
        text.extend_from_slice(&[4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        text.extend_from_slice(&[13, 0]);
        let mut runs = Vec::new();
        for (pos, shape) in [(0u32, 0u32), (8, 7), (10, 0)] {
            runs.extend_from_slice(&pos.to_le_bytes()); runs.extend_from_slice(&shape.to_le_bytes());
        }
        assert_eq!(link_text_shapes(&text, &runs).unwrap(), vec![7]);
        let mut mixed = runs.clone();
        mixed[16..20].copy_from_slice(&9u32.to_le_bytes());
        assert!(link_text_shapes(&text, &mixed).is_err());
        assert!(link_text_shapes(&text[..text.len() - 5], &runs).is_err());
    }
    #[test]
    fn resolves_two_separate_link_styles_in_one_paragraph() {
        let field = [3, 0, b'k', b'l', b'h', b'%', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, b'A', 0, b'B', 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        let mut text = field.to_vec(); text.extend_from_slice(&[b' ', 0]); text.extend_from_slice(&field); text.extend_from_slice(&[13, 0]);
        let mut runs = Vec::new();
        for (pos, shape) in [(0u32, 0u32), (8, 7), (10, 0), (27, 8), (29, 0)] {
            runs.extend_from_slice(&pos.to_le_bytes()); runs.extend_from_slice(&shape.to_le_bytes());
        }
        assert_eq!(link_text_shapes(&text, &runs).unwrap(), vec![7, 8]);
        let mut mixed = runs.clone(); mixed[32..36].copy_from_slice(&28u32.to_le_bytes());
        assert!(link_text_shapes(&text, &mixed).is_err());
    }
    #[test]
    fn recognizes_native_hyperlink_fixture() {
        let fixture = include_bytes!("../../../tests/fixtures/source/native-hyperlink-fixture.hwp");
        assert_eq!(collect(fixture).unwrap().len(), 1);
    }
}
