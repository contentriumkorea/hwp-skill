//! Compare each picture's paragraph position, object ID, and referenced asset bytes.
use crate::{
    image_assets::Assets,
    paragraph_audit::{attribute, id},
};
use quick_xml::{events::Event, Reader, XmlVersion};
use std::collections::HashSet;

#[derive(Default)]
struct NativeParagraph {
    level: u32,
    text_seen: bool,
    anchors: Vec<usize>,
    images: Vec<(u32, Option<u16>)>,
}

fn anchors(text: &[u8]) -> Result<Vec<usize>, String> {
    if text.len() % 2 != 0 {
        return Err("Invalid HWP image anchor text".into());
    }
    let mut out = Vec::new();
    let mut pos = 0usize;
    let mut visible = 0usize;
    while pos < text.len() / 2 {
        let code = u16::from_le_bytes([text[2 * pos], text[2 * pos + 1]]);
        let size = if matches!(code, 1..=9 | 11 | 12 | 14..=23) {
            8
        } else {
            1
        };
        if pos + size > text.len() / 2 {
            return Err("Truncated HWP image anchor".into());
        }
        if code == 11 && &text[2 * pos + 2..2 * pos + 6] == b" osg" {
            out.push(visible);
        }
        if code >= 32 || matches!(code, 9 | 10 | 24 | 30 | 31) {
            visible += 1;
        }
        pos += size;
    }
    Ok(out)
}

fn source_paragraphs(bytes: &[u8]) -> Result<Vec<NativeParagraph>, String> {
    let mut paragraphs: Vec<NativeParagraph> = Vec::new();
    let mut stack: Vec<usize> = Vec::new();
    let mut active: Option<(u32, usize, usize)> = None;
    let mut at = 0usize;
    while at < bytes.len() {
        let read = |pos| -> Result<u32, String> {
            Ok(u32::from_le_bytes(
                bytes
                    .get(pos..pos + 4)
                    .ok_or("Truncated HWP image record")?
                    .try_into()
                    .unwrap(),
            ))
        };
        let word = read(at)?;
        at += 4;
        let tag = word & 0x3ff;
        let level = (word >> 10) & 0x3ff;
        let mut size = (word >> 20) as usize;
        if size == 0xfff {
            size = read(at)? as usize;
            at += 4;
        }
        let end = at
            .checked_add(size)
            .filter(|end| *end <= bytes.len())
            .ok_or("HWP image record exceeds stream")?;
        let data = &bytes[at..end];
        if active.is_some_and(|(d, _, _)| level <= d) {
            active = None;
        }
        if tag == 0x42 {
            while stack.last().is_some_and(|i| paragraphs[*i].level >= level) {
                stack.pop();
            }
            if paragraphs.len() >= 1_000_000 {
                return Err("Too many HWP paragraphs".into());
            }
            paragraphs.push(NativeParagraph {
                level,
                ..Default::default()
            });
            stack.push(paragraphs.len() - 1);
        } else if tag == 0x43 || tag == 0x47 {
            while stack.last().is_some_and(|i| paragraphs[*i].level >= level) {
                stack.pop();
            }
            if tag == 0x43 {
                let p = &mut paragraphs[*stack.last().ok_or("Image text without paragraph")?];
                if p.text_seen {
                    return Err("Duplicate HWP image text".into());
                }
                p.text_seen = true;
                p.anchors = anchors(data)?;
            } else if data.starts_with(b" osg") {
                if data.len() < 40 {
                    return Err("Truncated HWP image control".into());
                }
                let image_id = u32::from_le_bytes(data[36..40].try_into().unwrap());
                if image_id == 0 {
                    return Err("Missing HWP picture ID".into());
                }
                let p = *stack.last().ok_or("HWP image without paragraph")?;
                paragraphs[p].images.push((image_id, None));
                active = Some((level, p, paragraphs[p].images.len() - 1));
            }
        } else if tag == 0x55 {
            let (_, p, n) = active.ok_or("Orphaned HWP image record")?;
            if data.len() < 73 {
                return Err("Truncated HWP picture asset reference".into());
            }
            let asset = u16::from_le_bytes([data[71], data[72]]);
            if asset == 0 || paragraphs[p].images[n].1.replace(asset).is_some() {
                return Err("Invalid HWP picture asset reference".into());
            }
        }
        at = end;
    }
    Ok(paragraphs)
}

#[derive(Default)]
struct TargetParagraph {
    len: usize,
    images: Vec<(usize, u32, Option<String>)>,
}

fn target_paragraphs(bytes: &[u8]) -> Result<Vec<TargetParagraph>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut paragraphs: Vec<TargetParagraph> = Vec::new();
    let mut stack: Vec<(usize, usize)> = Vec::new();
    let mut runs: Vec<(usize, usize)> = Vec::new();
    let mut picture: Option<(usize, usize, usize)> = None;
    let mut depth = 0usize;
    let mut text_depth = 0usize;
    loop {
        let event = reader.read_event().map_err(|_| "Invalid HWPX image XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                let local = e.local_name();
                if local.as_ref() == "p" {
                    if paragraphs.len() >= 1_000_000 {
                        return Err("Too many HWPX paragraphs".into());
                    }
                    paragraphs.push(TargetParagraph::default());
                    if !empty {
                        stack.push((paragraphs.len() - 1, depth));
                    }
                } else if local.as_ref() == "run"
                    && stack.last().is_some_and(|(_, parent)| depth == *parent + 1)
                {
                    if !empty {
                        runs.push((stack.last().unwrap().0, depth));
                    }
                } else if local.as_ref() == "t"
                    && runs.last().is_some_and(|(_, parent)| depth == *parent + 1)
                    && !empty
                {
                    text_depth += 1;
                } else if local.as_ref() == "pic"
                    && runs.last().is_some_and(|(_, parent)| depth == *parent + 1)
                {
                    if empty || picture.is_some() {
                        return Err("Invalid HWPX picture nesting".into());
                    }
                    let p = runs.last().unwrap().0;
                    let object = id(e, "id")?;
                    if object == 0 {
                        return Err("Missing HWPX picture ID".into());
                    }
                    let start = paragraphs[p].len;
                    paragraphs[p].images.push((start, object, None));
                    picture = Some((p, paragraphs[p].images.len() - 1, depth));
                } else if local.as_ref() == "img"
                    && picture.is_some_and(|(_, _, parent)| depth == parent + 1)
                {
                    let (p, i, _) = picture.unwrap();
                    let reference = attribute(e, "binaryItemIDRef")?;
                    if reference.is_empty()
                        || paragraphs[p].images[i].2.replace(reference).is_some()
                    {
                        return Err("Invalid HWPX picture asset reference".into());
                    }
                } else if text_depth > 0
                    && empty
                    && matches!(
                        local.as_ref(),
                        "tab" | "lineBreak" | "nbSpace" | "fwSpace" | "hypen"
                    )
                {
                    let (p, _) = *stack.last().ok_or("Image text without paragraph")?;
                    paragraphs[p].len += 1;
                } else if text_depth > 0 {
                    return Err("Unverified HWPX inline text element".into());
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(ref e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX picture nesting")?;
                match e.local_name().as_ref() {
                    "p" => {
                        if stack.pop().is_none_or(|(_, parent)| parent != depth) {
                            return Err("Invalid HWPX paragraph nesting".into());
                        }
                    }
                    "run" if runs.last().is_some_and(|(_, parent)| *parent == depth) => {
                        runs.pop();
                    }
                    "pic" if picture.is_some_and(|(_, _, parent)| parent == depth) => {
                        picture = None;
                    }
                    "t" if text_depth > 0 => {
                        text_depth -= 1;
                    }
                    _ => {}
                }
            }
            Event::Text(e) if text_depth > 0 => {
                let value = e.xml_content(XmlVersion::Explicit1_0);
                let decoded =
                    quick_xml::escape::unescape(&value).map_err(|_| "Invalid HWPX image text")?;
                paragraphs[stack.last().ok_or("Image text without paragraph")?.0].len +=
                    decoded.encode_utf16().count();
            }
            Event::CData(e) if text_depth > 0 => {
                paragraphs[stack.last().ok_or("Image text without paragraph")?.0].len += e
                    .xml_content(XmlVersion::Explicit1_0)
                    .encode_utf16()
                    .count();
            }
            Event::GeneralRef(e) if text_depth > 0 => {
                let c = match e
                    .resolve_char_ref()
                    .map_err(|_| "Invalid HWPX character reference")?
                {
                    Some(c) => c,
                    None => match e.as_ref() {
                        "amp" => '&',
                        "lt" => '<',
                        "gt" => '>',
                        "quot" => '"',
                        "apos" => '\'',
                        _ => return Err("Unknown HWPX entity".into()),
                    },
                };
                paragraphs[stack.last().ok_or("Image text without paragraph")?.0].len +=
                    c.len_utf16();
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || text_depth != 0 || !stack.is_empty() || !runs.is_empty() || picture.is_some() {
        return Err("Incomplete HWPX picture XML".into());
    }
    Ok(paragraphs)
}

#[derive(Default)]
pub(crate) struct Seen {
    objects: HashSet<u32>,
    source: HashSet<u16>,
    target: HashSet<String>,
}
impl Seen {
    pub(crate) fn include_brushes(&mut self, brushes: Vec<(u16, String)>) {
        for (source, target) in brushes {
            self.source.insert(source);
            self.target.insert(target);
        }
    }
    pub(crate) fn compare_section(
        &mut self,
        source: &[u8],
        target: &[u8],
        assets: &Assets,
    ) -> Result<(), String> {
        let left = source_paragraphs(source)?;
        let right = target_paragraphs(target)?;
        if left.len() != right.len() {
            return Err("HWP and HWPX image paragraph count differs".into());
        }
        for (a, b) in left.iter().zip(right.iter()) {
            if a.anchors.len() != a.images.len() || a.images.len() != b.images.len() {
                return Err("HWP and HWPX picture count differs".into());
            }
            for ((position, (object, asset)), (target_position, target_object, target_asset)) in
                a.anchors.iter().zip(&a.images).zip(&b.images)
            {
                let asset = asset.ok_or("Missing HWP picture asset")?;
                let target_asset = target_asset.as_ref().ok_or("Missing HWPX picture asset")?;
                if !self.objects.insert(*object)
                    || position != target_position
                    || object != target_object
                {
                    return Err("HWP and HWPX picture position or ID differs".into());
                }
                let a = assets
                    .source
                    .get(&asset)
                    .ok_or("Missing HWP picture bytes")?;
                let b = assets
                    .target
                    .get(target_asset)
                    .ok_or("Missing HWPX picture bytes")?;
                if a != b {
                    return Err("HWP and HWPX picture references differ".into());
                }
                self.source.insert(asset);
                self.target.insert(target_asset.clone());
            }
        }
        Ok(())
    }
    pub(crate) fn finish(&self, assets: &Assets) -> Result<(), String> {
        if self.source.len() != assets.source.len() || self.target.len() != assets.target.len() {
            return Err("Unreferenced image assets cannot be verified".into());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn make_source() -> Vec<u8> {
        let mut out = Vec::new();
        let mut record = |tag: u32, level: u32, payload: &[u8]| {
            out.extend_from_slice(
                &((payload.len() as u32) << 20 | level << 10 | tag).to_le_bytes(),
            );
            out.extend_from_slice(payload);
        };
        record(0x42, 0, &[0; 22]);
        let mut text = vec![b'A', 0];
        for letter in [b'B', b'C'] {
            text.extend_from_slice(&[11, 0]);
            text.extend_from_slice(b" osg");
            text.extend_from_slice(&[0; 10]);
            text.extend_from_slice(&[letter, 0]);
        }
        record(0x43, 1, &text);
        for (object, asset) in [(101u32, 1u16), (102, 2)] {
            let mut header = [0u8; 40];
            header[..4].copy_from_slice(b" osg");
            header[36..40].copy_from_slice(&object.to_le_bytes());
            record(0x47, 1, &header);
            let mut picture = [0u8; 73];
            picture[71..73].copy_from_slice(&asset.to_le_bytes());
            record(0x55, 2, &picture);
        }
        out
    }
    fn assets() -> Assets {
        Assets {
            source: [(1, [1; 32]), (2, [2; 32])].into_iter().collect(),
            target: [("x".to_owned(), [1; 32]), ("y".to_owned(), [2; 32])]
                .into_iter()
                .collect::<HashMap<_, _>>(),
        }
    }
    #[test]
    fn detects_swapped_assets_and_shifted_picture_positions() {
        let source = make_source();
        let assets = assets();
        let good = br#"<s><p><run><t>A</t><pic id="101"><img binaryItemIDRef="x"/></pic><t>B</t><pic id="102"><img binaryItemIDRef="y"/></pic><t>C</t></run></p></s>"#;
        let mut seen = Seen::default();
        seen.compare_section(&source, good, &assets).unwrap();
        seen.finish(&assets).unwrap();
        let swapped = br#"<s><p><run><t>A</t><pic id="101"><img binaryItemIDRef="y"/></pic><t>B</t><pic id="102"><img binaryItemIDRef="x"/></pic><t>C</t></run></p></s>"#;
        assert_eq!(
            Seen::default()
                .compare_section(&source, swapped, &assets)
                .unwrap_err(),
            "HWP and HWPX picture references differ"
        );
        let shifted = br#"<s><p><run><t>AB</t><pic id="101"><img binaryItemIDRef="x"/></pic><pic id="102"><img binaryItemIDRef="y"/></pic><t>C</t></run></p></s>"#;
        assert_eq!(
            Seen::default()
                .compare_section(&source, shifted, &assets)
                .unwrap_err(),
            "HWP and HWPX picture position or ID differs"
        );
    }
}
