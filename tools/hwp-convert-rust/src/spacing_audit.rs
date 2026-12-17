//! Compare referenced paragraph spacing in the HWP legacy and HWPX unit systems.
use crate::paragraph_audit::{attribute, id, records};
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};
use std::collections::HashMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Line {
    kind: u8,
    value: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Metrics {
    line: Line,
    margins: [i64; 5],
}

fn number(e: &BytesStart<'_>, name: &str) -> Result<i64, String> {
    attribute(e, name)?
        .parse()
        .map_err(|_| "Invalid HWPX paragraph measurement".into())
}

fn native_lines(bytes: &[u8]) -> Result<Vec<Metrics>, String> {
    let mut result = Vec::new();
    for (tag, p) in records(bytes)? {
        if tag != 0x19 {
            continue;
        }
        if p.len() < 42 {
            return Err("Truncated HWP paragraph style".into());
        }
        let get = |at| u32::from_le_bytes(p[at..at + 4].try_into().unwrap());
        let (kind, value) = if p.len() >= 54 {
            ((get(46) & 31) as u8, i64::from(get(50)))
        } else {
            ((get(0) & 3) as u8, i64::from(get(24) as i32))
        };
        if kind > 3 || value < 0 {
            return Err("Unsupported HWP line spacing".into());
        }
        let margins = [4, 8, 12, 16, 20].map(|at| i64::from(get(at) as i32));
        result.push(Metrics {
            line: Line { kind, value },
            margins,
        });
    }
    Ok(result)
}

fn xml_line(e: &BytesStart<'_>, modern: bool) -> Result<Line, String> {
    let kind = match attribute(e, "type")?.as_str() {
        "PERCENT" => 0,
        "FIXED" => 1,
        "BETWEEN_LINES" => 2,
        "AT_LEAST" => 3,
        _ => return Err("Unsupported HWPX line spacing".into()),
    };
    if attribute(e, "unit")? != "HWPUNIT" {
        return Err("Unsupported HWPX line spacing unit".into());
    }
    let mut value = number(e, "value")?;
    if value < 0 {
        return Err("Invalid HWPX line spacing".into());
    }
    if modern && kind != 0 {
        value = value.checked_mul(2).ok_or("HWPX line spacing overflow")?;
    }
    Ok(Line { kind, value })
}

#[derive(Default, Debug, Clone, Copy)]
struct Candidate {
    modern: Option<Line>,
    legacy: Option<Line>,
    direct: Option<Line>,
    modern_margin: Option<[Option<i64>; 5]>,
    legacy_margin: Option<[Option<i64>; 5]>,
    direct_margin: Option<[Option<i64>; 5]>,
}

fn required_namespace(e: &BytesStart<'_>) -> Result<Option<String>, String> {
    let mut found = None;
    for a in e.attributes() {
        let a = a.map_err(|_| "Invalid HWPX namespace attribute")?;
        if a.key.as_ref().rsplit(':').next() == Some("required-namespace") {
            if found.replace(a.value.to_string()).is_some() {
                return Err("Duplicate HWPX namespace attribute".into());
            }
        }
    }
    Ok(found)
}

impl Candidate {
    // The default branch carries the source units exactly. HwpUnitChar uses
    // signed division by two, truncating toward zero. Accept a half-unit only
    // when the corresponding original integer also survived in the default.
    fn matches(&self, expected: Metrics) -> bool {
        let mut ok = true;
        let present = self.legacy.is_some() || self.direct.is_some();
        for v in [self.legacy, self.direct].into_iter().flatten() {
            ok &= v == expected.line;
        }
        if let Some(modern) = self.modern {
            let mut line = expected.line;
            if present && line.kind != 0 {
                line.value = (line.value / 2) * 2;
            }
            ok &= modern == line;
        }
        let base = self.legacy_margin.or(self.direct_margin);
        for values in [self.legacy_margin, self.direct_margin]
            .into_iter()
            .flatten()
        {
            ok &= values.map(|x| x.unwrap_or(0)) == expected.margins;
        }
        if let Some(modern) = self.modern_margin {
            for (i, value) in expected.margins.iter().copied().enumerate() {
                let exact = base.is_some_and(|b| b[i] == Some(value));
                let rounded = if exact { (value / 2) * 2 } else { value };
                ok &=
                    modern[i].unwrap_or(0) == rounded && (rounded == value || modern[i].is_some());
            }
        } else if base.is_none() {
            ok &= expected.margins == [0; 5];
        }
        ok
    }
}

fn xml_lines(bytes: &[u8]) -> Result<HashMap<u32, Candidate>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut result = HashMap::new();
    let mut current: Option<(u32, usize, Candidate)> = None;
    let mut path: Vec<(String, Option<String>)> = Vec::new();
    let mut depth = 0usize;
    loop {
        let event = reader.read_event().map_err(|_| "Invalid HWPX header XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                let local = e.local_name().as_ref().to_owned();
                if local == "paraPr" {
                    if empty || current.is_some() {
                        return Err("Invalid HWPX paragraph style".into());
                    }
                    current = Some((id(e, "id")?, depth, Candidate::default()));
                    path.clear();
                } else if let Some((_, _, candidate)) = current.as_mut() {
                    if local == "lineSpacing" {
                        let slot = if path.is_empty() {
                            Some((&mut candidate.direct, false))
                        } else if path.len() == 2 && path[0].0 == "switch" && path[1].0 == "default"
                        {
                            Some((&mut candidate.legacy, false))
                        } else if path.len() == 2
                            && path[0].0 == "switch"
                            && path[1].0 == "case"
                            && path[1].1.as_deref()
                                == Some("http://www.hancom.co.kr/hwpml/2016/HwpUnitChar")
                        {
                            Some((&mut candidate.modern, true))
                        } else {
                            None
                        };
                        if let Some((slot, modern)) = slot {
                            if slot.replace(xml_line(e, modern)?).is_some() {
                                return Err("Ambiguous HWPX line spacing".into());
                            }
                        }
                    }
                    let branch = |path: &[(String, Option<String>)]| -> Option<(u8, bool)> {
                        if path.is_empty() {
                            Some((0, false))
                        } else if path.len() == 2 && path[0].0 == "switch" && path[1].0 == "default"
                        {
                            Some((1, false))
                        } else if path.len() == 2
                            && path[0].0 == "switch"
                            && path[1].0 == "case"
                            && path[1].1.as_deref()
                                == Some("http://www.hancom.co.kr/hwpml/2016/HwpUnitChar")
                        {
                            Some((2, true))
                        } else {
                            None
                        }
                    };
                    if local == "margin" {
                        if let Some((which, _)) = branch(&path) {
                            let slot = match which {
                                0 => &mut candidate.direct_margin,
                                1 => &mut candidate.legacy_margin,
                                _ => &mut candidate.modern_margin,
                            };
                            if slot.replace([None; 5]).is_some() {
                                return Err("Ambiguous HWPX paragraph margin".into());
                            }
                        }
                    } else if matches!(
                        local.as_str(),
                        "left" | "right" | "intent" | "prev" | "next"
                    ) && path.last().is_some_and(|p| p.0 == "margin")
                    {
                        if let Some((which, modern)) = branch(&path[..path.len() - 1]) {
                            let slot = match which {
                                0 => &mut candidate.direct_margin,
                                1 => &mut candidate.legacy_margin,
                                _ => &mut candidate.modern_margin,
                            };
                            let vals = slot.as_mut().ok_or("Missing HWPX paragraph margin")?;
                            if attribute(e, "unit")? != "HWPUNIT" {
                                return Err("Unsupported HWPX paragraph margin unit".into());
                            }
                            let mut value = number(e, "value")?;
                            if modern {
                                value = value
                                    .checked_mul(2)
                                    .ok_or("HWPX paragraph margin overflow")?;
                            }
                            let index = match local.as_str() {
                                "left" => 0,
                                "right" => 1,
                                "intent" => 2,
                                "prev" => 3,
                                _ => 4,
                            };
                            if vals[index].replace(value).is_some() {
                                return Err("Duplicate HWPX paragraph margin".into());
                            }
                        }
                    }
                    if !empty {
                        path.push((
                            local,
                            if e.local_name().as_ref() == "case" {
                                required_namespace(e)?
                            } else {
                                None
                            },
                        ));
                    }
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX header nesting")?;
                if e.local_name().as_ref() == "paraPr" {
                    let (key, parent, c) = current.take().ok_or("Missing HWPX paragraph style")?;
                    if c.modern.or(c.legacy).or(c.direct).is_none() {
                        return Err("Missing HWPX line spacing".into());
                    }
                    if parent != depth || result.insert(key, c).is_some() {
                        return Err("Ambiguous HWPX paragraph style".into());
                    }
                } else if current.is_some() && path.pop().is_none() {
                    return Err("Invalid HWPX paragraph style nesting".into());
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if current.is_some() || depth != 0 {
        return Err("Incomplete HWPX style XML".into());
    }
    Ok(result)
}

pub(crate) struct Styles {
    source: Vec<Metrics>,
    target: HashMap<u32, Candidate>,
}
impl Styles {
    pub(crate) fn parse(source: &[u8], target: &[u8]) -> Result<Self, String> {
        Ok(Self {
            source: native_lines(source)?,
            target: xml_lines(target)?,
        })
    }
    pub(crate) fn compare_section(&self, source: &[u8], target: &[u8]) -> Result<(), String> {
        let mut native = Vec::new();
        for (tag, p) in records(source)? {
            if tag == 0x42 {
                if p.len() < 22 {
                    return Err("Truncated HWP paragraph header".into());
                }
                native.push(
                    *self
                        .source
                        .get(u16::from_le_bytes([p[8], p[9]]) as usize)
                        .ok_or("Missing HWP paragraph style")?,
                );
            }
        }
        let mut reader = Reader::from_reader(target);
        let mut index = 0;
        loop {
            match reader
                .read_event()
                .map_err(|_| "Invalid HWPX section XML")?
            {
                Event::Start(e) | Event::Empty(e) if e.local_name().as_ref() == "p" => {
                    let value = self
                        .target
                        .get(&id(&e, "paraPrIDRef")?)
                        .ok_or("Missing HWPX paragraph style")?;
                    if !native.get(index).is_some_and(|&v| value.matches(v)) {
                        return Err("HWP and HWPX paragraph spacing differs".into());
                    }
                    index += 1;
                }
                Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
                Event::Eof => break,
                _ => {}
            }
        }
        if index != native.len() {
            return Err("HWP and HWPX paragraph spacing differs".into());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn half_unit_rounding_needs_both_the_matching_fallback_and_truncated_case() {
        let native = Metrics {
            line: Line {
                kind: 1,
                value: 1001,
            },
            margins: [401, 1, -401, 0, 0],
        };
        let candidate = Candidate {
            legacy: Some(native.line),
            modern: Some(Line {
                kind: 1,
                value: 1000,
            }),
            modern_margin: Some([Some(400), Some(0), Some(-400), None, None]),
            legacy_margin: Some(native.margins.map(Some)),
            ..Default::default()
        };
        assert!(candidate.matches(native));
        for broken in [
            Candidate {
                legacy: None,
                ..candidate
            },
            Candidate {
                legacy_margin: None,
                ..candidate
            },
            Candidate {
                modern_margin: Some([Some(402), Some(0), Some(-400), None, None]),
                ..candidate
            },
            Candidate {
                modern_margin: Some([Some(400), None, Some(-400), None, None]),
                ..candidate
            },
            Candidate {
                legacy_margin: Some([Some(400), Some(1), Some(-401), None, None]),
                ..candidate
            },
            Candidate {
                modern: Some(Line {
                    kind: 1,
                    value: 1002,
                }),
                ..candidate
            },
        ] {
            assert!(!broken.matches(native));
        }
    }

    #[test]
    fn modern_and_legacy_measurements_use_correct_scales() {
        let mut info = ((54u32 << 20) | 0x19).to_le_bytes().to_vec();
        let mut p = [0u8; 54];
        p[4..8].copy_from_slice(&2000i32.to_le_bytes());
        p[12..16].copy_from_slice(&(-400i32).to_le_bytes());
        p[46..50].copy_from_slice(&1u32.to_le_bytes());
        p[50..54].copy_from_slice(&2800u32.to_le_bytes());
        info.extend_from_slice(&p);
        let header = br#"<h><paraPr id="9"><switch><case required-namespace="http://www.hancom.co.kr/hwpml/2016/HwpUnitChar"><margin><left value="1000" unit="HWPUNIT"/><intent value="-200" unit="HWPUNIT"/></margin><lineSpacing type="FIXED" value="1400" unit="HWPUNIT"/></case><default><margin><left value="2000" unit="HWPUNIT"/><intent value="-400" unit="HWPUNIT"/></margin><lineSpacing type="FIXED" value="2800" unit="HWPUNIT"/></default></switch></paraPr></h>"#;
        let styles = Styles::parse(&info, header).unwrap();
        let mut body = ((22u32 << 20) | 0x42).to_le_bytes().to_vec();
        body.extend_from_slice(&[0; 22]);
        styles
            .compare_section(&body, br#"<s><p paraPrIDRef="9"/></s>"#)
            .unwrap();
        let altered = std::str::from_utf8(header)
            .unwrap()
            .replace("value=\"1400\"", "value=\"1401\"");
        let mismatch = Styles::parse(&info, altered.as_bytes()).unwrap();
        assert_eq!(
            mismatch
                .compare_section(&body, br#"<s><p paraPrIDRef="9"/></s>"#)
                .unwrap_err(),
            "HWP and HWPX paragraph spacing differs"
        );
        let altered = std::str::from_utf8(header)
            .unwrap()
            .replace("value=\"-200\"", "value=\"-201\"");
        let mismatch = Styles::parse(&info, altered.as_bytes()).unwrap();
        assert_eq!(
            mismatch
                .compare_section(&body, br#"<s><p paraPrIDRef="9"/></s>"#)
                .unwrap_err(),
            "HWP and HWPX paragraph spacing differs"
        );
        let legacy = br#"<h><paraPr id="9"><switch><default><margin><left value="2000" unit="HWPUNIT"/><intent value="-400" unit="HWPUNIT"/></margin><lineSpacing type="FIXED" value="2800" unit="HWPUNIT"/></default></switch></paraPr></h>"#;
        Styles::parse(&info, legacy)
            .unwrap()
            .compare_section(&body, br#"<s><p paraPrIDRef="9"/></s>"#)
            .unwrap();
        let direct = br#"<h><paraPr id="9"><margin><left value="2000" unit="HWPUNIT"/><intent value="-400" unit="HWPUNIT"/></margin><lineSpacing type="FIXED" value="2800" unit="HWPUNIT"/></paraPr></h>"#;
        Styles::parse(&info, direct)
            .unwrap()
            .compare_section(&body, br#"<s><p paraPrIDRef="9"/></s>"#)
            .unwrap();
    }
}
