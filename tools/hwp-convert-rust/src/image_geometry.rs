//! Compare picture size and crop coordinates; transforms still require further audit.
use crate::paragraph_audit::{attribute, id};
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};

#[derive(Debug, PartialEq, Eq)]
struct Geometry {
    id: u32,
    size: [u32; 2],
    clip: [i32; 4],
    dimensions: [i32; 2],
}

fn native(bytes: &[u8]) -> Result<Vec<Geometry>, String> {
    let mut out = Vec::new();
    let mut active: Option<(u32, u32, [u32; 2], bool)> = None;
    let mut at = 0usize;
    while at < bytes.len() {
        let read = |pos| -> Result<u32, String> {
            Ok(u32::from_le_bytes(
                bytes
                    .get(pos..pos + 4)
                    .ok_or("Truncated HWP picture record")?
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
            .ok_or("HWP picture record exceeds stream")?;
        let data = &bytes[at..end];
        if active
            .as_ref()
            .is_some_and(|(parent, _, _, _)| level <= *parent)
        {
            if active.as_ref().is_some_and(|(_, _, _, seen)| !seen) {
                return Err("Missing HWP picture geometry".into());
            }
            active = None;
        }
        if tag == 0x47 && data.starts_with(b" osg") {
            if data.len() < 40 {
                return Err("Truncated HWP picture control".into());
            }
            let value = |i| u32::from_le_bytes(data[i..i + 4].try_into().unwrap());
            let object = value(36);
            if object == 0 {
                return Err("Missing HWP picture ID".into());
            }
            active = Some((level, object, [value(16), value(20)], false));
        } else if tag == 0x55 {
            let (_, object, size, seen) = active.as_mut().ok_or("Orphaned HWP picture geometry")?;
            if *seen || data.len() < 90 {
                return Err("Invalid HWP picture geometry".into());
            }
            let value = |i| i32::from_le_bytes(data[i..i + 4].try_into().unwrap());
            out.push(Geometry {
                id: *object,
                size: *size,
                clip: [value(44), value(48), value(52), value(56)],
                dimensions: [value(82), value(86)],
            });
            *seen = true;
        }
        at = end;
    }
    if active.is_some_and(|(_, _, _, seen)| !seen) {
        return Err("Missing HWP picture geometry".into());
    }
    Ok(out)
}

fn number(e: &BytesStart<'_>, name: &str) -> Result<i32, String> {
    attribute(e, name)?
        .parse()
        .map_err(|_| "Invalid HWPX picture measurement".into())
}

struct Draft {
    id: u32,
    depth: usize,
    size: Option<[u32; 2]>,
    clip: Option<[i32; 4]>,
    dimensions: Option<[i32; 2]>,
}
fn hwpx(bytes: &[u8]) -> Result<Vec<Geometry>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut out = Vec::new();
    let mut active: Option<Draft> = None;
    let mut depth = 0usize;
    loop {
        let event = reader
            .read_event()
            .map_err(|_| "Invalid HWPX picture XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                if e.local_name().as_ref() == "pic" {
                    if empty || active.is_some() {
                        return Err("Invalid HWPX picture nesting".into());
                    }
                    active = Some(Draft {
                        id: id(e, "id")?,
                        depth,
                        size: None,
                        clip: None,
                        dimensions: None,
                    });
                } else if let Some(picture) = active.as_mut() {
                    if depth == picture.depth + 1 {
                        match e.local_name().as_ref() {
                            "sz" => {
                                if picture
                                    .size
                                    .replace([id(e, "width")?, id(e, "height")?])
                                    .is_some()
                                {
                                    return Err("Duplicate HWPX picture size".into());
                                }
                            }
                            "imgClip" => {
                                if picture
                                    .clip
                                    .replace([
                                        number(e, "left")?,
                                        number(e, "top")?,
                                        number(e, "right")?,
                                        number(e, "bottom")?,
                                    ])
                                    .is_some()
                                {
                                    return Err("Duplicate HWPX picture crop".into());
                                }
                            }
                            "imgDim" => {
                                if picture
                                    .dimensions
                                    .replace([number(e, "dimwidth")?, number(e, "dimheight")?])
                                    .is_some()
                                {
                                    return Err("Duplicate HWPX picture dimensions".into());
                                }
                            }
                            _ => {}
                        }
                    }
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX picture nesting")?;
                if e.local_name().as_ref() == "pic" {
                    let p = active.take().ok_or("Missing HWPX picture")?;
                    if p.depth != depth || p.id == 0 {
                        return Err("Invalid HWPX picture ID".into());
                    }
                    out.push(Geometry {
                        id: p.id,
                        size: p.size.ok_or("Missing HWPX picture size")?,
                        clip: p.clip.ok_or("Missing HWPX picture crop")?,
                        dimensions: p.dimensions.ok_or("Missing HWPX picture dimensions")?,
                    });
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || active.is_some() {
        return Err("Incomplete HWPX picture XML".into());
    }
    Ok(out)
}

pub(crate) fn compare_section(source: &[u8], target: &[u8]) -> Result<(), String> {
    if native(source)? != hwpx(target)? {
        return Err("HWP and HWPX picture size or crop differs".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn detects_changed_size_and_crop() {
        let mut body = Vec::new();
        let mut header = [0u8; 40];
        header[..4].copy_from_slice(b" osg");
        header[16..20].copy_from_slice(&2000u32.to_le_bytes());
        header[20..24].copy_from_slice(&1000u32.to_le_bytes());
        header[36..40].copy_from_slice(&123u32.to_le_bytes());
        body.extend_from_slice(&((40u32 << 20) | (1 << 10) | 0x47).to_le_bytes());
        body.extend_from_slice(&header);
        let mut picture = [0u8; 91];
        for (offset, value) in [
            (44, 10i32),
            (48, 20),
            (52, 500),
            (56, 400),
            (82, 600),
            (86, 450),
        ] {
            picture[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
        }
        body.extend_from_slice(&((91u32 << 20) | (2 << 10) | 0x55).to_le_bytes());
        body.extend_from_slice(&picture);
        let target = r#"<s><pic id="123"><sz width="2000" height="1000"/><imgClip left="10" top="20" right="500" bottom="400"/><imgDim dimwidth="600" dimheight="450"/></pic></s>"#;
        compare_section(&body, target.as_bytes()).unwrap();
        assert!(compare_section(
            &body,
            target
                .replace("width=\"2000\"", "width=\"2001\"")
                .as_bytes()
        )
        .is_err());
        assert!(compare_section(
            &body,
            target.replace("right=\"500\"", "right=\"501\"").as_bytes()
        )
        .is_err());
    }
}
