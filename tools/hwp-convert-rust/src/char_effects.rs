//! Restore visual character properties missing from the shared style model.
//! Only repair known encoder defaults. Verify every result by parsing it again.
use crate::paragraph_audit::{attribute, id, records};
use crate::table_placement_patch::rewrite;
use quick_xml::{events::Event, Reader};

#[derive(Clone, Copy)]
struct Effect {
    flags: u32,
    offsets: [i8; 2],
    color: [u8; 3],
    legacy_border: bool,
}

const OUTLINE: [&str; 7] = [
    "NONE",
    "SOLID",
    "DOT",
    "THICK",
    "DASH",
    "DASH_DOT",
    "DASH_DOT_DOT",
];
const SHADOW: [&str; 3] = ["NONE", "DROP", "CONTINUOUS"];

fn source(info: &[u8]) -> Result<Vec<Effect>, String> {
    let all = records(info)?;
    let mut fills = all.iter().filter(|(t, _)| *t == 0x14);
    let one_empty_fill = if let Some((_, f)) = fills.next() {
        fills.next().is_none()
            && f.len() == 53
            && f[..2] == [0, 0]
            && [2, 8, 14, 20].iter().all(|&p| f[p] == 0)
            && f[32..36] == [1, 0, 0, 0]
            && f[36..40] == [255; 4]
            && f[44..48] == [255; 4]
            && f[48..] == [0; 5]
    } else {
        false
    };
    let mut effects = Vec::new();
    for (t, p) in all {
        if t != 0x15 {
            continue;
        }
        if p.len() < 68 {
            return Err("Truncated source character effects".into());
        }
        let flags = u32::from_le_bytes(p[46..50].try_into().unwrap());
        let shadow = (flags >> 11) & 3;
        if (flags >> 8) & 7 == 7
            || shadow == 3
            || (shadow != 0 && p[67] != 0)
            || ((flags >> 21) & 15) > 1
        {
            return Err("Unverified character effect".into());
        }
        let legacy_border = one_empty_fill && p.get(68..70) == Some(&[0, 0]);
        effects.push(Effect {
            flags,
            legacy_border,
            offsets: [p[50] as i8, p[51] as i8],
            color: [p[64], p[65], p[66]],
        });
    }
    Ok(effects)
}

pub(crate) fn needs_patch(info: &[u8]) -> Result<bool, String> {
    Ok(source(info)?.iter().any(|s| {
        let f = s.flags;
        s.legacy_border || f & 0x1f00 != 0 || (f >> 4) & 15 >= 10 || (f >> 26) & 15 >= 10
    }))
}

pub(crate) fn process(info: &[u8], xml: &[u8], repair: bool) -> Result<Vec<u8>, String> {
    let styles = source(info)?;
    let mut reader = Reader::from_reader(xml);
    let mut edits = Vec::new();
    let mut depth = 0usize;
    let mut next = 0usize;
    let mut current = None;
    let mut seen = 0u8;
    loop {
        let at = reader.buffer_position() as usize;
        let event = reader
            .read_event()
            .map_err(|_| "Invalid character effect XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                let name = e.local_name();
                let mut replace = Vec::new();
                if name.as_ref() == "charPr" {
                    if empty || current.is_some() || id(e, "id")? as usize != next {
                        return Err("Ambiguous HWPX character property ID".into());
                    }
                    let s = *styles.get(next).ok_or("Extra HWPX character property")?;
                    let mark = if s.flags & 0x200000 != 0 {
                        "DOT_ABOVE"
                    } else {
                        "NONE"
                    };
                    if attribute(e, "symMark")? != mark {
                        return Err("HWPX character emphasis differs".into());
                    }
                    if s.legacy_border {
                        let actual = id(e, "borderFillIDRef")?;
                        if repair && actual == 2 {
                            replace.push(("borderFillIDRef", "1".to_owned()));
                        } else if actual != 1 {
                            return Err("Bad empty character border reference".into());
                        }
                    }
                    current = Some((s, depth));
                    seen = 0;
                    next += 1;
                } else if let Some((s, parent)) = current {
                    if depth == parent + 1 {
                        let bit = match name.as_ref() {
                            "outline" => 1,
                            "shadow" => 2,
                            "underline" => 4,
                            "strikeout" => 8,
                            _ => 0,
                        };
                        if bit != 0 && (!empty || seen & bit != 0) {
                            return Err("Ambiguous character decoration".into());
                        }
                        seen |= bit;
                        match name.as_ref() {
                            "outline" => {
                                let want = OUTLINE[((s.flags >> 8) & 7) as usize];
                                let actual = attribute(e, "type")?;
                                if want != actual {
                                    if !repair || actual != "SOLID" || want == "NONE" {
                                        return Err("Character outline differs".into());
                                    }
                                    replace.push(("type", want.to_owned()));
                                }
                            }
                            "shadow" => {
                                let want = SHADOW[((s.flags >> 11) & 3) as usize];
                                let actual = attribute(e, "type")?;
                                if want == "NONE" {
                                    if actual != want {
                                        return Err("Unexpected character shadow".into());
                                    }
                                } else {
                                    let [r, g, b] = s.color;
                                    let values = [
                                        ("type", want.to_owned(), "DROP"),
                                        ("color", format!("#{r:02X}{g:02X}{b:02X}"), "#B2B2B2"),
                                        ("offsetX", s.offsets[0].to_string(), "10"),
                                        ("offsetY", s.offsets[1].to_string(), "10"),
                                    ];
                                    for (key, v, default) in values {
                                        let value = attribute(e, key)?;
                                        if value != v {
                                            if !repair || value != default {
                                                return Err(format!(
                                                    "Character shadow {key} differs"
                                                ));
                                            }
                                            replace.push((key, v));
                                        }
                                    }
                                }
                            }
                            "underline" | "strikeout" => {
                                let strike = name.as_ref() == "strikeout";
                                let enabled = if strike {
                                    (s.flags >> 18) & 7 == 1
                                } else {
                                    (s.flags >> 2) & 3 != 0 && attribute(e, "type")? != "NONE"
                                };
                                let code = if strike {
                                    (s.flags >> 26) & 15
                                } else {
                                    (s.flags >> 4) & 15
                                };
                                if enabled && code >= 10 {
                                    let actual = attribute(e, "shape")?;
                                    let want = [
                                        "SLIM_THICK_SLIM",
                                        "WAVE",
                                        "DOUBLEWAVE",
                                        "THICK3D",
                                        "THICKREV3D",
                                        "3D",
                                    ][(code - 10) as usize];
                                    if actual != want {
                                        if !repair
                                            || !((code == 10 && actual == "THICK_SLIM_THICK")
                                                || (code >= 12 && actual == "SOLID"))
                                        {
                                            return Err("HWPX decoration shape differs".into());
                                        }
                                        replace.push(("shape", want.to_owned()));
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                }
                if !replace.is_empty() {
                    edits.push((
                        at,
                        reader.buffer_position() as usize,
                        rewrite(e, &replace, empty)?,
                    ));
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth
                    .checked_sub(1)
                    .ok_or("Invalid character effect nesting")?;
                if e.local_name().as_ref() == "charPr" {
                    if seen != 15 || current.take().map(|(_, d)| d) != Some(depth) {
                        return Err("Incomplete HWPX character effects".into());
                    }
                }
            }
            Event::DocType(_) => return Err("Unexpected DTD in HWPX styles".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || current.is_some() || next != styles.len() {
        return Err("HWPX character style count differs".into());
    }
    let mut out = Vec::new();
    if repair {
        let mut pos = 0;
        for (from, to, v) in edits {
            out.extend_from_slice(&xml[pos..from]);
            out.extend_from_slice(&v);
            pos = to;
        }
        out.extend_from_slice(&xml[pos..]);
        process(info, &out, false)?;
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn checks_signed_shadow_offsets_and_distinct_text_lines() {
        let mut info = (0x15u32 | (74 << 20)).to_le_bytes().to_vec();
        let mut shape = [0u8; 74];
        shape[46..50].copy_from_slice(&(0x3004_11a4u32).to_le_bytes());
        shape[50] = 255;
        shape[51] = 0;
        shape[64..67].copy_from_slice(&[0xab, 0xcd, 0xef]);
        info.extend_from_slice(&shape);
        let xml=br##"<charPr id="0" symMark="NONE"><outline type="SOLID"/><shadow type="DROP" color="#B2B2B2" offsetX="10" offsetY="10"/><underline type="BOTTOM" shape="THICK_SLIM_THICK"/><strikeout shape="SOLID"/></charPr>"##;
        let repaired = String::from_utf8(process(&info, xml, true).unwrap()).unwrap();
        for item in [
            "CONTINUOUS",
            "#ABCDEF",
            "offsetX=\"-1\"",
            "offsetY=\"0\"",
            "SLIM_THICK_SLIM",
            "DOUBLEWAVE",
            "SOLID",
        ] {
            assert!(repaired.contains(item));
            assert!(process(&info, repaired.replace(item, "changed").as_bytes(), false).is_err());
        }
        assert!(process(&info, xml, false).is_err());
    }
}
