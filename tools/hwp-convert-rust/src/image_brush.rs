//! Verify native cell/background images separately from paragraph pictures.
//! Ordinal borderFill IDs tie the native asset to the corresponding style.
//! Table audits separately verify the cell/zone references to that style.
use crate::image_assets::Assets;
use crate::paragraph_audit::{attribute, id, records};
use quick_xml::{events::Event, Reader};
use std::collections::{HashMap, HashSet};

type Brushes = HashMap<u32, (&'static str, u16)>;

fn native(doc: &[u8]) -> Result<Brushes, String> {
    let mut brushes = HashMap::new();
    let mut ordinal = 0u32;
    for (tag, data) in records(doc)? {
        if tag != 0x14 {
            continue;
        }
        ordinal += 1;
        if data.len() < 36 {
            continue;
        }
        let kind = u32::from_le_bytes(data[32..36].try_into().unwrap());
        if kind & 2 == 0 {
            continue;
        }
        if kind != 2 || data.len() != 47 || data[37..40] != [0; 3] || data[42..] != [0; 5] {
            return Err("Unsupported HWP image fill options".into());
        }
        let mode = match data[36] {
            0 => "TILE",
            5 => "TOTAL",
            6 => "CENTER",
            15 => "ZOOM",
            _ => return Err("Unsupported HWP image fill mode".into()),
        };
        let asset = u16::from_le_bytes([data[40], data[41]]);
        if asset == 0 {
            return Err("Missing HWP image fill asset ID".into());
        }
        brushes.insert(ordinal, (mode, asset));
    }
    Ok(brushes)
}

pub(crate) fn compare(
    doc: &[u8],
    header: &[u8],
    assets: &Assets,
) -> Result<Vec<(u16, String)>, String> {
    let mut expected = native(doc)?;
    let mut reader = Reader::from_reader(header);
    let mut stack = Vec::<String>::new();
    let mut ids = HashSet::new();
    let mut border = None;
    let mut active = None;
    let mut matched = Vec::new();
    loop {
        let event = reader
            .read_event()
            .map_err(|_| "Invalid HWPX image fill XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                let name = e.local_name();
                let parent = stack.last().map(String::as_str);
                match name.as_ref() {
                    "borderFill" => {
                        let n = id(e, "id")?;
                        if n == 0 || empty || border.is_some() || !ids.insert(n) {
                            return Err("Ambiguous HWPX image fill resource".into());
                        }
                        border = Some(n);
                    }
                    "imgBrush" => {
                        if empty
                            || parent != Some("fillBrush")
                            || stack.iter().rev().nth(1).map(String::as_str) != Some("borderFill")
                            || active.is_some()
                        {
                            return Err("Invalid image brush location".into());
                        }
                        let n = border.ok_or("Missing HWPX image brush parent")?;
                        let (mode, asset) =
                            expected.remove(&n).ok_or("Unexpected HWPX image brush")?;
                        if attribute(e, "mode")? != mode {
                            return Err("HWPX image fill mode differs".into());
                        }
                        active = Some(asset);
                    }
                    "img" => {
                        let asset = active
                            .take()
                            .ok_or("Unexpected HWPX image fill reference")?;
                        if !empty
                            || parent != Some("imgBrush")
                            || id(e, "bright")? != 0
                            || id(e, "contrast")? != 0
                            || id(e, "alpha")? != 0
                            || attribute(e, "effect")? != "REAL_PIC"
                        {
                            return Err("Unsupported HWPX image fill effects".into());
                        }
                        let target = attribute(e, "binaryItemIDRef")?;
                        if target != format!("BIN{asset:04X}")
                            || assets
                                .source
                                .get(&asset)
                                .ok_or("Missing native brush image")?
                                != assets
                                    .target
                                    .get(&target)
                                    .ok_or("Missing target brush image")?
                        {
                            return Err("HWPX image fill asset differs".into());
                        }
                        matched.push((asset, target));
                    }
                    _ if parent == Some("imgBrush") => {
                        return Err("Unknown image brush child".into())
                    }
                    _ => {}
                }
                if !empty {
                    if stack.len() >= 128 {
                        return Err("Too many HWPX header levels".into());
                    }
                    stack.push(name.as_ref().to_owned());
                }
            }
            Event::End(e) => {
                if stack.pop().as_deref() != Some(e.local_name().as_ref()) {
                    return Err("Invalid HWPX fill nesting".into());
                }
                match e.local_name().as_ref() {
                    "borderFill" => border = None,
                    "imgBrush" if active.is_some() => return Err("Missing HWPX fill image".into()),
                    _ => {}
                }
            }
            Event::DocType(_) => return Err("Header DTD is not permitted".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if !stack.is_empty() || !expected.is_empty() || active.is_some() {
        return Err("Missing HWPX image fill".into());
    }
    Ok(matched)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn binds_brush_id_mode_and_image_bytes() {
        let mut data = vec![0u8; 47];
        data[32] = 2;
        data[36] = 5;
        data[40] = 10;
        let mut doc = (0x14u32 | (47 << 20)).to_le_bytes().to_vec();
        doc.extend_from_slice(&data);
        let mut assets = Assets {
            source: HashMap::from([(10, [1; 32])]),
            target: HashMap::from([("BIN000A".into(), [1; 32])]),
        };
        let xml = r#"<borderFill id="1"><fillBrush><imgBrush mode="TOTAL"><img binaryItemIDRef="BIN000A" bright="0" contrast="0" effect="REAL_PIC" alpha="0"/></imgBrush></fillBrush></borderFill>"#;
        assert_eq!(
            compare(&doc, xml.as_bytes(), &assets).unwrap(),
            vec![(10, "BIN000A".to_owned())]
        );
        for (a, b) in [
            ("TOTAL", "TILE"),
            ("BIN000A", "BIN0001"),
            ("REAL_PIC", "GRAY_SCALE"),
            ("id=\"1\"", "id=\"2\""),
            ("alpha=\"0\"", "alpha=\"1\""),
        ] {
            assert!(compare(&doc, xml.replace(a, b).as_bytes(), &assets).is_err());
        }
        assert!(compare(&doc, b"<head/>", &assets).is_err());
        assert!(compare(&[], xml.as_bytes(), &assets).is_err());
        assets.source.insert(10, [2; 32]);
        assert!(compare(&doc, xml.as_bytes(), &assets).is_err());
    }
}
