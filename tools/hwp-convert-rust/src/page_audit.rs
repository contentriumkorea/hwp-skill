//! Independent comparison of HWP section page settings and HWPX page settings.
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};

#[derive(Debug, PartialEq, Eq)]
struct Page {
    width: u32,
    height: u32,
    landscape: bool,
    facing: bool,
    margins: [u32; 7],
}

fn native_page(bytes: &[u8]) -> Result<Page, String> {
    let mut at = 0usize;
    let mut page = None;
    while at < bytes.len() {
        let read = |at: usize| -> Result<u32, String> {
            let slice = bytes.get(at..at + 4).ok_or("Truncated HWP page record")?;
            Ok(u32::from_le_bytes(slice.try_into().unwrap()))
        };
        let header = read(at)?;
        at += 4;
        let mut size = (header >> 20) as usize;
        if size == 0xfff {
            size = read(at)? as usize;
            at += 4;
        }
        let end = at
            .checked_add(size)
            .filter(|end| *end <= bytes.len())
            .ok_or("HWP page record exceeds stream")?;
        if header & 0x3ff == 0x49 {
            if page.is_some() || size != 40 {
                return Err("Ambiguous HWP page definition".into());
            }
            let flags = read(at + 36)?;
            if flags & !3 != 0 {
                return Err("Unsupported HWP page attributes".into());
            }
            page = Some(Page {
                width: read(at)?,
                height: read(at + 4)?,
                landscape: flags & 1 != 0,
                facing: flags & 2 != 0,
                margins: [
                    read(at + 8)?,
                    read(at + 12)?,
                    read(at + 16)?,
                    read(at + 20)?,
                    read(at + 24)?,
                    read(at + 28)?,
                    read(at + 32)?,
                ],
            });
        }
        at = end;
    }
    page.ok_or_else(|| "Missing HWP page definition".into())
}

fn attribute(e: &BytesStart<'_>, name: &str) -> Result<String, String> {
    let mut value = None;
    for attr in e.attributes() {
        let attr = attr.map_err(|_| "Invalid HWPX page attribute")?;
        if attr.key.as_ref() == name {
            if value.is_some() {
                return Err("Duplicate HWPX page attribute".into());
            }
            value = Some(attr.value.to_string());
        }
    }
    value.ok_or_else(|| format!("Missing HWPX page attribute {name}"))
}

fn integer(e: &BytesStart<'_>, name: &str) -> Result<u32, String> {
    attribute(e, name)?
        .parse()
        .map_err(|_| format!("Invalid HWPX page attribute {name}"))
}

fn xml_page(bytes: &[u8]) -> Result<Page, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut page: Option<Page> = None;
    let mut page_depth = None;
    let mut has_margin = false;
    let mut depth = 0usize;
    loop {
        let event = reader.read_event().map_err(|_| "Invalid HWPX page XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                if e.local_name().as_ref() == "pagePr" {
                    if empty || page.is_some() {
                        return Err("Ambiguous HWPX page definition".into());
                    }
                    let landscape = match attribute(e, "landscape")?.as_str() {
                        "WIDELY" => false,
                        "NARROWLY" => true,
                        _ => return Err("Unsupported HWPX page orientation".into()),
                    };
                    let facing = match attribute(e, "gutterType")?.as_str() {
                        "LEFT_ONLY" => false,
                        "LEFT_RIGHT" => true,
                        _ => return Err("Unsupported HWPX page binding".into()),
                    };
                    page = Some(Page {
                        width: integer(e, "width")?,
                        height: integer(e, "height")?,
                        landscape,
                        facing,
                        margins: [0; 7],
                    });
                    page_depth = Some(depth);
                } else if e.local_name().as_ref() == "margin"
                    && page_depth.is_some()
                    && page_depth == depth.checked_sub(1)
                {
                    if has_margin {
                        return Err("Ambiguous HWPX page margins".into());
                    }
                    let current = page.as_mut().ok_or("Missing HWPX page")?;
                    current.margins = [
                        integer(e, "left")?,
                        integer(e, "right")?,
                        integer(e, "top")?,
                        integer(e, "bottom")?,
                        integer(e, "header")?,
                        integer(e, "footer")?,
                        integer(e, "gutter")?,
                    ];
                    has_margin = true;
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(ref e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX page nesting")?;
                if e.local_name().as_ref() == "pagePr" {
                    if page_depth != Some(depth) || !has_margin {
                        return Err("Invalid HWPX page definition".into());
                    }
                    page_depth = None;
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || page_depth.is_some() || !has_margin {
        return Err("Incomplete HWPX page definition".into());
    }
    page.ok_or_else(|| "Missing HWPX page definition".into())
}

pub(crate) fn compare_section(source: &[u8], target: &[u8]) -> Result<(), String> {
    if native_page(source)? != xml_page(target)? {
        return Err("HWP and HWPX page settings differ".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn page_settings_detect_landscape_margin_and_unverified_binding() {
        let mut native = ((40u32 << 20) | 0x49).to_le_bytes().to_vec();
        for value in [59528u32, 84188, 5104, 5104, 4252, 4252, 100, 200, 300, 1] {
            native.extend_from_slice(&value.to_le_bytes());
        }
        let xml = r#"<s><pagePr landscape="NARROWLY" width="59528" height="84188" gutterType="LEFT_ONLY"><margin left="5104" right="5104" top="4252" bottom="4252" header="100" footer="200" gutter="300"/></pagePr></s>"#;
        compare_section(&native, xml.as_bytes()).unwrap();
        assert!(compare_section(
            &native,
            xml.replace("footer=\"200\"", "footer=\"201\"").as_bytes()
        )
        .is_err());
        assert!(compare_section(&native, xml.replace("NARROWLY", "WIDELY").as_bytes()).is_err());
        native[40..44].copy_from_slice(&3u32.to_le_bytes());
        assert!(compare_section(&native, xml.as_bytes()).is_err());
        compare_section(&native, xml.replace("LEFT_ONLY", "LEFT_RIGHT").as_bytes()).unwrap();
        native[40..44].copy_from_slice(&5u32.to_le_bytes());
        assert!(
            compare_section(&native, xml.replace("LEFT_ONLY", "LEFT_RIGHT").as_bytes()).is_err()
        );
    }
}
