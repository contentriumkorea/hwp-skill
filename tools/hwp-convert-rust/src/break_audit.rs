//! Compare explicit paragraph page and column breaks before accepting a candidate.
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};

fn native_breaks(bytes: &[u8]) -> Result<Vec<u8>, String> {
    let mut offset = 0usize;
    let mut breaks = Vec::new();
    while offset < bytes.len() {
        let word = u32::from_le_bytes(
            bytes
                .get(offset..offset + 4)
                .ok_or("Truncated HWP paragraph record")?
                .try_into()
                .unwrap(),
        );
        offset += 4;
        let mut size = (word >> 20) as usize;
        if size == 0xfff {
            size = u32::from_le_bytes(
                bytes
                    .get(offset..offset + 4)
                    .ok_or("Truncated HWP paragraph record size")?
                    .try_into()
                    .unwrap(),
            ) as usize;
            offset += 4;
        }
        let end = offset
            .checked_add(size)
            .filter(|end| *end <= bytes.len())
            .ok_or("HWP paragraph record exceeds stream")?;
        if word & 0x3ff == 0x42 {
            if size < 22 || breaks.len() >= 1_000_000 {
                return Err("Invalid HWP paragraph header".into());
            }
            breaks.push(bytes[offset + 11] & 0x0c);
        }
        offset = end;
    }
    Ok(breaks)
}

fn paragraph_flags(e: &BytesStart<'_>) -> Result<u8, String> {
    let mut page = None;
    let mut column = None;
    for attr in e.attributes() {
        let attr = attr.map_err(|_| "Invalid HWPX paragraph attribute")?;
        let slot = match attr.key.as_ref() {
            "pageBreak" => &mut page,
            "columnBreak" => &mut column,
            _ => continue,
        };
        let enabled = match attr.value.as_ref() {
            "0" | "false" => false,
            "1" | "true" => true,
            _ => return Err("Invalid HWPX paragraph break".into()),
        };
        if slot.replace(enabled).is_some() {
            return Err("Duplicate HWPX paragraph break".into());
        }
    }
    Ok(if page.unwrap_or(false) { 4 } else { 0 } | if column.unwrap_or(false) { 8 } else { 0 })
}

fn xml_breaks(bytes: &[u8]) -> Result<Vec<u8>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut breaks = Vec::new();
    loop {
        match reader
            .read_event()
            .map_err(|_| "Invalid HWPX section XML")?
        {
            Event::Start(e) | Event::Empty(e) if e.local_name().as_ref() == "p" => {
                if breaks.len() >= 1_000_000 {
                    return Err("Too many HWPX paragraphs".into());
                }
                breaks.push(paragraph_flags(&e)?);
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    Ok(breaks)
}

pub(crate) fn compare_section(source: &[u8], target: &[u8]) -> Result<(), String> {
    if native_breaks(source)? != xml_breaks(target)? {
        return Err("HWP and HWPX paragraph breaks differ".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compares_explicit_page_and_column_breaks() {
        let mut source = Vec::new();
        for flags in [0u8, 4, 8, 12] {
            source.extend_from_slice(&((22u32 << 20) | 0x42).to_le_bytes());
            let mut paragraph = [0u8; 22];
            paragraph[11] = flags;
            source.extend_from_slice(&paragraph);
        }
        let good = br#"<s><p/><p pageBreak="1"/><p columnBreak="true"/><p pageBreak="true" columnBreak="1"/></s>"#;
        compare_section(&source, good).unwrap();
        let bad = br#"<s><p/><p/><p columnBreak="true"/><p pageBreak="true" columnBreak="1"/></s>"#;
        assert_eq!(
            compare_section(&source, bad).unwrap_err(),
            "HWP and HWPX paragraph breaks differ"
        );
        assert!(xml_breaks(br#"<s><p pageBreak="maybe"/></s>"#).is_err());
    }
}
