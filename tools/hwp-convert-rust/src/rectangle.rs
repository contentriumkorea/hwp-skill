//! Standalone unrotated rectangles and simple text boxes. A box is not
//! a raster image: the inner paragraphs remain ordinary editable HWPX runs.
use crate::paragraph_audit::{id, leveled};
use quick_xml::{escape::escape, events::Event, Reader};
use std::fmt::Write;

pub(crate) struct Rectangle {
    owner: usize,
    before: usize,
    font: u32,
    xml: String,
}

fn u(data: &[u8], n: usize) -> u32 {
    u32::from_le_bytes(data[n..n + 4].try_into().unwrap())
}

fn word(data: &[u8], n: usize) -> u16 {
    u16::from_le_bytes([data[n], data[n + 1]])
}

fn plain(data: &[u8]) -> Result<String, String> {
    if data.len() > 262144 || data.len() % 2 != 0 {
        return Err("Invalid rectangle text length".into());
    }
    let words = data.chunks_exact(2).map(|x| word(x, 0));
    let s = char::decode_utf16(words)
        .collect::<Result<String, _>>()
        .map_err(|_| "Invalid rectangle text")?;
    if s.chars()
        .any(|ch| ch.is_control() || matches!(ch, '\u{fffe}' | '\u{ffff}'))
    {
        return Err("Unsupported special characters in box".into());
    }
    Ok(s)
}

fn marker_offset(text: &[u8]) -> Result<usize, String> {
    let text = text
        .strip_suffix(&[13, 0])
        .ok_or("Invalid rectangle anchor terminator")?;
    let text = text
        .strip_prefix(b"\x02\0dces\0\0\0\0\0\0\0\0\x02\0\x02\0dloc\0\0\0\0\0\0\0\0\x02\0")
        .unwrap_or(text);
    let marker = b"\x0b\0 osg\0\0\0\0\0\0\0\0\x0b\0";
    let at = text
        .chunks_exact(2)
        .position(|b| word(b, 0) == 11)
        .ok_or("Missing rectangle anchor")?
        * 2;
    if !text[at..].starts_with(marker) {
        return Err("Unexpected rectangle anchor".into());
    }
    plain(&text[..at])?;
    plain(&text[at + 16..])?;
    Ok(at / 2)
}

type Record<'a> = (u32, u32, &'a [u8]);

fn contents(rec: &[Record<'_>], width: u32) -> Result<String, String> {
    if rec.is_empty() {
        return Ok(String::new());
    }
    let (0x48, 3, meta) = rec[0] else {
        return Err("Missing text box list".into());
    };
    if !matches!(meta.len(), 33 | 45)
        || u(meta, 4) != 32
        || meta[8..16] != [27, 1, 27, 1, 27, 1, 27, 1]
        || u(meta, 16) != width
        || meta[20..32] != [0; 12]
        || !(meta[32..] == [0] || meta[32..] == [255, 27, 2, 1, 0, 0, 0, 0, 64, 1, 0, 0, 0])
    {
        return Err("Unsupported text box insets, name or alignment".into());
    }
    let count = u(meta, 0) as usize;
    if !(1..=64).contains(&count) || rec.len() != 1 + 4 * count {
        return Err("Unverified text box paragraph count".into());
    }
    let mut s = format!(
        r#"<hp:drawText lastWidth="{width}" name="" editable="0"><hp:subList id="" textDirection="HORIZONTAL" lineWrap="BREAK" vertAlign="CENTER" linkListIDRef="0" linkListNextIDRef="0" textWidth="0" textHeight="0" hasTextRef="0" hasNumRef="0">"#
    );
    for (i, chunk) in rec[1..].chunks_exact(4).enumerate() {
        let &[(0x42, 3, p), (0x43, 4, body), (0x44, 4, runs), (0x45, 4, lines)] = chunk else {
            return Err("Unsupported text box children".into());
        };
        if p.len() != 24
            || body.len() < 2
            || runs.len() != 8
            || u(runs, 0) != 0
            || u(runs, 4) > 65535
            || !body.ends_with(&[13, 0])
            || (u(p, 0) & 0x7fffffff) as usize != body.len() / 2
            || (u(p, 0) >> 31 != 0) != (i + 1 == count)
            || u(p, 4) != 0
            || p[11] != 0
            || u(p, 12) != 1
            || lines.len() != 36 * usize::from(word(p, 16))
            || lines.is_empty()
            || word(p, 22) != 0
        {
            return Err("Unverified text box paragraph style or extent".into());
        }
        let inner = plain(&body[..body.len() - 2])?;
        let (pid, para, style, font) = (u(p, 18), word(p, 8), p[10], u(runs, 4));
        write!(s,r#"<hp:p id="{pid}" paraPrIDRef="{para}" styleIDRef="{style}" pageBreak="0" columnBreak="0" merged="0"><hp:run charPrIDRef="{font}"><hp:t>{}</hp:t></hp:run></hp:p>"#,escape(&inner)).unwrap();
        if s.len() > 2 * 1024 * 1024 {
            return Err("Text box content too large".into());
        }
    }
    s.push_str(r#"</hp:subList><hp:textMargin left="283" right="283" top="283" bottom="283"/></hp:drawText>"#);
    Ok(s)
}

fn matrix_text(c: &[u8], ow: u32, oh: u32, w: u32, h: u32) -> Result<String, String> {
    let identity = [1f64, 0., 0., 0., 1., 0.];
    let mut expected = [
        identity,
        [w as f64 / ow as f64, 0., 0., 0., h as f64 / oh as f64, 0.],
        identity,
    ];
    let read = |i: usize| f64::from_le_bytes(c[52 + i * 8..60 + i * 8].try_into().unwrap());
    if read(5) != 0.0 {
        expected[0][5] = h as f64 - oh as f64;
        expected[1][5] = -expected[0][5];
    }
    let mut xml = String::from("<hp:renderingInfo>");
    for (m, name) in ["transMatrix", "scaMatrix", "rotMatrix"].iter().enumerate() {
        write!(xml, "<hc:{name}").unwrap();
        for i in 0..6 {
            let val = read(6 * m + i);
            if !val.is_finite() || (val - expected[m][i]).abs() > 1e-7 || val.abs() > 1_000_000. {
                return Err("Unverified rectangle transform".into());
            }
            let num = if val.fract() == 0. {
                (val as i64).to_string()
            } else {
                format!("{:.6}", val as f32)
            };
            write!(xml, " e{}=\"{}\"", i + 1, num).unwrap();
        }
        xml.push_str("/>");
    }
    xml.push_str("</hp:renderingInfo>");
    Ok(xml)
}

fn shape(header: &[u8], c: &[u8], corners: &[u8], nested: &[Record<'_>]) -> Result<String, String> {
    render_shape(header, c, corners, nested, false)
}

pub(crate) fn manuscript_frame(header: &[u8], c: &[u8], corners: &[u8]) -> Result<String, String> {
    if header.len() != 48
        || !header.starts_with(b" osg")
        || u(header, 4) != 0x146a4210
        || c.len() != 239
        || u(c, 36) != 0x10000
        || u(c, 204) != 0xd1000041
        || c[209..233] != [0; 24]
        || word(c, 237) != 0
        || corners.len() != 33
        || corners[0] > 50
        || u(c, 196) > 0x00ff_ffff
        || u(c, 12) != 0
    {
        return Err("Unverified manuscript frame".into());
    }
    render_shape(header, c, corners, &[], true)
}

fn render_shape(
    header: &[u8],
    c: &[u8],
    corners: &[u8],
    nested: &[Record<'_>],
    frame: bool,
) -> Result<String, String> {
    if !matches!(header.len(), 48 | 60)
        || header[28..36] != [0; 8]
        || u(header, 40) != 0
        || !matches!(c.len(), 239 | 252)
        || !c.starts_with(b"cer$cer$")
        || u(c, 8) != 0
        || u(c, 16) != 65536
        || word(c, 40) != 0
        || word(c, 50) != 1
        || (!frame && u(c, 196) != 0)
        || u(c, 200) != 33
        || c[208] != 0
        || corners.len() != 33
        || (!frame && corners[0] != 0)
    {
        return Err("Unsupported rectangle encoding or stroke".into());
    }
    let (w, h, ow, oh) = (u(header, 16), u(header, 20), u(c, 20), u(c, 24));
    let (id, z, x, y) = (
        u(header, 36),
        u(header, 24) as i32,
        u(header, 12) as i32,
        u(header, 8) as i32,
    );
    if [w, h, ow, oh].iter().any(|v| !(1..=1_000_000).contains(v))
        || u(c, 28) != w - u32::from(frame)
        || u(c, 32) != h - u32::from(frame)
        || u(c, 42) != w / 2
        || u(c, 46) != h / 2
        || id == 0
        || z < 0
        || [0, 0, ow, 0, ow, oh, 0, oh]
            .iter()
            .enumerate()
            .any(|(i, &v)| u(corners, 1 + 4 * i) != v)
    {
        return Err("Invalid rectangle extent, identity or vertices".into());
    }
    let oy = u(c, 12) as i32;
    let translate = f64::from_le_bytes(c[92..100].try_into().unwrap());
    if translate != oy as f64 {
        return Err("Unverified shape offset".into());
    }
    let inner = contents(nested, w)?;
    let flags = u(c, 36);
    let has_text = !inner.is_empty();
    let (inst, fill, shadow, alpha) = if frame {
        (u(c, 233), "", "#000000", 0)
    } else if c.len() == 252
        && u(c, 204) == 0xd1000041
        && c[209..246]
            == [
                1, 0, 0, 0, 255, 255, 255, 0, 0, 0, 0, 0, 255, 255, 255, 255, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 178, 178, 178, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            ]
        && c[250] == 0
        && matches!(c[251], 0 | 178)
        && flags == (0x80000 | (u32::from(has_text) << 24))
    {
        (
            u(c, 246),
            r##"<hc:fillBrush><hc:winBrush faceColor="#FFFFFF" hatchColor="#000000" alpha="0"/></hc:fillBrush>"##,
            "#B2B2B2",
            c[251],
        )
    } else if c.len() == 239
        && u(c, 204) == 0xd1020041
        && c[209..233] == [0; 24]
        && word(c, 237) == 0
        && has_text
        && matches!(flags, 0x1000000 | 0x1010000)
    {
        (u(c, 233), "", "#000000", 0)
    } else {
        return Err("Unverified rectangle fill or stroke flags".into());
    };
    if inst == 0 || id == inst {
        return Err("Invalid rectangle instance ID".into());
    }
    let (inline, wrap, vref, href, overlap) = match u(header, 4) {
        0x146a4210 if frame => (0, "IN_FRONT_OF_TEXT", "PARA", "COLUMN", 1),
        0x046a4000 if c.len() == 252 => (0, "IN_FRONT_OF_TEXT", "PAPER", "PAPER", 1),
        0x040a4110 if c.len() == 252 && has_text => (0, "SQUARE", "PARA", "PAGE", 1),
        0x146a0311 | 0x046a0311 if c.len() == 239 && x == 0 && y == 0 => {
            (1, "IN_FRONT_OF_TEXT", "PARA", "PARA", 0)
        }
        _ => return Err("Unsupported rectangle placement".into()),
    };
    let description = match (word(header, 44), header.len()) {
        (0, 48) if word(header, 46) == 0 => String::new(),
        (7, 60) => format!(
            "<hp:shapeComment>{}</hp:shapeComment>",
            escape(plain(&header[46..])?)
        ),
        _ => return Err("Invalid rectangle description".into()),
    };
    let tail = if c.len() == 239 && !frame {
        "SPEAR"
    } else {
        "NORMAL"
    };
    let ratio = corners[0];
    let color = format!("#{:02X}{:02X}{:02X}", c[196], c[197], c[198]);
    let (cw, ch) = (
        if ow == u(c, 28) { 0 } else { u(c, 28) },
        if oh == u(c, 32) { 0 } else { u(c, 32) },
    );
    let (cx, cy, rotate) = (w / 2, h / 2, (flags >> 19) & 1);
    let matrix = matrix_text(c, ow, oh, w, h)?;
    let mut xml = format!(
        r#"<hp:rect id="{id}" zOrder="{z}" numberingType="PICTURE" textWrap="{wrap}" textFlow="BOTH_SIDES" lock="0" dropcapstyle="None" href="" groupLevel="0" instid="{inst}" ratio="{ratio}">"#
    );
    write!(xml,r#"<hp:offset x="0" y="{oy}"/><hp:orgSz width="{ow}" height="{oh}"/><hp:curSz width="{cw}" height="{ch}"/><hp:flip horizontal="0" vertical="0"/><hp:rotationInfo angle="0" centerX="{cx}" centerY="{cy}" rotateimage="{rotate}"/>{matrix}"#).unwrap();
    write!(xml,r##"<hp:lineShape color="{color}" width="33" style="SOLID" endCap="FLAT" headStyle="NORMAL" tailStyle="{tail}" headfill="1" tailfill="1" headSz="MEDIUM_MEDIUM" tailSz="MEDIUM_MEDIUM" outlineStyle="NORMAL" alpha="0"/>{fill}<hp:shadow type="NONE" color="{shadow}" offsetX="0" offsetY="0" alpha="{alpha}"/>{inner}"##).unwrap();
    write!(xml,r#"<hc:pt0 x="0" y="0"/><hc:pt1 x="{ow}" y="0"/><hc:pt2 x="{ow}" y="{oh}"/><hc:pt3 x="0" y="{oh}"/><hp:sz width="{w}" widthRelTo="ABSOLUTE" height="{h}" heightRelTo="ABSOLUTE" protect="0"/>"#).unwrap();
    write!(xml,r#"<hp:pos treatAsChar="{inline}" affectLSpacing="0" flowWithText="0" allowOverlap="{overlap}" holdAnchorAndSO="0" vertRelTo="{vref}" horzRelTo="{href}" vertAlign="TOP" horzAlign="LEFT" vertOffset="{y}" horzOffset="{x}"/><hp:outMargin left="0" right="0" top="0" bottom="0"/>{description}</hp:rect>"#).unwrap();
    Ok(xml)
}

pub(crate) fn source(data: &[u8]) -> Result<Option<Rectangle>, String> {
    let rec = leveled(data)?;
    if !rec.iter().any(|(t, _, _)| *t == 0x4f) {
        return Ok(None);
    }
    let markers = rec
        .iter()
        .filter(|r| r.0 == 0x43)
        .map(|r| r.2.chunks_exact(2).filter(|b| word(b, 0) == 11).count())
        .sum::<usize>();
    // The native 8-word extended control repeats its code at both ends.
    if markers != 2 {
        return Err("Rectangle anchor count differs".into());
    }
    // One top-level graphic in this section, no other shape, image or
    // field controls. Additional paragraphs are checked in document order.
    let mut owner = None;
    let mut position = None;
    let mut text = None;
    let mut font = None;
    let mut rectangle = None;
    for (i, &(tag, level, b)) in rec.iter().enumerate() {
        match tag {
            0x42 => {
                owner = Some(owner.map_or(0, |n: usize| n + 1));
                text = None;
                font = None;
            }
            0x43 if level == 1 => {
                if text.is_some() {
                    return Err("Duplicate rectangle paragraph text".into());
                }
                text = Some(b);
            }
            0x44 if level == 1 => {
                if b.len() == 8 && u(b, 0) == 0 {
                    font = Some(u(b, 4));
                }
            }
            0x47 if b.starts_with(b" osg") => {
                if level != 1 || position.is_some() {
                    return Err("Mixed or nested HWP rectangles".into());
                }
                let Some(&(0x4c, 2, c)) = rec.get(i + 1) else {
                    return Err("Missing rectangle shape".into());
                };
                let before = marker_offset(text.ok_or("Missing rectangle paragraph")?)?;
                if i + 2 >= rec.len() {
                    return Err("Truncated HWP rectangle".into());
                }
                let end = rec[i + 2..]
                    .iter()
                    .position(|r| r.0 == 0x4f)
                    .ok_or("Missing rectangle vertices")?
                    + i
                    + 2;
                if rec[end].1 != 3 {
                    return Err("Invalid rectangle level".into());
                }
                let xml = shape(b, c, rec[end].2, &rec[i + 2..end])?;
                position = Some((i, end));
                rectangle = Some(Rectangle {
                    owner: owner.ok_or("Missing rectangle owner")?,
                    before,
                    font: font.ok_or("Unsupported rectangle anchor style")?,
                    xml,
                });
            }
            0x47 if b.starts_with(b"dloc") || b.starts_with(b"dces") => {}
            0x4c if position.is_some_and(|(start, _)| i == start + 1) => {}
            0x48 if position.is_some_and(|(start, end)| i == start + 2 && i < end) => {}
            0x4f if position.is_some_and(|(_, end)| i == end) => {}
            0x47 | 0x48 | 0x4c..=0x55 => return Err("Unverified mixed rectangle section".into()),
            _ => {}
        }
    }
    rectangle
        .map(Some)
        .ok_or_else(|| "Missing HWP rectangle control".into())
}

// Replace only the provisional rectangle generated by the importer. No
// source XML or active content is copied from it. Verify its owner, character
// offset and run style again when reading the final section.
pub(crate) fn process(xml: &[u8], r: &Rectangle, repair: bool) -> Result<Vec<u8>, String> {
    let mut reader = Reader::from_reader(xml);
    let mut depth = 0usize;
    let mut para = 0usize;
    let mut font = None;
    let mut offset = 0usize;
    let mut literal = false;
    let mut start = None;
    let mut range = None;
    loop {
        let before = reader.buffer_position() as usize;
        let event = reader.read_event().map_err(|_| "Malformed rectangle XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                let local = e.local_name();
                let name = local.as_ref();
                if matches!(
                    name,
                    "pic"
                        | "tbl"
                        | "line"
                        | "ellipse"
                        | "container"
                        | "polygon"
                        | "textart"
                        | "arc"
                        | "curve"
                        | "equation"
                        | "fieldBegin"
                        | "fieldEnd"
                ) {
                    return Err("Unexpected graphic or field in rectangle section".into());
                }
                if name == "rect" {
                    if empty
                        || depth != 3
                        || start.is_some()
                        || range.is_some()
                        || para != r.owner + 1
                        || offset != r.before
                        || font != Some(r.font)
                    {
                        return Err("Moved, duplicated or restyled HWPX rectangle".into());
                    }
                    start = Some(before);
                } else if start.is_none() {
                    if name == "p" {
                        para += 1;
                        offset = 0;
                        font = None;
                    }
                    if name == "run" && depth == 2 {
                        font = Some(id(e, "charPrIDRef")?);
                    }
                    if name == "t" && depth == 3 {
                        literal = !empty;
                    }
                    if literal && depth > 3 && para == r.owner + 1 {
                        return Err("Unsupported rectangle text anchor".into());
                    }
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::Text(t) if literal => {
                let raw = t.xml_content(quick_xml::XmlVersion::Explicit1_0);
                let text =
                    quick_xml::escape::unescape(&raw).map_err(|_| "Invalid rectangle entity")?;
                offset += text.encode_utf16().count();
            }
            Event::GeneralRef(e) if literal => {
                offset += e
                    .resolve_char_ref()
                    .map_err(|_| "Invalid rectangle text reference")?
                    .map_or(1, char::len_utf16);
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid rectangle nesting")?;
                if e.local_name().as_ref() == "t" {
                    literal = false;
                }
                if e.local_name().as_ref() == "rect" {
                    if depth != 3 {
                        return Err("Unexpected rectangle closure".into());
                    }
                    range = Some((
                        start.take().ok_or("Unmatched rectangle end")?,
                        reader.buffer_position() as usize,
                    ));
                }
            }
            Event::DocType(_) | Event::CData(_) => return Err("Unexpected rectangle markup".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    let (a, b) = range.ok_or("Missing converted rectangle")?;
    if depth != 0 || start.is_some() {
        return Err("Incomplete rectangle section".into());
    }
    if !repair {
        if &xml[a..b] != r.xml.as_bytes() {
            return Err("Rectangle properties differ".into());
        }
        return Ok(Vec::new());
    }
    let mut out = Vec::with_capacity(xml.len() - (b - a) + r.xml.len());
    out.extend_from_slice(&xml[..a]);
    out.extend_from_slice(r.xml.as_bytes());
    out.extend_from_slice(&xml[b..]);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn put(slice: &mut [u8], at: usize, value: u32) {
        slice[at..at + 4].copy_from_slice(&value.to_le_bytes());
    }

    #[test]
    fn check_rectangle_geometry_anchor_and_post_write_identity() {
        let mut head = [0u8; 48];
        for (at, value) in [(4, 0x046a4000), (16, 1000), (20, 600), (36, 11)] {
            put(&mut head, at, value);
        }
        let mut shape_data = [0u8; 252];
        shape_data[..8].copy_from_slice(b"cer$cer$");
        for (at, value) in [
            (16, 65536),
            (20, 1000),
            (24, 600),
            (28, 1000),
            (32, 600),
            (36, 0x80000),
            (42, 500),
            (46, 300),
            (200, 33),
            (204, 0xd1000041),
            (209, 1),
            (213, 0xffffff),
            (221, u32::MAX),
            (234, 0xb2b2b2),
            (246, 12),
        ] {
            put(&mut shape_data, at, value);
        }
        shape_data[50] = 1;
        for at in [52, 84, 100, 132, 148, 180] {
            shape_data[at..at + 8].copy_from_slice(&1.0_f64.to_le_bytes());
        }
        let mut points = [0u8; 33];
        for (at, value) in [(9, 1000), (17, 1000), (21, 600), (29, 600)] {
            put(&mut points, at, value);
        }
        let xml = shape(&head, &shape_data, &points, &[]).unwrap();
        assert!(xml.contains(r#"<hc:pt2 x="1000" y="600"/>"#));
        let mut rect = Rectangle {
            owner: 0,
            before: 2,
            font: 7,
            xml,
        };
        let source=br#"<hs:sec><hp:p><hp:run charPrIDRef="7"><hp:t>ab</hp:t><hp:rect></hp:rect></hp:run></hp:p></hs:sec>"#;
        let fixed = process(source, &rect, true).unwrap();
        process(&fixed, &rect, false).unwrap();
        let changed = String::from_utf8(fixed)
            .unwrap()
            .replace("width=\"33\"", "width=\"34\"");
        assert!(process(changed.as_bytes(), &rect, false).is_err());
        rect.before = 0;
        assert!(process(source, &rect, true).is_err());
        rect.before = 2;
        rect.font = 8;
        assert!(process(source, &rect, true).is_err());
        let mut rotated = shape_data;
        rotated[40] = 1;
        assert!(shape(&head, &rotated, &points, &[]).is_err());
        let mut skewed = shape_data;
        skewed[60..68].copy_from_slice(&0.2_f64.to_le_bytes());
        assert!(shape(&head, &skewed, &points, &[]).is_err());
        points[9] = 0;
        assert!(shape(&head, &shape_data, &points, &[]).is_err());
        assert!(shape(&head, &shape_data[..239], &points, &[]).is_err());
    }
}
