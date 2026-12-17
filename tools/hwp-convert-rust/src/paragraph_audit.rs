//! Compare the horizontal alignment actually referenced by each paragraph.
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};
use std::collections::HashMap;

pub(crate) fn records(bytes: &[u8]) -> Result<Vec<(u32, &[u8])>, String> {
    collect_records(bytes, |word, data| (word & 0x3ff, data))
}

pub(crate) fn leveled(bytes: &[u8]) -> Result<Vec<(u32, u32, &[u8])>, String> {
    collect_records(bytes, |word, data| {
        (word & 0x3ff, (word >> 10) & 0x3ff, data)
    })
}

fn collect_records<'a, T>(
    bytes: &'a [u8],
    item: impl Fn(u32, &'a [u8]) -> T,
) -> Result<Vec<T>, String> {
    let mut result = Vec::new();
    let mut at = 0usize;
    while at < bytes.len() {
        let read = |pos: usize| -> Result<u32, String> {
            Ok(u32::from_le_bytes(
                bytes
                    .get(pos..pos + 4)
                    .ok_or("Truncated HWP style record")?
                    .try_into()
                    .unwrap(),
            ))
        };
        let word = read(at)?;
        at += 4;
        let mut size = (word >> 20) as usize;
        if size == 0xfff {
            size = read(at)? as usize;
            at += 4;
        }
        let end = at
            .checked_add(size)
            .filter(|end| *end <= bytes.len())
            .ok_or("HWP style record exceeds stream")?;
        if result.len() >= 1_000_000 {
            return Err("Too many HWP style records".into());
        }
        result.push(item(word, &bytes[at..end]));
        at = end;
    }
    Ok(result)
}

pub(crate) fn attribute(e: &BytesStart<'_>, name: &str) -> Result<String, String> {
    let mut value = None;
    for a in e.attributes() {
        let a = a.map_err(|_| "Invalid HWPX style attribute")?;
        if a.key.as_ref() == name {
            if value.is_some() {
                return Err("Duplicate HWPX style attribute".into());
            }
            value = Some(a.value.to_string());
        }
    }
    value.ok_or_else(|| format!("Missing HWPX style attribute {name}"))
}

pub(crate) fn id(e: &BytesStart<'_>, name: &str) -> Result<u32, String> {
    attribute(e, name)?
        .parse()
        .map_err(|_| "Invalid HWPX style ID".into())
}

fn native_styles(bytes: &[u8]) -> Result<Vec<u8>, String> {
    let mut styles = Vec::new();
    for (tag, payload) in records(bytes)? {
        if tag == 0x19 {
            if payload.len() < 42 {
                return Err("Truncated HWP paragraph style".into());
            }
            let bits = u32::from_le_bytes(payload[..4].try_into().unwrap());
            let align = ((bits >> 2) & 7) as u8;
            if align > 5 {
                return Err("Unsupported HWP paragraph alignment".into());
            }
            styles.push(align);
        }
    }
    Ok(styles)
}

fn xml_styles(bytes: &[u8]) -> Result<HashMap<u32, u8>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut result = HashMap::new();
    let mut current: Option<(u32, usize, Option<u8>)> = None;
    let mut depth = 0usize;
    loop {
        let event = reader.read_event().map_err(|_| "Invalid HWPX header XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                if e.local_name().as_ref() == "paraPr" {
                    if empty || current.is_some() {
                        return Err("Invalid HWPX paragraph style".into());
                    }
                    current = Some((id(e, "id")?, depth, None));
                } else if e.local_name().as_ref() == "align" {
                    if let Some((_, parent, alignment)) = current.as_mut() {
                        if depth == *parent + 1 {
                            let val = match attribute(e, "horizontal")?.as_str() {
                                "JUSTIFY" => 0,
                                "LEFT" => 1,
                                "RIGHT" => 2,
                                "CENTER" => 3,
                                "DISTRIBUTE" => 4,
                                "DISTRIBUTE_SPACE" => 5,
                                _ => return Err("Unsupported HWPX paragraph alignment".into()),
                            };
                            if alignment.replace(val).is_some() {
                                return Err("Duplicate HWPX paragraph alignment".into());
                            }
                        }
                    }
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX header nesting")?;
                if e.local_name().as_ref() == "paraPr" {
                    let (key, parent, align) =
                        current.take().ok_or("Missing HWPX paragraph style")?;
                    if parent != depth
                        || result
                            .insert(key, align.ok_or("Missing HWPX alignment")?)
                            .is_some()
                    {
                        return Err("Ambiguous HWPX paragraph style".into());
                    }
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
    source: Vec<u8>,
    target: HashMap<u32, u8>,
}

impl Styles {
    pub(crate) fn parse(source: &[u8], target: &[u8]) -> Result<Self, String> {
        Ok(Self {
            source: native_styles(source)?,
            target: xml_styles(target)?,
        })
    }

    pub(crate) fn compare_section(&self, source: &[u8], target: &[u8]) -> Result<(), String> {
        let mut native = Vec::new();
        for (tag, payload) in records(source)? {
            if tag == 0x42 {
                if payload.len() < 22 {
                    return Err("Truncated HWP paragraph header".into());
                }
                let shape = u16::from_le_bytes([payload[8], payload[9]]) as usize;
                native.push(
                    *self
                        .source
                        .get(shape)
                        .ok_or("Missing HWP paragraph style")?,
                );
            }
        }
        let mut reader = Reader::from_reader(target);
        let mut output = Vec::new();
        loop {
            match reader
                .read_event()
                .map_err(|_| "Invalid HWPX section XML")?
            {
                Event::Start(e) | Event::Empty(e) if e.local_name().as_ref() == "p" => {
                    if output.len() >= 1_000_000 {
                        return Err("Too many HWPX paragraphs".into());
                    }
                    output.push(
                        *self
                            .target
                            .get(&id(&e, "paraPrIDRef")?)
                            .ok_or("Missing HWPX paragraph style")?,
                    );
                }
                Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
                Event::Eof => break,
                _ => {}
            }
        }
        if native != output {
            return Err("HWP and HWPX paragraph alignment differs".into());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn checks_referenced_style_instead_of_assuming_ids_match() {
        let mut docinfo = ((42u32 << 20) | 0x19).to_le_bytes().to_vec();
        let mut payload = [0u8; 42];
        payload[0] = 4;
        docinfo.extend_from_slice(&payload);
        let styles = Styles::parse(
            &docinfo,
            br#"<h><paraPr id="7"><align horizontal="LEFT"/></paraPr></h>"#,
        )
        .unwrap();
        let mut body = ((22u32 << 20) | 0x42).to_le_bytes().to_vec();
        body.extend_from_slice(&[0u8; 22]);
        styles
            .compare_section(&body, br#"<s><p paraPrIDRef="7"/></s>"#)
            .unwrap();
        let mismatch = Styles::parse(
            &docinfo,
            br#"<h><paraPr id="7"><align horizontal="RIGHT"/></paraPr></h>"#,
        )
        .unwrap();
        assert_eq!(
            mismatch
                .compare_section(&body, br#"<s><p paraPrIDRef="7"/></s>"#)
                .unwrap_err(),
            "HWP and HWPX paragraph alignment differs"
        );
    }
}
