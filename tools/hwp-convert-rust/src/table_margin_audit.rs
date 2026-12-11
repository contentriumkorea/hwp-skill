//! Independently compare each table control's outer margins.
use crate::paragraph_audit::{id, records};
use quick_xml::{events::Event, Reader};

fn native(bytes: &[u8]) -> Result<Vec<[u16; 4]>, String> {
    let mut out = Vec::new();
    for (tag, p) in records(bytes)? {
        if tag != 0x47 || !p.starts_with(b" lbt") { continue; }
        let data = p.get(28..36).ok_or("Truncated HWP table outer margin")?;
        if out.len() >= 100_000 { return Err("Too many HWP tables".into()); }
        out.push(std::array::from_fn(|i| u16::from_le_bytes([data[i * 2], data[i * 2 + 1]])));
    }
    Ok(out)
}

fn hwpx(bytes: &[u8]) -> Result<Vec<[u16; 4]>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut out: Vec<Option<[u16; 4]>> = Vec::new();
    let mut stack: Vec<(usize, usize)> = Vec::new();
    let mut depth = 0usize;
    loop {
        let event = reader.read_event().map_err(|_| "Invalid HWPX table margin XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                if e.local_name().as_ref() == "tbl" {
                    if empty || out.len() >= 100_000 { return Err("Invalid HWPX table".into()); }
                    out.push(None); stack.push((depth, out.len() - 1));
                } else if e.local_name().as_ref() == "outMargin" && stack.last().is_some_and(|(d, _)| depth == d + 1) {
                    let index = stack.last().unwrap().1;
                    let mut margin = [0u16; 4];
                    for (i, name) in ["left", "right", "top", "bottom"].iter().enumerate() {
                        margin[i] = u16::try_from(id(e, name)?).map_err(|_| "Invalid HWPX table outer margin")?;
                    }
                    if out[index].replace(margin).is_some() { return Err("Duplicate HWPX table outer margin".into()); }
                }
                if !empty { depth += 1; }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX table nesting")?;
                if e.local_name().as_ref() == "tbl" {
                    if stack.pop().is_none_or(|(d, _)| d != depth) { return Err("Invalid HWPX table nesting".into()); }
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || !stack.is_empty() { return Err("Incomplete HWPX table XML".into()); }
    out.into_iter().map(|v| v.ok_or_else(|| "Missing HWPX table outer margin".into())).collect()
}

pub(crate) fn compare_section(source: &[u8], target: &[u8]) -> Result<(), String> {
    if native(source)? != hwpx(target)? { return Err("HWP and HWPX table outer margins differ".into()); }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn detects_changed_and_missing_margins() {
        let mut record = vec![0u8; 40]; record[..4].copy_from_slice(b" lbt");
        for (i, value) in [140u16, 141, 142, 143].iter().enumerate() { record[28+i*2..30+i*2].copy_from_slice(&value.to_le_bytes()); }
        let header = 0x47u32 | ((record.len() as u32) << 20);
        let mut source = header.to_le_bytes().to_vec(); source.extend(record);
        let target = br#"<sec><tbl><outMargin left="140" right="141" top="142" bottom="143"/></tbl></sec>"#;
        assert!(compare_section(&source, target).is_ok());
        assert!(compare_section(&source, br#"<sec><tbl><outMargin left="141" right="141" top="142" bottom="143"/></tbl></sec>"#).is_err());
        assert!(compare_section(&source, br#"<sec><tbl/></sec>"#).is_err());
    }
}
