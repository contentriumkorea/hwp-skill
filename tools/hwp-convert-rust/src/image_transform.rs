//! Compare supported HWP picture component dimensions and transform matrices.
use crate::paragraph_audit::{attribute, id};
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};

#[derive(Debug, PartialEq)]
struct Transform {
    id: u32,
    offset: [i32; 2],
    original: [i32; 2],
    current: [i32; 2],
    center: [i32; 2],
    matrix: [[f64; 6]; 3],
}

fn native(bytes: &[u8]) -> Result<Vec<Transform>, String> {
    let mut out = Vec::new();
    let mut active: Option<(u32, u32, bool)> = None;
    let mut at = 0usize;
    while at < bytes.len() {
        let read = |pos| -> Result<u32, String> {
            Ok(u32::from_le_bytes(
                bytes
                    .get(pos..pos + 4)
                    .ok_or("Truncated HWP transform record")?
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
            .ok_or("HWP transform record exceeds stream")?;
        let data = &bytes[at..end];
        if active.is_some_and(|(parent, _, _)| level <= parent) {
            if active.is_some_and(|(_, _, seen)| !seen) {
                return Err("Missing HWP picture transform".into());
            }
            active = None;
        }
        if tag == 0x47 && data.starts_with(b" osg") {
            if data.len() < 40 {
                return Err("Truncated HWP picture control".into());
            }
            let object = u32::from_le_bytes(data[36..40].try_into().unwrap());
            if object == 0 {
                return Err("Missing HWP picture ID".into());
            }
            active = Some((level, object, false));
        } else if tag == 0x4c {
            let (_, object, seen) = active.as_mut().ok_or("Orphaned HWP picture transform")?;
            if *seen || data.len() != 196 || &data[..8] != b"cip$cip$" {
                return Err("Unsupported HWP picture transform".into());
            }
            let i32at = |i| i32::from_le_bytes(data[i..i + 4].try_into().unwrap());
            if u32::from_le_bytes(data[16..20].try_into().unwrap()) != 65536
                || !matches!(
                    u32::from_le_bytes(data[36..40].try_into().unwrap()),
                    0x24080000 | 0x00080000
                )
                || i16::from_le_bytes(data[40..42].try_into().unwrap()) != 0
                || u16::from_le_bytes(data[50..52].try_into().unwrap()) != 1
            {
                return Err("Unsupported HWP picture transform variant".into());
            }
            let mut matrix = [[0f64; 6]; 3];
            for row in 0..3 {
                for col in 0..6 {
                    let i = 52 + 48 * row + 8 * col;
                    matrix[row][col] = f64::from_le_bytes(data[i..i + 8].try_into().unwrap());
                    if !matrix[row][col].is_finite() {
                        return Err("Invalid HWP picture transform number".into());
                    }
                }
            }
            out.push(Transform {
                id: *object,
                offset: [i32at(8), i32at(12)],
                original: [i32at(20), i32at(24)],
                current: [i32at(28), i32at(32)],
                center: [i32at(42), i32at(46)],
                matrix,
            });
            *seen = true;
        }
        at = end;
    }
    if active.is_some_and(|(_, _, seen)| !seen) {
        return Err("Missing HWP picture transform".into());
    }
    Ok(out)
}

fn integer(e: &BytesStart<'_>, name: &str) -> Result<i32, String> {
    let value: i64 = attribute(e, name)?
        .parse()
        .map_err(|_| "Invalid HWPX picture transform integer")?;
    if let Ok(v) = i32::try_from(value) {
        return Ok(v);
    }
    let unsigned = u32::try_from(value).map_err(|_| "Invalid HWPX picture transform integer")?;
    Ok(unsigned as i32)
}
fn matrix(e: &BytesStart<'_>) -> Result<[f64; 6], String> {
    let mut result = [0f64; 6];
    for i in 0..6 {
        result[i] = attribute(e, &format!("e{}", i + 1))?
            .parse()
            .map_err(|_| "Invalid HWPX picture transform number")?;
        if !result[i].is_finite() {
            return Err("Invalid HWPX picture transform number".into());
        }
    }
    Ok(result)
}
struct Draft {
    id: u32,
    depth: usize,
    offset: Option<[i32; 2]>,
    original: Option<[i32; 2]>,
    current: Option<[i32; 2]>,
    center: Option<[i32; 2]>,
    flip: bool,
    render: Option<usize>,
    matrix: [Option<[f64; 6]>; 3],
}
fn hwpx(bytes: &[u8]) -> Result<Vec<Transform>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut out = Vec::new();
    let mut current: Option<Draft> = None;
    let mut depth = 0usize;
    loop {
        let event = reader
            .read_event()
            .map_err(|_| "Invalid HWPX transform XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                let name = e.local_name();
                if name.as_ref() == "pic" {
                    if empty || current.is_some() {
                        return Err("Invalid HWPX picture transform nesting".into());
                    }
                    current = Some(Draft {
                        id: id(e, "id")?,
                        depth,
                        offset: None,
                        original: None,
                        current: None,
                        center: None,
                        flip: false,
                        render: None,
                        matrix: [None; 3],
                    });
                } else if let Some(p) = current.as_mut() {
                    if depth == p.depth + 1 {
                        match name.as_ref() {
                            "offset" => {
                                if p.offset
                                    .replace([integer(e, "x")?, integer(e, "y")?])
                                    .is_some()
                                {
                                    return Err("Duplicate HWPX picture offset".into());
                                }
                            }
                            "orgSz" => {
                                if p.original
                                    .replace([integer(e, "width")?, integer(e, "height")?])
                                    .is_some()
                                {
                                    return Err("Duplicate HWPX original size".into());
                                }
                            }
                            "curSz" => {
                                if p.current
                                    .replace([integer(e, "width")?, integer(e, "height")?])
                                    .is_some()
                                {
                                    return Err("Duplicate HWPX current size".into());
                                }
                            }
                            "rotationInfo" => {
                                if integer(e, "angle")? != 0
                                    || integer(e, "rotateimage")? != 1
                                    || p.center
                                        .replace([integer(e, "centerX")?, integer(e, "centerY")?])
                                        .is_some()
                                {
                                    return Err("Unsupported HWPX rotation".into());
                                }
                            }
                            "flip" => {
                                if p.flip
                                    || integer(e, "horizontal")? != 0
                                    || integer(e, "vertical")? != 0
                                {
                                    return Err("Unsupported HWPX picture flip".into());
                                }
                                p.flip = true;
                            }
                            "renderingInfo" => {
                                if empty || p.render.replace(depth).is_some() {
                                    return Err("Invalid HWPX rendering info".into());
                                }
                            }
                            _ => {}
                        }
                    } else if p.render.is_some_and(|parent| depth == parent + 1) {
                        let slot = match name.as_ref() {
                            "transMatrix" => Some(0),
                            "scaMatrix" => Some(1),
                            "rotMatrix" => Some(2),
                            _ => None,
                        };
                        if let Some(i) = slot {
                            if p.matrix[i].replace(matrix(e)?).is_some() {
                                return Err("Duplicate HWPX picture matrix".into());
                            }
                        }
                    }
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth
                    .checked_sub(1)
                    .ok_or("Invalid HWPX transform nesting")?;
                if e.local_name().as_ref() == "pic" {
                    let p = current.take().ok_or("Missing HWPX picture")?;
                    if p.depth != depth || p.id == 0 || !p.flip || p.render.is_some() {
                        return Err("Invalid HWPX picture transform".into());
                    }
                    out.push(Transform {
                        id: p.id,
                        offset: p.offset.ok_or("Missing HWPX picture offset")?,
                        original: p.original.ok_or("Missing HWPX original size")?,
                        current: p.current.ok_or("Missing HWPX current size")?,
                        center: p.center.ok_or("Missing HWPX rotation center")?,
                        matrix: [
                            p.matrix[0].ok_or("Missing HWPX translation")?,
                            p.matrix[1].ok_or("Missing HWPX scale")?,
                            p.matrix[2].ok_or("Missing HWPX rotation")?,
                        ],
                    });
                } else if e.local_name().as_ref() == "renderingInfo" {
                    let p = current.as_mut().ok_or("Missing HWPX picture")?;
                    if p.render.take() != Some(depth) {
                        return Err("Invalid HWPX rendering info".into());
                    }
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || current.is_some() {
        return Err("Incomplete HWPX picture transform XML".into());
    }
    Ok(out)
}
pub(crate) fn compare_section(source: &[u8], target: &[u8]) -> Result<(), String> {
    let lhs = native(source)?;
    let rhs = hwpx(target)?;
    if lhs.len() != rhs.len() {
        return Err("HWP and HWPX picture transform count differs".into());
    }
    for (a, b) in lhs.iter().zip(&rhs) {
        if a.id != b.id
            || a.offset != b.offset
            || a.original != b.original
            || a.current != b.current
            || a.center != b.center
        {
            return Err("HWP and HWPX picture transform differs".into());
        }
        for (x, y) in a.matrix.iter().flatten().zip(b.matrix.iter().flatten()) {
            // Hancom HWPX may serialize matrix values rounded to six decimal places.
            let same = x == y
                || (x.abs() <= 1_000_000_000.0 && (x * 1_000_000.0).round() / 1_000_000.0 == *y);
            if !same {
                return Err("HWP and HWPX picture transform differs".into());
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn accepts_hancom_rounding_and_signed_offsets_but_rejects_changed_matrix() {
        let mut body = Vec::new();
        let mut header = [0u8; 40];
        header[..4].copy_from_slice(b" osg");
        header[36..40].copy_from_slice(&123u32.to_le_bytes());
        body.extend_from_slice(&((40u32 << 20) | (1 << 10) | 0x47).to_le_bytes());
        body.extend_from_slice(&header);
        let mut component = [0u8; 196];
        component[..8].copy_from_slice(b"cip$cip$");
        component[8..12].copy_from_slice(&(-11220i32).to_le_bytes());
        component[16..20].copy_from_slice(&65536u32.to_le_bytes());
        for (at, value) in [
            (20, 2000i32),
            (24, 1000),
            (28, 200),
            (32, 100),
            (42, 100),
            (46, 50),
        ] {
            component[at..at + 4].copy_from_slice(&value.to_le_bytes());
        }
        component[36..40].copy_from_slice(&0x24080000u32.to_le_bytes());
        component[50..52].copy_from_slice(&1u16.to_le_bytes());
        let matrices = [
            [1.0, 0.0, 0.0, 0.0, 1.0, 0.0],
            [0.1544945861492624, 0.0, 0.0, 0.0, 0.15448567708333333, 0.0],
            [1.0, 0.0, 0.0, 0.0, 1.0, 0.0],
        ];
        for row in 0..3 {
            for col in 0..6 {
                let at = 52 + row * 48 + col * 8;
                component[at..at + 8].copy_from_slice(&f64::to_le_bytes(matrices[row][col]));
            }
        }
        body.extend_from_slice(&((196u32 << 20) | (2 << 10) | 0x4c).to_le_bytes());
        body.extend_from_slice(&component);
        let target = r#"<s><pic id="123"><offset x="4294956076" y="0"/><orgSz width="2000" height="1000"/><curSz width="200" height="100"/><flip horizontal="0" vertical="0"/><rotationInfo angle="0" centerX="100" centerY="50" rotateimage="1"/><renderingInfo><transMatrix e1="1" e2="0" e3="0" e4="0" e5="1" e6="0"/><scaMatrix e1="0.154495" e2="0" e3="0" e4="0" e5="0.154486" e6="0"/><rotMatrix e1="1" e2="0" e3="0" e4="0" e5="1" e6="0"/></renderingInfo></pic></s>"#;
        compare_section(&body, target.as_bytes()).unwrap();
        assert_eq!(
            compare_section(&body, target.replace("0.154495", "0.154497").as_bytes()).unwrap_err(),
            "HWP and HWPX picture transform differs"
        );
        assert!(compare_section(
            &body,
            target.replace("angle=\"0\"", "angle=\"1\"").as_bytes()
        )
        .is_err());
    }
}
