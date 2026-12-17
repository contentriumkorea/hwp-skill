//! Short, non-executable paragraph controls with a single wire anchor.
//! Reject unknown variants rather than silently applying a default shape.
use quick_xml::escape::escape;
use std::fmt::Write;

pub(crate) const CODES: [&str; 5] = [
    "0x74637073",
    "0x74647574",
    "0x6964786D",
    "0x626F6B6D",
    "0x61746E6F",
];

pub(crate) fn supported(b: &[u8]) -> bool {
    matches!(
        b.get(..4),
        Some(b"spct" | b"tudt" | b"mxdi" | b"mkob" | b"onta")
    )
}

fn u16_at(p: &[u8], i: usize) -> Result<u16, String> {
    let s = p.get(i..i + 2).ok_or("Missing inline control value")?;
    Ok(u16::from_le_bytes([s[0], s[1]]))
}

fn u32_at(p: &[u8], i: usize) -> Result<u32, String> {
    let s = p.get(i..i + 4).ok_or("Truncated inline control value")?;
    Ok(u32::from_le_bytes(s.try_into().unwrap()))
}

fn text(p: &[u8]) -> Result<String, String> {
    if p.len() > 2048 || p.len() % 2 != 0 {
        return Err("Invalid inline text length".into());
    }
    let it = p.chunks_exact(2).map(|b| u16::from_le_bytes([b[0], b[1]]));
    let s = char::decode_utf16(it)
        .collect::<Result<String, _>>()
        .map_err(|_| "Invalid inline text encoding")?;
    if s.chars()
        .any(|c| c.is_control() || matches!(c, '\u{fffe}' | '\u{ffff}'))
    {
        return Err("Unexpected special character in inline control".into());
    }
    Ok(s)
}

fn counted(p: &[u8], i: &mut usize) -> Result<String, String> {
    let len = usize::from(u16_at(p, *i)?);
    let end = *i + 2 + 2 * len;
    let s = text(p.get(*i + 2..end).ok_or("Truncated inline text")?)?;
    *i = end;
    Ok(s)
}

const SHAPES: [(&str, u16); 14] = [
    ("CHAR", 0x3000),
    ("SHAPE_CIRCLE", 0x25ef),
    ("SHAPE_REVERSAL_CIRCLE", 0x25cf),
    ("SHAPE_RECTANGLE", 0x25a1),
    ("SHAPE_REVERSAL_RECTANGLE", 0x25a0),
    ("SHAPE_TRIANGLE", 0x25b3),
    ("SHAPE_REVERSAL_TIRANGLE", 0x25b2),
    ("SHAPE_LIGHT", 0x263c),
    ("SHAPE_RHOMBUS", 0x25c7),
    ("SHAPE_REVERSAL_RHOMBUS", 0x25c6),
    ("SHAPE_ROUNDED_RECTANGLE", 0x25a2),
    ("SHAPE_EMPTY_CIRCULATE_TRIANGLE", 0x2672),
    ("SHAPE_THIN_CIRCULATE_TRIANGLE", 0x267a),
    ("SHAPE_THICK_CIRCULATE_TRIANGLE", 0x267b),
];

fn compose(p: &[u8]) -> Result<String, String> {
    if !(52..=70).contains(&p.len()) || p.len() % 2 != 0 {
        return Err("Unsupported compose length".into());
    }
    let tail = p.len() - 44;
    let &(circle, glyph) = SHAPES
        .get(p[tail] as usize)
        .ok_or("Unknown compose shape")?;
    let size = p[tail + 1] as i8;
    let kind = match p[tail + 2] {
        0 => "SPREAD",
        1 => "OVERLAP",
        _ => return Err("Invalid compose mode".into()),
    };
    let n = usize::from(u16_at(p, 4)?);
    if n == 0 || n > 10 || tail != 6 + n * 2 || p[tail + 3] != 10 || !(-100..=100).contains(&size) {
        return Err("Unverified compose properties".into());
    }
    // The count includes a decorative character in the unpacked form.
    // Older documents can instead contain 2 supplementary PUA characters
    // occupying four UTF-16 words, without that leading decoration.
    let first = u16_at(p, 6)?;
    let start = if first == glyph {
        8
    } else if (n == 2 && circle == "CHAR" && kind == "OVERLAP")
        || ((n == 4 || n == 5)
            && first == 0xdb80
            && u16_at(p, 10)? == 0xdb80
            && (n == 4 || u16_at(p, 14)? == 32))
    {
        6
    } else {
        return Err("Ambiguous compose prefix".into());
    };
    let value = text(&p[start..tail])?;
    if value.is_empty() {
        return Err("Empty compose content".into());
    }
    let mut s = format!(
        r#"<hp:compose circleType="{circle}" charSz="{size}" composeType="{kind}" charPrCnt="10" composeText="{}">"#,
        escape(&value)
    );
    for i in 0..10 {
        let id = u32_at(p, tail + 4 + i * 4)?;
        if id != u32::MAX && id > 65535 {
            return Err("Invalid compose font reference".into());
        }
        write!(s, r#"<hp:charPr prIDRef="{id}"/>"#).unwrap();
    }
    s.push_str("</hp:compose>");
    Ok(s)
}

fn index_or_annotation(p: &[u8]) -> Result<String, String> {
    let mut at = 4;
    let a = counted(p, &mut at)?;
    let b = counted(p, &mut at)?;
    if a.is_empty() {
        return Err("Inline control has no primary text".into());
    }
    if p.starts_with(b"mxdi") {
        if p.len() != at + 4 || !matches!(u32_at(p, at)?, 0 | u32::MAX) {
            return Err("Unknown index mark options".into());
        }
        let second = if b.is_empty() {
            String::new()
        } else {
            format!("<hp:secondKey>{}</hp:secondKey>", escape(&b))
        };
        return Ok(format!(
            "<hp:ctrl><hp:indexmark><hp:firstKey>{}</hp:firstKey>{second}</hp:indexmark></hp:ctrl>",
            escape(&a)
        ));
    }
    if p.len() != at + 20 || b.is_empty() || u32_at(p, at + 12)? != 0 {
        return Err("Invalid annotation tail".into());
    }
    let pos = match u32_at(p, at)? {
        0 => "TOP",
        1 => "BOTTOM",
        _ => return Err("Invalid annotation position".into()),
    };
    let ratio = u32_at(p, at + 4)?;
    let option = u32_at(p, at + 8)?;
    let align = match u32_at(p, at + 16)? {
        1 => "LEFT",
        2 => "RIGHT",
        3 => "CENTER",
        _ => return Err("Unknown annotation alignment".into()),
    };
    if ratio > 100 || !matches!(option, 0 | 4) {
        return Err("Unknown annotation scale or option".into());
    }
    Ok(format!(
        r#"<hp:dutmal posType="{pos}" szRatio="{ratio}" option="{option}" styleIDRef="0" align="{align}"><hp:mainText>{}</hp:mainText><hp:subText>{}</hp:subText></hp:dutmal>"#,
        escape(&a),
        escape(&b)
    ))
}

pub(crate) fn render(p: &[u8], data: Option<&[u8]>) -> Result<(u16, String), String> {
    if !p.starts_with(b"mkob") && data.is_some() {
        return Err("Unexpected inline metadata".into());
    }
    match p.get(..4) {
        Some(b"spct") => Ok((23, compose(p)?)),
        Some(b"mxdi") => Ok((22, index_or_annotation(p)?)),
        Some(b"tudt") => Ok((23, index_or_annotation(p)?)),
        Some(b"mkob") if p.len() == 4 => {
            let v = data.ok_or("Missing bookmark name")?;
            if !v.starts_with(&[0x1b,2,1,0,0,0,0,0x40,1,0]) { return Err("Unknown bookmark parameter".into()); }
            let mut at = 10;
            let name = counted(v, &mut at)?;
            if at != v.len() || name.trim().is_empty() || name.len() > 1024 {
                return Err("Invalid bookmark extent".into());
            }
            Ok((22, format!(r#"<hp:ctrl><hp:bookmark name="{}"/></hp:ctrl>"#,escape(&name))))
        }
        Some(b"onta") if p[4..] == [0,0,0,0,1,0,0,0,0,0,0,0] =>
            Ok((18, r#"<hp:ctrl><hp:autoNum num="1" numType="PAGE"><hp:autoNumFormat type="DIGIT" userChar="" prefixChar="" suffixChar="" supscript="0"/></hp:autoNum></hp:ctrl>"#.into())),
        _ => Err("Unknown inline control options".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_escaped_marks_and_rejects_extra_or_truncated_metadata() {
        let mut name = vec![0x1b, 2, 1, 0, 0, 0, 0, 0x40, 1, 0, 2, 0, b'"', 0, b'&', 0];
        assert!(render(b"mkob", Some(&name))
            .unwrap()
            .1
            .contains("&quot;&amp;"));
        assert!(render(b"mkob", None).is_err());
        name.push(0);
        assert!(render(b"mkob", Some(&name)).is_err());
        let mut mark = b"mxdi\x01\0A\0\x01\0<\0\0\0\0\0".to_vec();
        let (code, text) = render(&mark, None).unwrap();
        assert_eq!(code, 22);
        assert!(text.contains("<hp:secondKey>&lt;</hp:secondKey>"));
        assert!(render(&mark, Some(&name)).is_err());
        for n in 0..mark.len() {
            assert!(render(&mark[..n], None).is_err());
        }
        mark[12] = 5;
        assert!(render(&mark, None).is_err());
    }

    #[test]
    fn validates_compose_and_annotation_attributes() {
        let mut stamp = b"spct\x02\0\xef\x25A\0\x01\0\0\x0a".to_vec();
        stamp.extend([255; 40]);
        let (code, text) = render(&stamp, None).unwrap();
        assert_eq!(code, 23);
        assert!(text.contains("circleType=\"SHAPE_CIRCLE\""));
        assert!(text.contains("composeText=\"A\""));
        assert_eq!(text.matches("<hp:charPr ").count(), 10);
        stamp[13] = 9;
        assert!(render(&stamp, None).is_err());
        let mut note = b"tudt\x01\0A\0\x01\0B\0".to_vec();
        for value in [1u32, 50, 4, 0, 3] {
            note.extend(value.to_le_bytes());
        }
        let text = render(&note, None).unwrap().1;
        assert!(text.contains("posType=\"BOTTOM\""));
        assert!(text.contains("align=\"CENTER\""));
        note[16] = 101;
        assert!(render(&note, None).is_err());
    }
}
