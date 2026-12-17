//! Cell-zone overrides are ordered and separate from each individual cell border.
use crate::paragraph_audit::{id, records};
use quick_xml::{events::Event, Reader};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Zone {
    r0: u16,
    c0: u16,
    r1: u16,
    c1: u16,
    fill: u16,
}

pub(crate) fn native(source: &[u8]) -> Result<Vec<Vec<Zone>>, String> {
    let mut result = Vec::new();
    let mut total = 0usize;
    for (tag, p) in records(source)? {
        if tag != 0x4d {
            continue;
        }
        let word = |i| {
            p.get(i..i + 2)
                .map(|v| u16::from_le_bytes([v[0], v[1]]))
                .ok_or("Truncated table zone record")
        };
        let (rows, cols) = (word(4)?, word(6)?);
        let at = 20 + 2 * usize::from(rows);
        let count = if at == p.len() {
            0
        } else {
            usize::from(word(at)?)
        };
        total += count;
        if total > 100_000
            || result.len() >= 100_000
            || (at != p.len() && p.len() != at + 2 + count * 10)
        {
            return Err("Invalid HWP table zone extent".into());
        }
        let mut zones = Vec::with_capacity(count);
        for i in 0..count {
            let a = at + 2 + i * 10;
            let (x, y, x1, y1, fill) = (
                word(a)?,
                word(a + 2)?,
                word(a + 4)?,
                word(a + 6)?,
                word(a + 8)?,
            );
            if x > x1 || y > y1 || fill == 0 {
                return Err("Invalid HWP cell zone".into());
            }
            // Both coordinate orders occur. Never guess when they would
            // select different valid rectangles within the same table.
            let zone = match (x1 < rows && y1 < cols, y1 < rows && x1 < cols) {
                (true, true) if x != y || x1 != y1 => {
                    return Err("Ambiguous HWP cell zone axes".into())
                }
                (true, _) => Zone {
                    r0: x,
                    c0: y,
                    r1: x1,
                    c1: y1,
                    fill,
                },
                (_, true) => Zone {
                    r0: y,
                    c0: x,
                    r1: y1,
                    c1: x1,
                    fill,
                },
                _ => return Err("HWP cell zone outside table".into()),
            };
            zones.push(zone);
        }
        result.push(zones);
    }
    Ok(result)
}

fn process(xml: &[u8], expected: &[Vec<Zone>], repair: bool) -> Result<Vec<u8>, String> {
    let mut reader = Reader::from_reader(xml);
    let mut depth = 0usize;
    let mut seen = 0usize;
    // Table start depth, source index, saw first row, zone list, compared zones.
    let mut stack: Vec<(usize, usize, bool, bool, usize)> = Vec::new();
    let mut output = Vec::new();
    let mut cursor = 0;
    loop {
        let start = reader.buffer_position() as usize;
        let event = reader
            .read_event()
            .map_err(|_| "Invalid HWPX table zone XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                match e.local_name().as_ref() {
                    "tbl" => {
                        if seen >= expected.len() || empty {
                            return Err("Unexpected HWPX table for zones".into());
                        }
                        stack.push((depth, seen, false, false, 0));
                        seen += 1;
                    }
                    "cellzoneList" => {
                        let state = stack.last_mut().ok_or("Orphaned HWPX cell zone list")?;
                        if repair
                            || state.2
                            || state.3
                            || depth != state.0 + 1
                            || empty
                            || expected[state.1].is_empty()
                        {
                            return Err("Unexpected HWPX cell zone list".into());
                        }
                        state.3 = true;
                    }
                    "cellzone" => {
                        let state = stack.last_mut().ok_or("Orphaned HWPX cell zone")?;
                        if !empty
                            || state.2
                            || !state.3
                            || depth != state.0 + 2
                            || e.attributes().count() != 5
                        {
                            return Err("Invalid HWPX cell zone".into());
                        }
                        let read = |key| {
                            u16::try_from(id(e, key)?)
                                .map_err(|_| "Invalid zone coordinate".to_string())
                        };
                        let actual = Zone {
                            r0: read("startRowAddr")?,
                            c0: read("startColAddr")?,
                            r1: read("endRowAddr")?,
                            c1: read("endColAddr")?,
                            fill: read("borderFillIDRef")?,
                        };
                        if expected[state.1].get(state.4) != Some(&actual) {
                            return Err("HWPX cell zone differs".into());
                        }
                        state.4 += 1;
                    }
                    "tr" => {
                        let state = stack.last_mut().ok_or("Orphaned HWPX row")?;
                        if !state.2 && depth == state.0 + 1 {
                            state.2 = true;
                            let zones = &expected[state.1];
                            if repair && !zones.is_empty() {
                                if e.name().as_ref() != "hp:tr" {
                                    return Err("Unknown HWPX row namespace".into());
                                }
                                output.extend_from_slice(&xml[cursor..start]);
                                output.extend_from_slice(b"<hp:cellzoneList>");
                                for z in zones {
                                    let item = format!(
                                        r#"<hp:cellzone startRowAddr="{}" startColAddr="{}" endRowAddr="{}" endColAddr="{}" borderFillIDRef="{}"/>"#,
                                        z.r0, z.c0, z.r1, z.c1, z.fill
                                    );
                                    output.extend_from_slice(item.as_bytes());
                                }
                                output.extend_from_slice(b"</hp:cellzoneList>");
                                cursor = start;
                            }
                        }
                    }
                    _ => {}
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid zone nesting")?;
                if e.local_name().as_ref() == "tbl" {
                    let (d, index, rows, _, count) = stack.pop().ok_or("Missing HWPX table")?;
                    if depth != d || !rows || (!repair && count != expected[index].len()) {
                        return Err("Missing HWPX cell zone".into());
                    }
                }
            }
            Event::DocType(_) => return Err("DTD not allowed in table zone XML".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if !stack.is_empty() || depth != 0 || seen != expected.len() {
        return Err("HWPX table zone count differs".into());
    }
    if repair {
        output.extend_from_slice(&xml[cursor..]);
    }
    Ok(output)
}

pub(crate) fn inject(zones: &[Vec<Zone>], xml: Vec<u8>) -> Result<Vec<u8>, String> {
    if zones.iter().all(Vec::is_empty) {
        return Ok(xml);
    }
    process(&xml, zones, true)
}

pub(crate) fn verify(source: &[u8], xml: &[u8]) -> Result<(), String> {
    let zones = native(source)?;
    if zones.iter().all(Vec::is_empty) && !xml.windows(8).any(|s| s == b"cellzone") {
        return Ok(());
    }
    process(xml, &zones, false).map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn patch(source: &[u8], xml: Vec<u8>) -> Result<Vec<u8>, String> {
        inject(&native(source)?, xml)
    }
    fn source(coords: [u16; 5]) -> Vec<u8> {
        let mut p = vec![0; 28];
        p[4] = 3;
        p[6] = 2;
        p[26] = 1;
        for value in coords {
            p.extend_from_slice(&value.to_le_bytes());
        }
        let mut record = (((p.len() as u32) << 20) | 0x4d).to_le_bytes().to_vec();
        record.extend_from_slice(&p);
        record
    }
    #[test]
    fn keeps_range_and_fill_before_first_row_and_refuses_ambiguity() {
        let xml = b"<s><hp:tbl><hp:inMargin/><hp:tr/></hp:tbl></s>";
        let src = source([0, 0, 2, 1, 6]);
        let out = patch(&src, xml.to_vec()).unwrap();
        let text = String::from_utf8(out.clone()).unwrap();
        assert!(text.contains(
            r#"endRowAddr="2" endColAddr="1" borderFillIDRef="6"/></hp:cellzoneList><hp:tr"#
        ));
        verify(&src, &out).unwrap();
        verify(&source([0, 0, 1, 2, 6]), &out).unwrap();
        assert!(verify(&source([0, 0, 2, 1, 4]), &out).is_err());
        assert!(verify(&src, xml).is_err());
        assert!(patch(&source([1, 0, 1, 1, 6]), xml.to_vec()).is_err());
        assert!(patch(&source([0, 0, 3, 2, 6]), xml.to_vec()).is_err());
        assert!(patch(&src, out).is_err());
    }
}
