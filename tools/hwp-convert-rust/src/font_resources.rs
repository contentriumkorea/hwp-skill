//! Read comparable font properties independently from HWP and HWPX resources.
use crate::paragraph_audit::{attribute, id, records};
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};
use std::collections::HashMap;

const LANGS: [&str; 7] = [
    "hangul", "latin", "hanja", "japanese", "other", "symbol", "user",
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Font {
    pub(crate) names: [String; 7],
    pub(crate) height: i32,
    pub(crate) bold: bool,
    pub(crate) italic: bool,
    pub(crate) effects: u8,
    pub(crate) text_color: Option<u32>,
    pub(crate) shade_color: Option<u32>,
    pub(crate) underline: Underline,
    pub(crate) strikeout: Option<Strikeout>,
    pub(crate) ratio: [i16; 7],
    pub(crate) spacing: [i16; 7],
    pub(crate) relative: [i16; 7],
    pub(crate) offset: [i16; 7],
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Underline {
    kind: u8,
    shape: u8,
    color: Option<u32>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Strikeout {
    shape: u8,
    color: u32,
}

fn native_color(bytes: &[u8]) -> Option<u32> {
    let raw = u32::from_le_bytes(bytes.try_into().unwrap());
    if raw == u32::MAX {
        None
    } else {
        Some((raw & 0xff) << 16 | (raw & 0xff00) | ((raw >> 16) & 0xff))
    }
}

fn xml_color(value: &str) -> Result<Option<u32>, String> {
    if value.eq_ignore_ascii_case("none") {
        return Ok(None);
    }
    let hex = value
        .strip_prefix('#')
        .filter(|s| s.len() == 6)
        .ok_or("Invalid HWPX font color")?;
    Ok(Some(
        u32::from_str_radix(hex, 16).map_err(|_| "Invalid HWPX font color")?,
    ))
}

fn flag(e: &BytesStart<'_>, name: &str) -> Result<bool, String> {
    match attribute(e, name)?.as_str() {
        "1" | "true" => Ok(true),
        "0" | "false" => Ok(false),
        _ => Err("Invalid HWPX font flag".into()),
    }
}

const UNDERLINE_SHAPES: [&str; 16] = [
    "SOLID",
    "DOT",
    "DASH",
    "DASH_DOT",
    "DASH_DOT_DOT",
    "LONG_DASH",
    "CIRCLE",
    "DOUBLE_SLIM",
    "SLIM_THICK",
    "THICK_SLIM",
    "SLIM_THICK_SLIM",
    "WAVE",
    "DOUBLEWAVE",
    "THICK3D",
    "THICKREV3D",
    "3D",
];

fn xml_underline(e: &BytesStart<'_>) -> Result<Underline, String> {
    let kind = match attribute(e, "type")?.as_str() {
        "NONE" => 0,
        "BOTTOM" => 1,
        "CENTER" => 2,
        "TOP" => 3,
        _ => return Err("Unsupported HWPX underline type".into()),
    };
    if kind == 0 {
        return Ok(Underline::default());
    }
    let shape_name = attribute(e, "shape")?;
    let shape = UNDERLINE_SHAPES
        .iter()
        .position(|s| *s == shape_name)
        .ok_or("Unsupported HWPX underline shape")? as u8;
    Ok(Underline {
        kind,
        shape,
        color: xml_color(&attribute(e, "color")?)?,
    })
}

fn xml_strikeout(e: &BytesStart<'_>) -> Result<Option<Strikeout>, String> {
    let name = attribute(e, "shape")?;
    if name == "NONE" {
        return Ok(None);
    }
    let shape = UNDERLINE_SHAPES
        .iter()
        .position(|s| *s == name)
        .ok_or("Unsupported HWPX strikeout shape")? as u8;
    let color = xml_color(&attribute(e, "color")?)?.ok_or("Missing HWPX strikeout color")?;
    Ok(Some(Strikeout { shape, color }))
}

fn u16at(p: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([p[at], p[at + 1]])
}

pub(crate) fn native(bytes: &[u8]) -> Result<Vec<Font>, String> {
    let mut counts: Option<[usize; 7]> = None;
    let mut faces = Vec::new();
    let mut shapes = Vec::new();
    for (tag, p) in records(bytes)? {
        match tag {
            0x11 => {
                if counts.is_some() || p.len() < 32 {
                    return Err("Invalid HWP font mapping".into());
                }
                let mut next = [0usize; 7];
                for i in 0..7 {
                    next[i] = u32::from_le_bytes(p[(i + 1) * 4..(i + 2) * 4].try_into().unwrap())
                        as usize;
                }
                counts = Some(next);
            }
            0x13 => {
                if p.len() < 3 {
                    return Err("Truncated HWP font name".into());
                }
                let len = usize::from(u16at(p, 1));
                let end = 3usize
                    .checked_add(len * 2)
                    .filter(|end| *end <= p.len())
                    .ok_or("Truncated HWP font name")?;
                let units: Vec<u16> = p[3..end]
                    .chunks_exact(2)
                    .map(|x| u16::from_le_bytes([x[0], x[1]]))
                    .collect();
                faces.push(String::from_utf16(&units).map_err(|_| "Invalid HWP font name")?);
            }
            0x15 => {
                if p.len() < 68 {
                    return Err("Truncated HWP font style".into());
                }
                shapes.push(p);
            }
            _ => {}
        }
    }
    let counts = counts.ok_or("Missing HWP font mapping")?;
    let mut starts = [0usize; 7];
    let mut total = 0usize;
    for i in 0..7 {
        starts[i] = total;
        total = total
            .checked_add(counts[i])
            .ok_or("HWP font mapping overflow")?;
    }
    if total > faces.len() {
        return Err("Missing HWP font names".into());
    }
    let mut result = Vec::new();
    for p in shapes {
        let mut names: [String; 7] = Default::default();
        for i in 0..7 {
            let face = usize::from(u16at(p, i * 2));
            if face >= counts[i] {
                return Err("Invalid HWP font reference".into());
            }
            names[i] = faces[starts[i] + face].clone();
        }
        let flags = u32::from_le_bytes(p[46..50].try_into().unwrap());
        let strike_flag = (flags >> 18) & 7;
        let strikeout = match strike_flag {
            0 => None,
            1 if p.len() >= 74 => {
                let raw = u32::from_le_bytes(p[70..74].try_into().unwrap());
                if raw & 0xff00_0000 != 0 {
                    return Err("Unsupported HWP strikeout color".into());
                }
                Some(Strikeout {
                    shape: ((flags >> 26) & 15) as u8,
                    color: native_color(&p[70..74]).ok_or("Missing HWP strikeout color")?,
                })
            }
            _ => return Err("Unsupported HWP strikeout properties".into()),
        };
        let raw_underline = ((flags >> 2) & 3) as u8;
        let underline_kind = if strikeout.is_some() && raw_underline == 2 {
            0
        } else {
            raw_underline
        };
        result.push(Font {
            names,
            height: i32::from_le_bytes(p[42..46].try_into().unwrap()),
            bold: flags & 2 != 0,
            italic: flags & 1 != 0,
            effects: (if flags & 0x2000 != 0 { 1 } else { 0 })
                | (if flags & 0x4000 != 0 { 2 } else { 0 })
                | (if flags & 0x8000 != 0 { 4 } else { 0 })
                | (if flags & 0x10000 != 0 { 8 } else { 0 })
                | (if flags & 0x02000000 != 0 { 16 } else { 0 })
                | (if flags & 0x40000000 != 0 { 32 } else { 0 }),
            text_color: native_color(&p[52..56]),
            shade_color: native_color(&p[60..64]),
            underline: if underline_kind == 0 {
                Underline::default()
            } else {
                Underline {
                    kind: underline_kind,
                    shape: ((flags >> 4) & 15) as u8,
                    color: native_color(&p[56..60]),
                }
            },
            strikeout,
            ratio: std::array::from_fn(|i| i16::from(p[14 + i])),
            spacing: std::array::from_fn(|i| i16::from(p[21 + i] as i8)),
            relative: std::array::from_fn(|i| i16::from(p[28 + i])),
            offset: std::array::from_fn(|i| i16::from(p[35 + i] as i8)),
        });
    }
    Ok(result)
}

fn array(e: &BytesStart<'_>) -> Result<[i16; 7], String> {
    let mut result = [0i16; 7];
    for i in 0..7 {
        result[i] = attribute(e, LANGS[i])?
            .parse()
            .map_err(|_| "Invalid HWPX font value")?;
    }
    Ok(result)
}

#[derive(Default)]
struct Draft {
    id: u32,
    depth: usize,
    height: i32,
    bold: bool,
    italic: bool,
    effects: u8,
    text_color: Option<u32>,
    shade_color: Option<u32>,
    underline: Option<Underline>,
    strikeout: Option<Option<Strikeout>>,
    refs: Option<[u32; 7]>,
    ratio: Option<[i16; 7]>,
    spacing: Option<[i16; 7]>,
    relative: Option<[i16; 7]>,
    offset: Option<[i16; 7]>,
}

pub(crate) fn hwpx(bytes: &[u8]) -> Result<HashMap<u32, Font>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut fonts: HashMap<(usize, u32), String> = HashMap::new();
    let mut language = None;
    let mut styles = Vec::new();
    let mut current: Option<Draft> = None;
    let mut depth = 0usize;
    loop {
        let event = reader.read_event().map_err(|_| "Invalid HWPX font XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                let local = e.local_name();
                match local.as_ref() {
                    "fontface" => {
                        if empty || language.is_some() {
                            return Err("Invalid HWPX fontface".into());
                        }
                        let lang = attribute(e, "lang")?.to_ascii_lowercase();
                        language = Some((
                            LANGS
                                .iter()
                                .position(|x| *x == lang)
                                .ok_or("Unsupported HWPX font language")?,
                            depth,
                        ));
                    }
                    "font" if language.is_some() => {
                        let (lang, parent) = language.unwrap();
                        if depth == parent + 1 {
                            let face = attribute(e, "face")?;
                            let face = quick_xml::escape::unescape(&face)
                                .map_err(|_| "Invalid HWPX font name")?
                                .into_owned();
                            if fonts.insert((lang, id(e, "id")?), face).is_some() {
                                return Err("Duplicate HWPX font name".into());
                            }
                        }
                    }
                    "charPr" => {
                        if empty || current.is_some() {
                            return Err("Invalid HWPX font style".into());
                        }
                        current = Some(Draft {
                            id: id(e, "id")?,
                            depth,
                            height: attribute(e, "height")?
                                .parse()
                                .map_err(|_| "Invalid HWPX font height")?,
                            text_color: xml_color(&attribute(e, "textColor")?)?,
                            shade_color: xml_color(&attribute(e, "shadeColor")?)?,
                            effects: (if flag(e, "useFontSpace")? { 16 } else { 0 })
                                | (if flag(e, "useKerning")? { 32 } else { 0 }),
                            ..Default::default()
                        });
                    }
                    _ => {
                        if let Some(d) = current.as_mut() {
                            if depth == d.depth + 1 {
                                match local.as_ref() {
                                    "fontRef" => {
                                        let mut refs = [0u32; 7];
                                        for i in 0..7 {
                                            refs[i] = id(e, LANGS[i])?;
                                        }
                                        if d.refs.replace(refs).is_some() {
                                            return Err("Duplicate HWPX font reference".into());
                                        }
                                    }
                                    "ratio" => {
                                        if d.ratio.replace(array(e)?).is_some() {
                                            return Err("Duplicate HWPX font ratio".into());
                                        }
                                    }
                                    "spacing" => {
                                        if d.spacing.replace(array(e)?).is_some() {
                                            return Err("Duplicate HWPX font spacing".into());
                                        }
                                    }
                                    "relSz" => {
                                        if d.relative.replace(array(e)?).is_some() {
                                            return Err("Duplicate HWPX font size".into());
                                        }
                                    }
                                    "offset" => {
                                        if d.offset.replace(array(e)?).is_some() {
                                            return Err("Duplicate HWPX font offset".into());
                                        }
                                    }
                                    "bold" => {
                                        if d.bold {
                                            return Err("Duplicate HWPX bold".into());
                                        }
                                        d.bold = true;
                                    }
                                    "italic" => {
                                        if d.italic {
                                            return Err("Duplicate HWPX italic".into());
                                        }
                                        d.italic = true;
                                    }
                                    "underline" => {
                                        if d.underline.replace(xml_underline(e)?).is_some() {
                                            return Err("Duplicate HWPX underline".into());
                                        }
                                    }
                                    "strikeout" => {
                                        if d.strikeout.replace(xml_strikeout(e)?).is_some() {
                                            return Err("Duplicate HWPX strikeout".into());
                                        }
                                    }
                                    "emboss" | "engrave" | "supscript" | "subscript" => {
                                        let mask = match local.as_ref() {
                                            "emboss" => 1,
                                            "engrave" => 2,
                                            "supscript" => 4,
                                            _ => 8,
                                        };
                                        if d.effects & mask != 0 {
                                            return Err("Duplicate HWPX font effect".into());
                                        }
                                        d.effects |= mask;
                                    }
                                    _ => {}
                                }
                            }
                        }
                    }
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX font nesting")?;
                if e.local_name().as_ref() == "fontface" {
                    if language.take().is_none_or(|(_, parent)| parent != depth) {
                        return Err("Invalid HWPX fontface nesting".into());
                    }
                } else if e.local_name().as_ref() == "charPr" {
                    let d = current.take().ok_or("Missing HWPX font style")?;
                    if d.depth != depth {
                        return Err("Invalid HWPX font style nesting".into());
                    }
                    styles.push(d);
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || language.is_some() || current.is_some() {
        return Err("Incomplete HWPX font XML".into());
    }
    let mut out = HashMap::new();
    for d in styles {
        let refs = d.refs.ok_or("Missing HWPX font references")?;
        let mut names: [String; 7] = Default::default();
        for i in 0..7 {
            names[i] = fonts
                .get(&(i, refs[i]))
                .ok_or("Missing HWPX font name")?
                .clone();
        }
        let font = Font {
            names,
            height: d.height,
            bold: d.bold,
            italic: d.italic,
            effects: d.effects,
            text_color: d.text_color,
            shade_color: d.shade_color,
            underline: d.underline.ok_or("Missing HWPX underline")?,
            strikeout: d.strikeout.ok_or("Missing HWPX strikeout")?,
            ratio: d.ratio.ok_or("Missing HWPX font ratio")?,
            spacing: d.spacing.ok_or("Missing HWPX font spacing")?,
            relative: d.relative.ok_or("Missing HWPX relative size")?,
            offset: d.offset.ok_or("Missing HWPX font offset")?,
        };
        if out.insert(d.id, font).is_some() {
            return Err("Duplicate HWPX font style".into());
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parses_canonical_compound_underline_shapes() {
        for (name, expected) in [
            ("DOT", 1),
            ("DASH", 2),
            ("DOUBLE_SLIM", 7),
            ("SLIM_THICK", 8),
            ("THICK_SLIM", 9),
            ("SLIM_THICK_SLIM", 10),
        ] {
            let xml = format!("<underline type=\"BOTTOM\" shape=\"{name}\" color=\"#000000\"/>");
            let mut reader = Reader::from_str(&xml);
            match reader.read_event().unwrap() {
                Event::Empty(e) => assert_eq!(xml_underline(&e).unwrap().shape, expected),
                _ => panic!("expected underline element"),
            }
        }
        let mut reader =
            Reader::from_str("<underline type=\"BOTTOM\" shape=\"DOUBLE\" color=\"#000000\"/>");
        match reader.read_event().unwrap() {
            Event::Empty(e) => assert!(xml_underline(&e).is_err()),
            _ => panic!("expected underline element"),
        }
    }
    #[test]
    fn colorref_converts_byte_order_and_none() {
        assert_eq!(native_color(&[0x12, 0x34, 0x56, 0]), Some(0x123456));
        assert_eq!(native_color(&[0xff; 4]), None);
        assert_eq!(xml_color("#123456").unwrap(), Some(0x123456));
        assert_eq!(xml_color("none").unwrap(), None);
        assert!(xml_color("#xyz").is_err());
    }
    #[test]
    fn compares_nondefault_color_underline_and_effects() {
        let mut doc = Vec::new();
        let mut record = |tag: u32, payload: &[u8]| {
            doc.extend_from_slice(&((payload.len() as u32) << 20 | tag).to_le_bytes());
            doc.extend_from_slice(payload);
        };
        let mut mapping = [0u8; 32];
        for i in 1..8 {
            mapping[4 * i..4 * i + 4].copy_from_slice(&1u32.to_le_bytes());
        }
        record(0x11, &mapping);
        for _ in 0..7 {
            record(0x13, &[0, 1, 0, b'F', 0]);
        }
        let mut shape = [0u8; 74];
        shape[14..21].fill(100);
        shape[28..35].fill(100);
        shape[42..46].copy_from_slice(&1000i32.to_le_bytes());
        let flags = 2u32 | 4 | (11 << 4) | 0x2000 | 0x02000000 | 0x40000000;
        shape[46..50].copy_from_slice(&flags.to_le_bytes());
        shape[52..56].copy_from_slice(&[0x12, 0x34, 0x56, 0]);
        shape[56..60].copy_from_slice(&[0xab, 0xcd, 0xef, 0]);
        shape[60..64].copy_from_slice(&[0xff; 4]);
        shape[70..74].copy_from_slice(&[0, 0, 255, 0]);
        record(0x15, &shape);
        let fontfaces: String = LANGS
            .iter()
            .map(|lang| {
                format!(
                    "<fontface lang=\"{}\"><font id=\"0\" face=\"F\"/></fontface>",
                    lang.to_uppercase()
                )
            })
            .collect();
        let attrs = |value: i32| -> String {
            LANGS
                .iter()
                .map(|lang| format!(" {lang}=\"{value}\""))
                .collect()
        };
        let header = format!("<h>{fontfaces}<charPr id=\"0\" height=\"1000\" textColor=\"#123456\" shadeColor=\"none\" useFontSpace=\"1\" useKerning=\"1\"><fontRef{}/><ratio{}/><spacing{}/><relSz{}/><offset{}/><underline type=\"BOTTOM\" shape=\"WAVE\" color=\"#ABCDEF\"/><strikeout shape=\"NONE\" color=\"#000000\"/><bold/><emboss/></charPr></h>", attrs(0), attrs(100), attrs(0), attrs(100), attrs(0));
        assert_eq!(
            native(&doc).unwrap()[0],
            hwpx(header.as_bytes()).unwrap()[&0]
        );
        for (code, xml_shape) in [(1u32, "DOT"), (2, "DASH"), (10, "SLIM_THICK_SLIM")] {
            let mut changed = doc.clone();
            let offset = changed.len() - shape.len() + 46;
            changed[offset..offset + 4]
                .copy_from_slice(&((flags & !(15 << 4)) | (code << 4)).to_le_bytes());
            let matching = header.replace("shape=\"WAVE\"", &format!("shape=\"{xml_shape}\""));
            assert_eq!(
                native(&changed).unwrap()[0],
                hwpx(matching.as_bytes()).unwrap()[&0]
            );
        }
        let mut strike_doc = doc.clone();
        let offset = strike_doc.len() - shape.len() + 46;
        strike_doc[offset..offset + 4]
            .copy_from_slice(&(flags | (1 << 18) | (1 << 26)).to_le_bytes());
        let matching = header.replace(
            "strikeout shape=\"NONE\" color=\"#000000\"",
            "strikeout shape=\"DOT\" color=\"#0000FF\"",
        );
        assert_eq!(
            native(&strike_doc).unwrap()[0],
            hwpx(matching.as_bytes()).unwrap()[&0]
        );
        let wrong = matching.replace("strikeout shape=\"DOT\"", "strikeout shape=\"DASH\"");
        assert_ne!(
            native(&strike_doc).unwrap()[0],
            hwpx(wrong.as_bytes()).unwrap()[&0]
        );
        strike_doc[offset..offset + 4].copy_from_slice(&(flags | (2 << 18)).to_le_bytes());
        assert_eq!(
            native(&strike_doc).unwrap_err(),
            "Unsupported HWP strikeout properties"
        );
    }
}
