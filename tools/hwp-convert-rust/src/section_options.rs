//! Restore per-section settings that the shared HWPX encoder defaults.
use crate::paragraph_audit::{attribute, id, records};
use quick_xml::{events::Event, Reader};

#[derive(Debug, Clone, Copy)]
pub(crate) struct Options {
    gap: u16,
    outline: u16,
    flags: u32,
    page: u16,
    facing: bool,
}

impl Options {
    pub(crate) fn needs_patch(self) -> bool {
        self.facing
            || self.gap != 1134
            || self.outline != 1
            || self.page != 0
            || self.parity() != "BOTH"
    }
    fn parity(self) -> &'static str {
        match (self.flags >> 20) & 3 {
            1 => "EVEN",
            2 => "ODD",
            _ => "BOTH",
        }
    }
}

pub(crate) fn source(bytes: &[u8]) -> Result<Options, String> {
    let mut options = None;
    let mut facing = false;
    for (tag, p) in records(bytes)? {
        if tag == 0x49 && p.len() == 40 {
            facing = p[36] & 2 != 0;
        }
        if tag != 0x47 || !p.starts_with(b"dces") {
            continue;
        }
        if p.len() < 28 || options.is_some() {
            return Err("Missing or ambiguous HWP section options".into());
        }
        let flags = u32::from_le_bytes(p[4..8].try_into().unwrap());
        let parity = (flags >> 20) & 3;
        if (!crate::master::grid_flag(p)
            && (flags & !0x0038_0027 != 0 || p[10..14].iter().any(|&v| v != 0)))
            || parity == 3
        {
            return Err("Unverified HWP section flags".into());
        }
        // Two native multi-section fixtures explicitly label each odd/even
        // start. A nonzero page with parity, and legacy raw 1 (ambiguous
        // restart vs continuation), have no such independent evidence.
        let page = u16::from_le_bytes([p[20], p[21]]);
        if page == 1 || (parity != 0 && page != 0) || p[22..28].iter().any(|&v| v != 0) {
            return Err("Unverified HWP section start numbers".into());
        }
        let gap = u16::from_le_bytes([p[8], p[9]]);
        if gap > i16::MAX as u16 {
            return Err("Negative HWP section gap".into());
        }
        options = Some(Options {
            flags,
            gap,
            page,
            facing: false,
            outline: u16::from_le_bytes([p[18], p[19]]),
        });
    }
    let mut result = options.ok_or("Missing HWP section options")?;
    result.facing = facing;
    Ok(result)
}

pub(crate) fn process(xml: &[u8], want: Options, repair: bool) -> Result<Vec<u8>, String> {
    let mut reader = Reader::from_reader(xml);
    let (mut depth, mut section, mut seen, mut visible) = (0usize, None, false, false);
    let mut edits = Vec::new();
    let mut start = false;
    loop {
        let at = reader.buffer_position() as usize;
        let event = reader
            .read_event()
            .map_err(|_| "Invalid HWPX section definition")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                if e.local_name().as_ref() == "secPr" {
                    if empty || seen {
                        return Err("Duplicate or empty section definition".into());
                    }
                    seen = true;
                    section = Some(depth);
                    let gap = id(e, "spaceColumns")?;
                    let outline = id(e, "outlineShapeIDRef")?;
                    if repair {
                        if gap != 1134 || outline != 1 {
                            return Err("Unexpected section defaults".into());
                        }
                        let values = [
                            ("spaceColumns", want.gap.to_string()),
                            ("outlineShapeIDRef", want.outline.to_string()),
                        ];
                        edits.push((
                            at,
                            reader.buffer_position() as usize,
                            crate::table_placement_patch::rewrite(e, &values, false)?,
                        ));
                    } else if gap != u32::from(want.gap) || outline != u32::from(want.outline) {
                        return Err("HWPX section gap or outline reference differs".into());
                    }
                } else if e.local_name().as_ref() == "pagePr" && repair && want.facing {
                    if empty
                        || section.map(|d| d + 1) != Some(depth)
                        || attribute(e, "gutterType")? != "LEFT_ONLY"
                    {
                        return Err("Unexpected page binding defaults".into());
                    }
                    let values = [("gutterType", "LEFT_RIGHT".to_owned())];
                    edits.push((
                        at,
                        reader.buffer_position() as usize,
                        crate::table_placement_patch::rewrite(e, &values, false)?,
                    ));
                } else if e.local_name().as_ref() == "startNum" {
                    if start || !empty || section.map(|d| d + 1) != Some(depth) {
                        return Err("Invalid HWPX start numbers".into());
                    }
                    start = true;
                    for key in ["pic", "tbl", "equation"] {
                        if id(e, key)? != 0 {
                            return Err("Unexpected HWPX object start number".into());
                        }
                    }
                    let parity = attribute(e, "pageStartsOn")?;
                    let page = id(e, "page")?;
                    if repair {
                        if parity != "BOTH" || page != 0 {
                            return Err("Unexpected section numbering defaults".into());
                        }
                        let values = [
                            ("pageStartsOn", want.parity().to_owned()),
                            ("page", want.page.to_string()),
                        ];
                        edits.push((
                            at,
                            reader.buffer_position() as usize,
                            crate::table_placement_patch::rewrite(e, &values, true)?,
                        ));
                    } else if parity != want.parity() || page != u32::from(want.page) {
                        return Err("HWPX section start number or parity differs".into());
                    }
                } else if e.local_name().as_ref() == "visibility" {
                    if visible || !empty || section.map(|d| d + 1) != Some(depth) {
                        return Err("Invalid HWPX section visibility".into());
                    }
                    visible = true;
                    for (bit, key) in [
                        (0, "hideFirstHeader"),
                        (1, "hideFirstFooter"),
                        (2, "hideFirstMasterPage"),
                        (5, "hideFirstPageNum"),
                        (19, "hideFirstEmptyLine"),
                    ] {
                        if id(e, key)? != ((want.flags >> bit) & 1) {
                            return Err(format!("HWPX {key} differs"));
                        }
                    }
                    if attribute(e, "border")? != "SHOW_ALL"
                        || attribute(e, "fill")? != "SHOW_ALL"
                        || id(e, "showLineNumber")? != 0
                    {
                        return Err("Unverified section visibility mode".into());
                    }
                }
                if !empty {
                    depth += 1;
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid HWPX section nesting")?;
                if e.local_name().as_ref() == "secPr" && section.take() != Some(depth) {
                    return Err("Invalid HWPX section root".into());
                }
            }
            Event::DocType(_) => return Err("Section DTD is not permitted".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if section.is_some() || !seen || !visible || !start || depth != 0 {
        return Err("Incomplete HWPX section options".into());
    }
    let mut output = Vec::new();
    let mut cursor = 0;
    for (a, b, replacement) in edits {
        output.extend_from_slice(&xml[cursor..a]);
        output.extend_from_slice(&replacement);
        cursor = b;
    }
    if repair {
        output.extend_from_slice(&xml[cursor..]);
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn checks_section_visibility_and_restores_outline_and_spacing() {
        let xml=br#"<secPr spaceColumns="1134" outlineShapeIDRef="1"><startNum pageStartsOn="BOTH" page="0" pic="0" tbl="0" equation="0"/><visibility hideFirstHeader="1" hideFirstFooter="1" hideFirstMasterPage="0" hideFirstPageNum="0" hideFirstEmptyLine="1" showLineNumber="0" border="SHOW_ALL" fill="SHOW_ALL"/></secPr>"#;
        let expected = Options {
            gap: 1150,
            outline: 3,
            flags: 0x80003,
            page: 0,
            facing: false,
        };
        assert!(process(xml, expected, false).is_err());
        let out = process(xml, expected, true).unwrap();
        process(&out, expected, false).unwrap();
        for bit in [0, 1, 2, 5, 19, 20, 21] {
            let other = Options {
                flags: expected.flags ^ (1 << bit),
                ..expected
            };
            assert!(process(&out, other, false).is_err());
            if bit >= 20 {
                process(&process(xml, other, true).unwrap(), other, false).unwrap();
            }
        }
        let numbered = Options {
            page: 9,
            ..expected
        };
        let numbered_xml = process(xml, numbered, true).unwrap();
        process(&numbered_xml, numbered, false).unwrap();
        assert!(process(&numbered_xml, expected, false).is_err());
        assert!(process(&[&out[..], &out[..]].concat(), expected, false).is_err());
    }

    #[test]
    fn rejects_ambiguous_start_numbers_and_unknown_section_flags() {
        let mut p = [0u8; 32];
        p[..4].copy_from_slice(&(0x47u32 | (28 << 20)).to_le_bytes());
        p[4..8].copy_from_slice(b"dces");
        for (bits, page, accepted) in [
            (0u32, 0u16, true),
            (0, 5, true),
            (1, 0, true),
            (2, 0, true),
            (3, 0, false),
            (2, 2, false),
            (0, 1, false),
            (4, 0, false),
        ] {
            p[8..12].copy_from_slice(&(bits << 20).to_le_bytes());
            p[24..26].copy_from_slice(&page.to_le_bytes());
            assert_eq!(source(&p).is_ok(), accepted);
        }
        p[8..12].fill(0);
        p[14] = 1;
        assert!(source(&p).is_err());
        p[14] = 0;
        p[26] = 1;
        assert!(source(&p).is_err());
        assert!(source(&p[..30]).is_err());
    }
}
