//! Preserve simple dynamic fields as native HWPX controls, without evaluating
//! them. A field occupies eight UTF-16 positions at each boundary in HWP5.
//! Using offsets in the flattened text silently applies the wrong typeface.
use crate::paragraph_audit::leveled;
use quick_xml::{events::Event, Reader};
use std::collections::{BTreeMap, HashSet};
use std::fmt::Write;

pub(crate) const TYPES: [(&str, &str); 3] = [
    ("0x25757372", "%usr"),
    ("0x25646474", "%ddt"),
    ("0x25647465", "%dte"),
];
pub(crate) const LIMIT: usize = 4096;
const XML_LIMIT: usize = 16 * 1024 * 1024;
const USER_KEYS: [&str; 8] = [
    "$UserName",
    "$Company",
    "$Department",
    "$Position",
    "$OfficeTelephone",
    "$OfficeAddress",
    "$HomeAddress",
    "$HomeTelephone",
];

fn integer(bytes: &[u8]) -> u32 {
    u32::from_le_bytes(bytes[..4].try_into().unwrap())
}

fn decode(bytes: &[u8]) -> Result<String, String> {
    let words = bytes
        .chunks_exact(2)
        .map(|p| u16::from_le_bytes([p[0], p[1]]));
    char::decode_utf16(words)
        .collect::<Result<String, _>>()
        .map_err(|_| "Invalid UTF-16 or split surrogate in field".into())
}

fn date_format(command: &str) -> Result<&'static str, String> {
    // Do not interpret arbitrary command strings. Only verified Korean date masks.
    match command {
        ":1년 2월 3일;만든 날짜" | ":1년 2월 3일" | "\\:1년 2월 3일;0;" => {
            Ok("YYYY년 M월 D일")
        }
        ":1년 2월 3일 (6);만든 날짜" | "\\:1년 2월 3일 (6);0;" => {
            Ok("YYYY년 M월 D일 (E)")
        }
        ":!년 2월 3일;만든 날짜" => Ok("YY년 M월 D일"),
        r"\:1年 2月 3日;0;" => Ok("YYYY年 M月 D日"),
        _ => Err("Unsupported HWP date mask".into()),
    }
}

struct Field {
    marker: u16,
    kind: u32,
    id: u32,
    begin: String,
    end: String,
    hint: Option<(String, bool)>,
}

fn header(b: &[u8]) -> Result<Field, String> {
    if b.len() < 19 || b.len() > 275 || b[4..9] != [0, 0, 0, 0, 8] {
        return Err("Unsupported automatic field state".into());
    }
    let end = 11 + 2 * usize::from(u16::from_le_bytes([b[9], b[10]]));
    if end + 8 != b.len() || b[end + 4..] != [0; 4] || integer(&b[end..]) == 0 {
        return Err("Invalid automatic field length or identity".into());
    }
    let id = integer(&b[end..]);
    let kind = integer(b);
    let command = decode(&b[11..end])?;
    let (name, count, params) = match &b[..4] {
        b"rsu%" if USER_KEYS.contains(&command.as_str()) => (
            "USER_INFO",
            3,
            format!(r#"<hp:stringParam name="Category">{command}</hp:stringParam>"#),
        ),
        b"tdd%" | b"etd%" => {
            let mask = date_format(&command)?;
            let name = if &b[..4] == b"tdd%" {
                "DOC_DATE"
            } else {
                "DATE"
            };
            (
                name,
                4,
                format!(
                    r#"<hp:stringParam name="DateNation">KOR</hp:stringParam><hp:stringParam name="DateFormat">{mask}</hp:stringParam>"#
                ),
            )
        }
        _ => return Err("Unverified automatic field command".into()),
    };
    // The command is a member of an exact, XML-safe allowlist above.
    let begin = format!(
        concat!(
            r#"<hp:ctrl><hp:fieldBegin id="{}" type="{}" name="" editable="1" dirty="0" zorder="-1" fieldid="{}" metaTag="">"#,
            r#"<hp:parameters cnt="{}" name=""><hp:integerParam name="Prop">8</hp:integerParam>"#,
            r#"<hp:stringParam name="Command">{}</hp:stringParam>{}</hp:parameters></hp:fieldBegin></hp:ctrl>"#
        ),
        id, name, kind, count, command, params
    );
    let end = format!(r#"<hp:ctrl><hp:fieldEnd beginIDRef="{id}" fieldid="{kind}"/></hp:ctrl>"#);
    Ok(Field {
        marker: 3,
        kind,
        id,
        begin,
        end,
        hint: None,
    })
}

// Blank click-here templates have a different header from previously filled
// fields. Accept only literal prompts with the exact Hancom parameter lengths,
// no data-binding suffix and a matching, separately stored field name.
pub(crate) fn is_prompt(b: &[u8]) -> bool {
    b.starts_with(b"klc%\x01\0\0\0")
}

fn prompt(b: &[u8], meta: Option<&[u8]>) -> Result<Field, String> {
    if !is_prompt(b) || b.len() < 19 || b.len() > 16384 || b[8] != 9 {
        return Err("Invalid click prompt header or name".into());
    }
    let end = 11 + 2 * usize::from(u16::from_le_bytes([b[9], b[10]]));
    if end + 8 != b.len() || b[end + 4..] != [0; 4] || integer(&b[end..]) == 0 {
        return Err("Invalid click prompt identity or length".into());
    }
    let id = integer(&b[end..]);
    let kind = integer(b);
    let mut command = decode(&b[11..end])?;
    let name = match meta {
        Some(data)
            if (12..=4108).contains(&data.len())
                && data.starts_with(&[0x1b, 2, 1, 0, 0, 0, 0, 0x40, 1, 0])
                && data.len() == 12 + 2 * usize::from(u16::from_le_bytes([data[10], data[11]])) =>
        {
            decode(&data[12..])?
        }
        Some(_) => return Err("Invalid click prompt name record".into()),
        None => String::new(),
    };
    if command
        .chars()
        .chain(name.chars())
        .any(|c| c.is_control() || matches!(c, '\u{fffe}' | '\u{ffff}'))
    {
        return Err("Invalid click prompt character".into());
    }
    // Older blank templates store a literal Korean hint, optionally followed
    // by a help string. Neither part can contain a command or data binding.
    let mut help = String::new();
    if let Some(literal) = command.strip_suffix(';') {
        let plain = |s: &str| {
            !s.is_empty()
                && s.chars().count() <= 256
                && s.chars().any(|c| ('가'..='힣').contains(&c))
                && s.chars().all(|c| {
                    ('가'..='힣').contains(&c)
                        || ('一'..='鿿').contains(&c)
                        || matches!(c, ' ' | '.' | ',' | '(' | ')')
                })
        };
        let hint = if let Some((hint, value)) = literal.split_once(';') {
            if !plain(value) {
                return Err("Invalid legacy prompt help".into());
            }
            help = value.to_owned();
            hint
        } else {
            literal
        };
        if !plain(hint) {
            return Err("Invalid legacy click prompt".into());
        }
        let body = format!(
            "Direction:wstring:{}:{hint} HelpState:wstring:{}:{help}  ",
            hint.encode_utf16().count(),
            help.encode_utf16().count()
        );
        command = format!("Clickhere:set:{}:{body}", body.encode_utf16().count() - 1);
    }
    if meta.is_none() && help.is_empty() {
        return Err("Missing click prompt name".into());
    }
    let (total, body) = command
        .strip_prefix("Clickhere:set:")
        .and_then(|s| s.split_once(':'))
        .ok_or("Unknown click prompt instruction")?;
    let (size, hint) = body
        .strip_prefix("Direction:wstring:")
        .and_then(|s| {
            s.strip_suffix(&format!(
                " HelpState:wstring:{}:{help}  ",
                help.encode_utf16().count()
            ))
        })
        .and_then(|s| s.split_once(':'))
        .ok_or("Unverified click prompt suffix")?;
    if hint.is_empty()
        || total != (body.encode_utf16().count() - 1).to_string()
        || size != hint.encode_utf16().count().to_string()
        || hint.contains(" XML:set:")
    {
        return Err("Click prompt lengths or bindings are not supported".into());
    }
    use quick_xml::escape::escape;
    let count = if help.is_empty() { 3 } else { 4 };
    let extra = if help.is_empty() {
        String::new()
    } else {
        format!(
            r#"<hp:stringParam name="HelpState">{}</hp:stringParam>"#,
            escape(&help)
        )
    };
    let begin = format!(
        concat!(
            r#"<hp:ctrl><hp:fieldBegin id="{}" type="CLICK_HERE" name="{}" editable="1" dirty="0" zorder="-1" fieldid="{}" metaTag="">"#,
            r#"<hp:parameters cnt="{}" name=""><hp:integerParam name="Prop">9</hp:integerParam>"#,
            r#"<hp:stringParam name="Command">{}</hp:stringParam><hp:stringParam name="Direction">{}</hp:stringParam>"#,
            "{}</hp:parameters></hp:fieldBegin></hp:ctrl>"
        ),
        id,
        escape(&name),
        kind,
        count,
        escape(&command),
        escape(hint),
        extra
    );
    let end = format!(r#"<hp:ctrl><hp:fieldEnd beginIDRef="{id}" fieldid="{kind}"/></hp:ctrl>"#);
    Ok(Field {
        marker: 3,
        kind,
        id,
        begin,
        end,
        hint: Some((hint.to_owned(), !help.is_empty())),
    })
}

// Marker outside the supported document character repertoire. Keep the
// separately audited definition of this section and its initial columns.
const SECTION: &str = "\u{1f}SECTION\u{1f}";
pub(crate) type Paragraphs = BTreeMap<usize, String>;

fn render(p: &[u8], text: &[u8], runs: &[u8], fields: &[Field]) -> Result<String, String> {
    if p.len() != 24
        || text.len() % 2 != 0
        || !text.ends_with(&[13, 0])
        || text.len() > 512 * 1024
        || (integer(p) & 0x7fff_ffff) as usize != text.len() / 2
        || runs.is_empty()
        || runs.len() != usize::from(u16::from_le_bytes([p[12], p[13]])) * 8
        || integer(runs) != 0
    {
        return Err("Invalid automatic field paragraph".into());
    }
    let mut selected = 0;
    let mut display_start = 0usize;
    let mut open = false;
    let mut xml = String::new();
    let mut parts = runs.chunks_exact(8).peekable();
    while let Some(run) = parts.next() {
        let mut offset = integer(run) as usize;
        let limit = parts.peek().map_or(text.len() / 2, |r| integer(r) as usize);
        if offset >= limit || limit > text.len() / 2 {
            return Err("Invalid field style position".into());
        }
        write!(xml, r#"<hp:run charPrIDRef="{}">"#, integer(&run[4..])).unwrap();
        let mut start = offset;
        let mut last_text = false;
        while offset < limit {
            let code = u16::from_le_bytes([text[offset * 2], text[offset * 2 + 1]]);
            if code >= 32 {
                offset += 1;
                continue;
            }
            if start < offset {
                let s = decode(&text[start * 2..offset * 2])?;
                write!(xml, "<hp:t>{}</hp:t>", quick_xml::escape::escape(&s)).unwrap();
                last_text = true;
            }
            if code == 13 && offset + 1 == text.len() / 2 {
                offset += 1;
            } else {
                if offset + 8 > limit || open != (code == 4) {
                    return Err("Split or nested inline marker".into());
                }
                let marker = &text[offset * 2..offset * 2 + 16];
                if offset == 0
                    && code == 2
                    && limit >= 16
                    && text.starts_with(
                        b"\x02\0dces\0\0\0\0\0\0\0\0\x02\0\x02\0dloc\0\0\0\0\0\0\0\0\x02\0",
                    )
                {
                    xml.push_str(SECTION);
                    offset += 16;
                    start = offset;
                    continue;
                }
                if code == 9 && marker[6..] == [0, 1, 0, 0, 0, 0, 0, 0, 9, 0] {
                    let w = integer(&marker[2..]);
                    if w > 1_000_000 {
                        return Err("Invalid tab width in field paragraph".into());
                    }
                    write!(
                        xml,
                        r#"<hp:t><hp:tab width="{w}" leader="0" type="1"/></hp:t>"#
                    )
                    .unwrap();
                    offset += 8;
                    start = offset;
                    last_text = true;
                    continue;
                }
                let field = fields
                    .get(selected)
                    .ok_or("Missing automatic field header")?;
                if let (true, Some((hint, with_help))) = (open, &field.hint) {
                    let end = if *with_help {
                        b"\x04\0klc%\x01\0\0\0\0\0\0\0\x04\0"
                    } else {
                        b"\x04\0klc\x09\x01\0\0\0\0\0\0\0\x04\0"
                    };
                    if marker != end || decode(&text[display_start..offset * 2])? != *hint {
                        return Err("Click prompt display or terminator differs".into());
                    }
                } else if open
                    && field.marker == 3
                    && matches!(&field.kind.to_le_bytes(), b"rsu%" | b"tdd%" | b"etd%")
                    && marker[..2] == [4, 0]
                    && marker[2..5] == field.kind.to_le_bytes()[..3]
                    && marker[5] == 8
                    && marker[6..14] == [0; 8]
                    && marker[14..] == [4, 0]
                {
                    // Older automatic field terminators store the property byte
                    // in place of '%' while the complete start ID still matches.
                } else if code != (if open { 4 } else { field.marker })
                    || integer(&marker[2..]) != field.kind
                    || marker[6..14] != [0; 8]
                    || marker[14..] != marker[..2]
                {
                    return Err("Automatic field markers differ from headers".into());
                }
                if open {
                    xml.push_str(&field.end);
                    selected += 1;
                } else {
                    display_start = offset * 2 + 16;
                    xml.push_str(&field.begin);
                }
                last_text = false;
                if field.marker == 3 {
                    open = !open;
                } else {
                    selected += 1;
                }
                offset += 8;
            }
            start = offset;
        }
        if start < limit {
            let s = decode(&text[start * 2..limit * 2])?;
            write!(xml, "<hp:t>{}</hp:t>", quick_xml::escape::escape(&s)).unwrap();
        } else if !last_text && limit == text.len() / 2 {
            xml.push_str("<hp:t/>");
        }
        xml.push_str("</hp:run>");
    }
    if open || selected != fields.len() {
        return Err("Unmatched automatic field".into());
    }
    Ok(xml)
}

pub(crate) fn source(
    body: &[u8],
    ids: &mut HashSet<u32>,
    marks: &mut usize,
) -> Result<Paragraphs, String> {
    let records = leveled(body)?;
    let mut output = BTreeMap::new();
    let mut total = 0usize;
    let mut para = 0usize;
    let mut i = 0;
    let automatic = |b: &[u8]| {
        is_prompt(b) || b.starts_with(b"rsu%") || b.starts_with(b"tdd%") || b.starts_with(b"etd%")
    };
    while i < records.len() {
        let (tag, depth, p) = records[i];
        i += 1;
        if tag != 0x42 {
            if tag == 0x47 && (automatic(p) || crate::inline_marks::supported(p)) {
                return Err("Orphan automatic field header".into());
            }
            continue;
        }
        let start = i;
        let mut fields = Vec::new();
        while i < records.len() && records[i].0 != 0x42 {
            let (id, level, b) = records[i];
            if id == 0x47 && automatic(b) {
                if ids.len() >= LIMIT || level != depth + 1 {
                    return Err("Automatic field nesting or count limit".into());
                }
                let f = if is_prompt(b) {
                    match records.get(i + 1) {
                        Some(&(0x57, inner, meta)) if inner == level + 1 => prompt(b, Some(meta))?,
                        Some(&(0x42, 0, _))
                            if level == 1
                                && b.ends_with(&[0; 4])
                                && b.len() >= 21
                                && &b[b.len() - 10..b.len() - 8] == b";\0" =>
                        {
                            prompt(b, None)?
                        }
                        _ => return Err("Missing click prompt name".into()),
                    }
                } else {
                    header(b)?
                };
                if !ids.insert(f.id) {
                    return Err("Duplicate automatic field identity".into());
                }
                fields.push(f);
            } else if id == 0x47 && crate::inline_marks::supported(b) {
                if level != depth + 1 || *marks >= LIMIT {
                    return Err("Inline mark count or depth limit".into());
                }
                *marks += 1;
                let data = match records.get(i + 1) {
                    Some(&(0x57, inner, bytes)) if inner == level + 1 => Some(bytes),
                    _ => None,
                };
                let (marker, begin) = crate::inline_marks::render(b, data)?;
                fields.push(Field {
                    marker,
                    kind: integer(b),
                    id: 0,
                    begin,
                    end: String::new(),
                    hint: None,
                });
            }
            i += 1;
        }
        if !fields.is_empty() {
            let mut text = None;
            let mut styles = None;
            for (j, &(tag, level, b)) in records[start..i].iter().enumerate() {
                match tag {
                    0x43 if level == depth + 1 && text.is_none() => text = Some(b),
                    0x44 if level == depth + 1 && styles.is_none() => styles = Some(b),
                    0x45 if level == depth + 1 => {}
                    0x47 if automatic(b) || crate::inline_marks::supported(b) => {}
                    0x47 if para == 0 && (b.starts_with(b"dces") || b.starts_with(b"dloc")) => {}
                    0x49..=0x4b if para == 0 && level == 2 => {}
                    0x57 if j > 0
                        && records[start + j - 1].0 == 0x47
                        && level == depth + 2
                        && (records[start + j - 1].2 == b"mkob"
                            || is_prompt(records[start + j - 1].2)) => {}
                    0x48 if level <= depth => {} // next table cell
                    _ => return Err("Unexpected record in automatic field paragraph".into()),
                }
            }
            let value = render(
                p,
                text.ok_or("Missing field text")?,
                styles.ok_or("Missing field styles")?,
                &fields,
            )?;
            total += value.len();
            if total > XML_LIMIT {
                return Err("Field XML limit exceeded".into());
            }
            output.insert(para, value);
        }
        para += 1;
    }
    Ok(output)
}

// We can rebuild plain runs because both original text and charPr offsets are
// available. Reject a mixed-content run rather than erase other controls.
pub(crate) fn process(xml: &[u8], expected: &Paragraphs, repair: bool) -> Result<Vec<u8>, String> {
    let mut reader = Reader::from_reader(xml);
    let mut out = Vec::new();
    let mut cursor = 0;
    let mut index = 0usize;
    let mut found = 0;
    let mut active: Option<(usize, usize, &String)> = None;
    let mut depth = 0usize;
    let mut leading = None;
    let mut prefix = None;
    let mut in_sec = false;
    loop {
        let pos = reader.buffer_position() as usize;
        let event = reader
            .read_event()
            .map_err(|_| "Invalid section XML for field")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                let local = e.local_name();
                if let Some((_, d, value)) = active {
                    let level = depth
                        .checked_sub(d)
                        .ok_or("Invalid inline mark hierarchy")?;
                    let tag = e.name();
                    let tag = tag.as_ref();
                    if tag == "hp:secPr" {
                        if index != 1
                            || level != 1
                            || leading.is_some()
                            || !value.contains(SECTION)
                            || empty
                        {
                            return Err("Unexpected section inside inline mark".into());
                        }
                        leading = Some(pos);
                        in_sec = true;
                    }
                    if tag == "hp:colPr" && leading.is_some() && prefix.is_none() {
                        if level != 2 || !empty || in_sec {
                            return Err("Unexpected inline column style".into());
                        }
                        prefix = Some(0);
                    }
                    let projected_prompt = value.contains("type=\"CLICK_HERE\"")
                        && matches!(
                            (level, tag),
                            (2, "hp:fieldBegin" | "hp:fieldEnd")
                                | (3, "hp:parameters")
                                | (4, "hp:integerParam" | "hp:stringParam")
                        );
                    if local.as_ref() == "p"
                        || (repair
                            && !in_sec
                            && !projected_prompt
                            && !matches!(
                                (level, tag),
                                (0, "hp:run")
                                    | (1, "hp:t" | "hp:ctrl" | "hp:compose" | "hp:dutmal")
                                    | (
                                        2,
                                        "hp:tab"
                                            | "hp:colPr"
                                            | "hp:charPr"
                                            | "hp:mainText"
                                            | "hp:subText"
                                            | "hp:indexmark"
                                            | "hp:bookmark"
                                            | "hp:autoNum"
                                    )
                                    | (3, "hp:firstKey" | "hp:secondKey" | "hp:autoNumFormat")
                            ))
                    {
                        return Err("Unverified mixed content in inline paragraph".into());
                    }
                } else if local.as_ref() == "p" {
                    if let Some(value) = expected.get(&index) {
                        if empty || e.name().as_ref() != "hp:p" {
                            return Err("Missing automatic field paragraph".into());
                        }
                        active = Some((reader.buffer_position() as usize, depth + 1, value));
                    }
                    index += 1;
                } else if matches!(
                    local.as_ref(),
                    "fieldBegin"
                        | "fieldEnd"
                        | "compose"
                        | "dutmal"
                        | "indexmark"
                        | "bookmark"
                        | "autoNum"
                ) {
                    return Err("Other fields cannot be mixed with automatic fields".into());
                }
                if !empty {
                    depth += 1;
                    if depth > 128 {
                        return Err("Excessive field XML depth".into());
                    }
                }
            }
            Event::End(e) => {
                if let Some((begin, d, value)) = active {
                    if e.name().as_ref() == "hp:secPr" {
                        in_sec = false;
                    }
                    if prefix == Some(0) && e.name().as_ref() == "hp:ctrl" {
                        prefix = Some(reader.buffer_position() as usize);
                    }
                    if depth == d {
                        if e.name().as_ref() != "hp:p" {
                            return Err("Unmatched field paragraph".into());
                        }
                        let resolved;
                        let bytes = if value.contains(SECTION) {
                            let section = leading
                                .take()
                                .zip(prefix.take())
                                .and_then(|(a, b)| xml.get(a..b))
                                .ok_or("Missing section and column prefix")?;
                            let section = std::str::from_utf8(section)
                                .map_err(|_| "Invalid section encoding")?;
                            if !section.contains("</hp:secPr><hp:ctrl><hp:colPr ")
                                || !section.ends_with("/></hp:ctrl>")
                            {
                                return Err("Ambiguous inline section properties".into());
                            }
                            resolved = value.replacen(SECTION, section, 1);
                            resolved.as_bytes()
                        } else {
                            value.as_bytes()
                        };
                        if repair {
                            out.extend_from_slice(&xml[cursor..begin]);
                            out.extend_from_slice(bytes);
                            cursor = pos;
                        } else if &xml[begin..pos] != bytes {
                            return Err(
                                "Automatic field order, text, settings or style changed".into()
                            );
                        }
                        found += 1;
                        active = None;
                    }
                }
                depth = depth
                    .checked_sub(1)
                    .ok_or("Invalid automatic field nesting")?;
            }
            Event::DocType(_) => return Err("Unexpected DTD in field XML".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if found != expected.len() || active.is_some() || depth != 0 {
        return Err("Incomplete automatic field conversion".into());
    }
    if repair {
        out.extend_from_slice(&xml[cursor..]);
    }
    Ok(out)
}
#[cfg(test)]
mod tests {
    use super::*;

    fn tag(out: &mut Vec<u8>, tag: u32, level: u32, payload: &[u8]) {
        let start = tag | (level << 10) | ((payload.len() as u32) << 20);
        out.extend(start.to_le_bytes());
        out.extend(payload);
    }
    fn definition(name: &[u8; 4], id: u32, cmd: &str) -> Vec<u8> {
        let mut h = name.to_vec();
        h.extend([0, 0, 0, 0, 8]);
        h.extend((cmd.encode_utf16().count() as u16).to_le_bytes());
        h.extend(cmd.encode_utf16().flat_map(u16::to_le_bytes));
        h.extend(id.to_le_bytes());
        h.extend([0; 4]);
        h
    }
    fn fixture() -> Vec<u8> {
        let mut body = Vec::new();
        let mut text = Vec::new();
        let mut runs = Vec::new();
        let fields = [
            definition(b"rsu%", 7, "$Position"),
            definition(b"tdd%", 8, ":1년 2월 3일;만든 날짜"),
        ];
        for (i, field) in fields.iter().enumerate() {
            for marker in [3, 4] {
                runs.extend(((text.len() / 2) as u32).to_le_bytes());
                runs.extend(0u32.to_le_bytes());
                text.extend([marker, 0]);
                text.extend(&field[..4]);
                text.extend([0; 8]);
                text.extend([marker, 0]);
                if i == 1 && marker == 3 {
                    runs.extend(((text.len() / 2) as u32).to_le_bytes());
                    runs.extend(9u32.to_le_bytes());
                    text.extend("날짜 & 🗓".encode_utf16().flat_map(u16::to_le_bytes));
                }
            }
        }
        text.extend([13, 0]);
        let mut p = [0u8; 24];
        p[0] = (text.len() / 2) as u8;
        p[12] = (runs.len() / 8) as u8;
        tag(&mut body, 0x42, 2, &p);
        tag(&mut body, 0x43, 3, &text);
        tag(&mut body, 0x44, 3, &runs);
        for b in fields {
            tag(&mut body, 0x47, 3, &b);
        }
        body
    }

    #[test]
    fn validates_prompt_lengths_escape_and_legacy_literal_only() {
        let mut name = vec![0x1b, 2, 1, 0, 0, 0, 0, 0x40, 1, 0, 1, 0, b'&', 0];
        let header = |cmd: &str| {
            let mut bytes = definition(b"klc%", 77, cmd);
            bytes[4] = 1;
            bytes[8] = 9;
            bytes
        };
        let legacy = prompt(&header("이름 입력;"), Some(&name)).unwrap();
        let body = "Direction:wstring:5:이름 입력 HelpState:wstring:0:  ";
        let exact = format!("Clickhere:set:{}:{body}", body.encode_utf16().count() - 1);
        let current = prompt(&header(&exact), Some(&name)).unwrap();
        assert!(current.begin.contains("name=\"&amp;\""));
        assert_eq!(legacy.begin, current.begin);
        let dual = prompt(&header("입력(例);도움말.;"), Some(&name)).unwrap();
        assert!(dual
            .begin
            .contains(r#"name="HelpState">도움말.</hp:stringParam>"#));
        assert!(dual.begin.contains("HelpState:wstring:4:도움말."));
        assert!(prompt(&header("입력;도움말.;"), None).is_ok());
        assert!(prompt(&header("입력;도움말.;"), Some(&[])).is_err());
        assert!(prompt(&header("입력;"), None).is_err());
        assert!(prompt(&header(&exact), None).is_err());
        assert!(prompt(&header("입력;도움;메모;"), Some(&name)).is_err());
        for bad in [
            "a;",
            "문서;;",
            "이름:입력;",
            "이름 XML:set:3;",
            "이름\n;",
            "Clickhere:set:3:Direction:wstring:1:x",
        ] {
            assert!(prompt(&header(bad), Some(&name)).is_err());
        }
        name[10] = 2;
        assert!(prompt(&header(&exact), Some(&name)).is_err());
    }

    #[test]
    fn preserves_empty_and_styled_fields_by_wire_position() {
        let mut ids = HashSet::new();
        let values = source(&fixture(), &mut ids, &mut 0).unwrap();
        assert_eq!(ids.len(), 2);
        let projected = br#"<hp:p><hp:run charPrIDRef="0"><hp:t>text</hp:t></hp:run></hp:p>"#;
        let bytes = process(projected, &values, true).unwrap();
        process(&bytes, &values, false).unwrap();
        let xml = String::from_utf8(bytes).unwrap();
        assert!(xml.contains("YYYY년 M월 D일"));
        assert!(xml.contains("USER_INFO"));
        assert!(xml.contains(r#"charPrIDRef="9"><hp:t>날짜 &amp; 🗓"#));
        for (key, bad) in [
            ("DOC_DATE", "DATE"),
            ("Position", "Department"),
            ("YYYY", "YY"),
            ("beginIDRef=\"8\"", "beginIDRef=\"7\""),
            ("날짜", "이름"),
            ("charPrIDRef=\"9\"", "charPrIDRef=\"3\""),
        ] {
            assert!(process(xml.replace(key, bad).as_bytes(), &values, false).is_err());
        }
        assert!(process(b"<hp:p><hp:run><hp:pic/></hp:run></hp:p>", &values, true).is_err());
        assert!(source(&fixture(), &mut ids, &mut 0).is_err());
    }

    #[test]
    fn legacy_auto_field_end_requires_matching_kind_and_verified_property() {
        let mut data = fixture();
        let end = data.windows(6).position(|b| b == b"\x04\0tdd%").unwrap();
        data[end + 5] = 8;
        assert!(source(&data, &mut HashSet::new(), &mut 0).is_ok());
        for (offset, value) in [(2, b'x'), (5, 7), (6, 1), (14, 3)] {
            let mut bad = data.clone();
            bad[end + offset] = value;
            assert!(source(&bad, &mut HashSet::new(), &mut 0).is_err());
        }
    }

    #[test]
    fn blocks_noncanonical_commands_markers_and_field_metadata() {
        assert!(header(&definition(b"rsu%", 3, "$Unknown")).is_err());
        assert!(header(&definition(b"etd%", 3, ":1<unknown>")).is_err());
        assert!(header(&definition(b"etd%", 3, "\\:1년 2월 3일;0;")).is_ok());
        assert!(header(&definition(b"rsu%", 0, "$Company")).is_err());
        let mut d = definition(b"rsu%", 1, "$Company");
        d[4] = 1;
        assert!(header(&d).is_err());
        let data = fixture();
        for i in [4, 16, 32, 34, 40, 46, 48, data.len() - 1] {
            let mut bad = data.clone();
            bad[i] ^= 1;
            assert!(
                source(&bad, &mut HashSet::new(), &mut 0).is_err(),
                "offset {i}"
            );
        }
        assert!(source(&data[..data.len() - 1], &mut HashSet::new(), &mut 0).is_err());
    }
}
