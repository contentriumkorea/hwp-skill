//! Compare supported paragraph-anchored and floating picture placements.
use crate::paragraph_audit::{attribute, id, records};
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};

#[derive(Debug, PartialEq, Eq)]
struct Placement {
    id: u32,
    z: i32,
    wrap: u8,
    flow: u8,
    vert: u8,
    horz: u8,
    inline: bool,
    flow_text: bool,
    overlap: bool,
    y: i32,
    x: i32,
    margin: [u16; 4],
}

fn native(bytes: &[u8]) -> Result<Vec<Placement>, String> {
    let mut result = Vec::new();
    for (tag, p) in records(bytes)? {
        if tag != 0x47 || !p.starts_with(b" osg") {
            continue;
        }
        if p.len() < 40 {
            return Err("Truncated HWP picture placement".into());
        }
        let u32at = |i| u32::from_le_bytes(p[i..i + 4].try_into().unwrap());
        let i32at = |i| i32::from_le_bytes(p[i..i + 4].try_into().unwrap());
        let prop = u32at(4);
        let object = u32at(36);
        let z = i32at(24);
        if object == 0
            || z < 0
            || ((prop >> 2) & 1) != 0
            || ((prop >> 5) & 7) != 0
            || ((prop >> 10) & 7) != 0
            || ((prop >> 15) & 7) != 4
            || ((prop >> 18) & 3) != 2
            || ((prop >> 20) & 1) != 0
            || ((prop >> 26) & 7) != 1
            || ((prop >> 29) & 7) != 0
        {
            return Err("Unsupported HWP picture placement flags".into());
        }
        let inline = prop & 1 != 0;
        let (wrap, flow, vert, horz, flow_text, overlap, y, x) = if inline {
            if !matches!(
                prop,
                0x042A0311 | 0x042A2311 | 0x042A2211 | 0x042A6311 | 0x040A2311 | 0x040A6311
            ) || i32at(8) != 0
                || i32at(12) != 0
            {
                return Err("Unsupported HWP inline picture".into());
            }
            (
                3,
                0,
                2,
                ((prop >> 8) & 3) as u8,
                prop & 0x2000 != 0,
                prop & 0x4000 != 0,
                0,
                0,
            )
        } else {
            let v = ((prop >> 3) & 3) as u8;
            let h = ((prop >> 8) & 3) as u8;
            // Native HWP wrap values differ from the HWPX enumeration.
            let w = match (prop >> 21) & 7 {
                0 => 0,
                1 => 3,
                2 => 4,
                3 => 5,
                _ => return Err("Unverified floating picture wrap".into()),
            };
            if v > 2 {
                return Err("Unsupported HWP picture placement".into());
            }
            let f = if w <= 2 { ((prop >> 24) & 3) as u8 } else { 0 };
            let follow = v == 2 && ((prop >> 13) & 1) != 0;
            let overlap = ((prop >> 14) & 1) != 0;
            (w, f, v, h, follow, overlap, i32at(8), i32at(12))
        };
        let margin = std::array::from_fn(|i| u16::from_le_bytes([p[28 + 2 * i], p[29 + 2 * i]]));
        result.push(Placement {
            id: object,
            z,
            wrap,
            flow,
            vert,
            horz,
            inline,
            flow_text,
            overlap,
            y,
            x,
            margin,
        });
    }
    Ok(result)
}

fn integer(e: &BytesStart<'_>, name: &str) -> Result<i32, String> {
    let n: i64 = attribute(e, name)?
        .parse()
        .map_err(|_| "Invalid HWPX picture placement integer")?;
    if let Ok(v) = i32::try_from(n) {
        return Ok(v);
    }
    Ok(u32::try_from(n).map_err(|_| "Invalid HWPX picture placement integer")? as i32)
}
fn index(e: &BytesStart<'_>, name: &str, allowed: &[&str]) -> Result<u8, String> {
    let value = attribute(e, name)?;
    allowed
        .iter()
        .position(|v| *v == value)
        .map(|v| v as u8)
        .ok_or_else(|| "Unsupported HWPX picture placement".into())
}
fn flag(e: &BytesStart<'_>, name: &str) -> Result<bool, String> {
    match attribute(e, name)?.as_str() {
        "0" | "false" => Ok(false),
        "1" | "true" => Ok(true),
        _ => Err("Invalid HWPX picture placement flag".into()),
    }
}

struct Draft {
    id: u32,
    depth: usize,
    z: i32,
    wrap: u8,
    flow: u8,
    pos: Option<(u8, u8, bool, bool, bool, i32, i32)>,
    margin: Option<[u16; 4]>,
}
fn hwpx(bytes: &[u8]) -> Result<Vec<Placement>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut current: Option<Draft> = None;
    let mut out = Vec::new();
    let mut depth = 0usize;
    loop {
        let event = reader
            .read_event()
            .map_err(|_| "Invalid HWPX picture placement XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                if e.local_name().as_ref() == "pic" {
                    if empty || current.is_some() {
                        return Err("Invalid HWPX picture nesting".into());
                    }
                    if attribute(e, "numberingType")? != "PICTURE"
                        || integer(e, "lock")? != 0
                        || integer(e, "groupLevel")? != 0
                        || integer(e, "reverse")? != 0
                    {
                        return Err("Unsupported HWPX picture attributes".into());
                    }
                    current = Some(Draft {
                        id: id(e, "id")?,
                        depth,
                        z: integer(e, "zOrder")?,
                        wrap: index(
                            e,
                            "textWrap",
                            &[
                                "SQUARE",
                                "TIGHT",
                                "THROUGH",
                                "TOP_AND_BOTTOM",
                                "BEHIND_TEXT",
                                "IN_FRONT_OF_TEXT",
                            ],
                        )?,
                        flow: index(
                            e,
                            "textFlow",
                            &["BOTH_SIDES", "LEFT_ONLY", "RIGHT_ONLY", "LARGEST_ONLY"],
                        )?,
                        pos: None,
                        margin: None,
                    });
                } else if let Some(p) = current.as_mut() {
                    if depth == p.depth + 1 {
                        match e.local_name().as_ref() {
                            "pos" => {
                                if attribute(e, "vertAlign")? != "TOP"
                                    || attribute(e, "horzAlign")? != "LEFT"
                                    || flag(e, "affectLSpacing")?
                                    || flag(e, "holdAnchorAndSO")?
                                {
                                    return Err("Unsupported HWPX picture position".into());
                                }
                                let v = (
                                    index(e, "vertRelTo", &["PAPER", "PAGE", "PARA"])?,
                                    index(e, "horzRelTo", &["PAPER", "PAGE", "COLUMN", "PARA"])?,
                                    flag(e, "treatAsChar")?,
                                    flag(e, "flowWithText")?,
                                    flag(e, "allowOverlap")?,
                                    integer(e, "vertOffset")?,
                                    integer(e, "horzOffset")?,
                                );
                                if p.pos.replace(v).is_some() {
                                    return Err("Duplicate HWPX picture position".into());
                                }
                            }
                            "outMargin" => {
                                let mut m = [0u16; 4];
                                for (i, name) in
                                    ["left", "right", "top", "bottom"].iter().enumerate()
                                {
                                    m[i] = u16::try_from(id(e, name)?)
                                        .map_err(|_| "Invalid HWPX picture margin")?;
                                }
                                if p.margin.replace(m).is_some() {
                                    return Err("Duplicate HWPX picture margin".into());
                                }
                            }
                            _ => {}
                        }
                    }
                }
                if !empty {
                    depth += 1
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX picture nesting")?;
                if e.local_name().as_ref() == "pic" {
                    let p = current.take().ok_or("Missing HWPX picture")?;
                    if p.depth != depth || p.id == 0 || p.z < 0 {
                        return Err("Invalid HWPX picture ID".into());
                    }
                    let (vert, horz, inline, flow_text, overlap, y, x) =
                        p.pos.ok_or("Missing HWPX picture position")?;
                    out.push(Placement {
                        id: p.id,
                        z: p.z,
                        wrap: p.wrap,
                        flow: p.flow,
                        vert,
                        horz,
                        inline,
                        flow_text,
                        overlap,
                        y,
                        x,
                        margin: p.margin.ok_or("Missing HWPX picture margin")?,
                    });
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || current.is_some() {
        return Err("Incomplete HWPX picture placement XML".into());
    }
    Ok(out)
}
pub(crate) fn compare_section(source: &[u8], target: &[u8]) -> Result<(), String> {
    if native(source)? != hwpx(target)? {
        return Err("HWP and HWPX picture placement differs".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn detects_changed_inline_placement_and_margin() {
        let mut p = [0u8; 40];
        p[..4].copy_from_slice(b" osg");
        p[4..8].copy_from_slice(&0x042A0311u32.to_le_bytes());
        p[24..28].copy_from_slice(&3i32.to_le_bytes());
        p[28..30].copy_from_slice(&25u16.to_le_bytes());
        p[36..40].copy_from_slice(&123u32.to_le_bytes());
        let mut data = ((40u32 << 20) | (1 << 10) | 0x47).to_le_bytes().to_vec();
        data.extend_from_slice(&p);
        let xml = r#"<s><pic id="123" zOrder="3" numberingType="PICTURE" lock="0" groupLevel="0" reverse="0" textWrap="TOP_AND_BOTTOM" textFlow="BOTH_SIDES"><pos vertRelTo="PARA" horzRelTo="PARA" vertAlign="TOP" horzAlign="LEFT" treatAsChar="1" affectLSpacing="0" flowWithText="0" allowOverlap="0" holdAnchorAndSO="0" vertOffset="0" horzOffset="0"/><outMargin left="25" right="0" top="0" bottom="0"/></pic></s>"#;
        compare_section(&data, xml.as_bytes()).unwrap();
        assert_eq!(
            compare_section(
                &data,
                xml.replace("treatAsChar=\"1\"", "treatAsChar=\"0\"")
                    .as_bytes()
            )
            .unwrap_err(),
            "HWP and HWPX picture placement differs"
        );
        assert_eq!(
            compare_section(&data, xml.replace("left=\"25\"", "left=\"26\"").as_bytes())
                .unwrap_err(),
            "HWP and HWPX picture placement differs"
        );
    }
}
