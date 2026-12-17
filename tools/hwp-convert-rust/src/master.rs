//! Bind one native master list to its own part. Never use a body table
//! as a substitute for a repeated paper-relative manuscript grid.
use crate::paragraph_audit::leveled;

pub(crate) const PATH: &str = "Contents/masterpage0.xml";
const REF: &str = r#"<hp:masterPage idRef="masterpage0"/>"#;
const ITEM: &str =
    r#"<opf:item id="masterpage0" href="Contents/masterpage0.xml" media-type="application/xml"/>"#;
const GRID: &str = r#"<hp:grid lineGrid="0" charGrid="0" wonggojiFormat="0"/>"#;
const END: &str = "</hp:subList></masterPage>";
const BODY_END: &str = "</hp:run></hp:p></hs:sec>";
const COLUMN: &[u8] = b"dloc\x04\x10\0\0\0\0\0\0\0\0\0\0";

fn word(p: &[u8], i: usize) -> u32 {
    u32::from_le_bytes(p[i..i + 4].try_into().unwrap())
}
fn short(p: &[u8], i: usize) -> u16 {
    u16::from_le_bytes(p[i..i + 2].try_into().unwrap())
}

#[derive(Debug)]
struct Style {
    para: u16,
    style: u8,
    ch: u32,
}
impl Style {
    fn read(header: &[u8], runs: &[u8]) -> Result<Self, String> {
        if header.len() != 24
            || header[11] & !3 != 0
            || short(header, 12) != 1
            || runs.len() != 8
            || word(runs, 0) != 0
        {
            return Err("Unsupported master paragraph shape".into());
        }
        Ok(Self {
            para: short(header, 8),
            style: header[10],
            ch: word(runs, 4),
        })
    }
    fn start(&self) -> String {
        format!(
            r#"<hp:p id="0" paraPrIDRef="{}" styleIDRef="{}" pageBreak="0" columnBreak="0" merged="0"><hp:run charPrIDRef="{}">"#,
            self.para, self.style, self.ch
        )
    }
}

#[derive(Debug)]
pub(crate) struct Master {
    width: u32,
    height: u32,
    line: u16,
    column: u16,
    anchor: Style,
    content: Content,
    frame: Option<String>,
}
#[derive(Debug)]
enum Content {
    Grid(Style, Option<(u32, String)>),
    Optional(String, Style),
}

pub(crate) fn grid_flag(p: &[u8]) -> bool {
    p.len() >= 8 && p.starts_with(b"dces") && word(p, 4) == 0x2040_0000
}

pub(crate) fn declared(p: &[u8]) -> bool {
    p.len() >= 8
        && p.starts_with(b"dces")
        && (word(p, 4) & 0xe000_0000 != 0 || (p.len() >= 32 && short(p, 30) != 0))
}

pub(crate) fn source(bytes: &[u8]) -> Result<Master, String> {
    let r = leveled(bytes)?;
    let at = |i: usize, tag: u32, level: u32| -> Result<&[u8], String> {
        match r.get(i) {
            Some(&(t, l, p)) if t == tag && l == level => Ok(p),
            _ => Err("Unexpected HWP master record ownership".into()),
        }
    };
    let def = at(4, 0x47, 1)?;
    if def.len() != 47
        || !declared(def)
        || r.len() < 17
        || r.len() > 50_000
        || r.iter()
            .filter(|(t, _, p)| *t == 0x47 && p.starts_with(b"dces"))
            .count()
            != 1
        || r.iter()
            .filter(|(t, _, p)| *t == 0x48 && p.len() == 34)
            .count()
            != 1
    {
        return Err("Unsupported HWP master count or section structure".into());
    }
    let line = short(def, 10);
    let column = short(def, 12);
    let grid = grid_flag(def);
    let i = if grid { 11 } else { r.len() - 5 };
    let level = if grid { 2 } else { 1 };
    let list = at(i, 0x48, level)?;
    if list.len() != 34
        || word(list, 0) != 1
        || word(list, 4) != 0
        || short(list, 16) != 0
        || list[20..].iter().any(|&v| v != 0)
        || word(list, 8) == 0
        || word(list, 12) == 0
    {
        return Err("Unsupported master list properties".into());
    }
    let para = at(i + 1, 0x42, level)?;
    let text = at(i + 2, 0x43, level + 1)?;
    let runs = at(i + 3, 0x44, level + 1)?;
    let labelled = grid
        && text.starts_with(b"\x02\0dloc\0\0\0\0\0\0\0\0\x02\0\x0b\0 lbt\0\0\0\0\0\0\0\0\x0b\0");
    let anchor = if labelled
        && para.len() == 24
        && para[11] == 2
        && short(para, 12) == 2
        && runs.len() == 16
        && word(runs, 0) == 0
        && word(runs, 8) == 16
    {
        Style {
            para: short(para, 8),
            style: para[10],
            ch: word(runs, 4),
        }
    } else {
        Style::read(para, runs)?
    };
    at(i + 4, 0x45, level + 1)?;
    if text.len() % 2 != 0
        || text.len() < 2
        || !text.ends_with(&[13, 0])
        || word(para, 0) & 0x7fff_ffff != (text.len() / 2) as u32
    {
        return Err("Invalid master paragraph text".into());
    }
    let mut frame = None;
    let content = if grid {
        // One empty section paragraph, one absolute paper-anchored table,
        // an optional label or border frame, then the outer column.
        let body = Style::read(at(0, 0x42, 0)?, at(2, 0x44, 1)?)?;
        // Establish ownership of the page, notes and three border records.
        // No extra content or second outer body is allowed before the grid.
        at(3, 0x45, 1)?;
        for j in 6..=7 {
            at(j, 0x4a, 2)?;
        }
        for j in 8..=10 {
            at(j, 0x4b, 2)?;
        }
        if word(at(0, 0x42, 0)?, 4) != 4 || (!labelled && word(para, 4) != 0x800) {
            return Err("Unexpected manuscript paragraph controls".into());
        }
        let label = if labelled {
            if at(16, 0x47, 3)? != COLUMN
                || text.len() <= 34
                || text.len() > 290
                || runs.len() != 16
                || word(runs, 8) != 16
                || word(para, 4) != 0x804
            {
                return Err("Unverified master label or column".into());
            }
            let code: Vec<u16> = text[32..text.len() - 2]
                .chunks_exact(2)
                .map(|p| short(p, 0))
                .collect();
            let value = String::from_utf16(&code).map_err(|_| "Invalid master label")?;
            if value
                .chars()
                .any(|c| !(c.is_ascii_digit() || matches!(c, ' ' | '×' | 'x' | 'X')))
            {
                return Err("Unverified manuscript label".into());
            }
            Some((word(runs, 12), value))
        } else {
            None
        };
        let outer = 16 + usize::from(labelled);
        let table = at(outer, 0x47, 3)?;
        let page = at(5, 0x49, 2)?;
        at(outer + 1, 0x4d, 4)?;
        if r.len() < outer + 4 {
            return Err("Truncated manuscript table".into());
        }
        let mut end = r.len() - 1;
        if text == b"\x0b\0 lbt\0\0\0\0\0\0\0\0\x0b\0\x0b\0 osg\0\0\0\0\0\0\0\0\x0b\0\r\0" {
            end -= 3;
            if end <= outer + 2 {
                return Err("Truncated frame table".into());
            }
            let shape = at(end, 0x47, 3)?;
            frame = Some(crate::rectangle::manuscript_frame(
                shape,
                at(end + 1, 0x4c, 4)?,
                at(end + 2, 0x4f, 5)?,
            )?);
            if table.len() != 48 || word(shape, 36) == word(table, 36) {
                return Err("Duplicate master object identity".into());
            }
        }
        if page.len() != 40
            || table.len() != 48
            || !table.starts_with(b" lbt")
            || word(table, 4) != 0x182a_2000
            || table[40..].iter().any(|&v| v != 0)
            || !matches!(word(page, 36), 0 | 1)
            || short(list, 18) != 0
            || short(def, 30) != 0
            || line == 0
            || column == 0
            || line > 32767
            || column > 32767
            || at(1, 0x43, 1)?
                != b"\x02\0dces\0\0\0\0\0\0\0\0\x02\0\x02\0dloc\0\0\0\0\0\0\0\0\x02\0\r\0"
            || (!labelled && frame.is_none() && text != b"\x0b\0 lbt\0\0\0\0\0\0\0\0\x0b\0\r\0")
            || at(r.len() - 1, 0x47, 1)? != COLUMN
            || r[outer + 2..end].iter().any(|&(tag, l, p)| {
                !matches!((tag, l), (0x42, 4) | (0x43..=0x45, 5))
                    && !(tag == 0x48 && l == 4 && p.len() == 47)
                    && !(tag == 0x47 && l == 5 && p.starts_with(b"onta"))
            })
        {
            return Err("Unverified manuscript master controls or table".into());
        }
        let (w, h) = if word(page, 36) == 1 {
            (word(page, 4), word(page, 0))
        } else {
            (word(page, 0), word(page, 4))
        };
        if word(table, 12)
            .checked_add(word(table, 16))
            .is_none_or(|n| n > w)
            || word(table, 8)
                .checked_add(word(table, 20))
                .is_none_or(|n| n > h)
        {
            return Err("Master table exceeds physical paper".into());
        }
        Content::Grid(body, label)
    } else {
        // One witnessed optional-page encoding. Do not extrapolate the page
        // rule to front, duplicate or other combinations.
        if word(def, 4) != 0
            || line != 0
            || column != 0
            || short(def, 30) != 1
            || short(list, 18) != 5
            || word(para, 4) != 0
            || text.len() > 8192
            || r[..i].iter().any(|&(tag, _, p)| {
                tag == 0x48 || (tag == 0x47 && !p.starts_with(b"dces") && p != COLUMN)
            })
        {
            return Err("Unverified optional master".into());
        }
        let words: Vec<u16> = text[..text.len() - 2]
            .chunks_exact(2)
            .map(|v| short(v, 0))
            .collect();
        let literal = String::from_utf16(&words).map_err(|_| "Invalid master text")?;
        if literal
            .chars()
            .any(|c| c.is_control() || matches!(c, '\u{fffe}' | '\u{ffff}'))
        {
            return Err("Unverified master text control".into());
        }
        // The converter appends master text to the final empty body run.
        // Require that empty paragraph and its original style record.
        if i < 3
            || word(
                at(i - 3, 0x42, 0)?
                    .get(..4)
                    .ok_or("Missing body paragraph")?,
                0,
            ) & 0x7fff_ffff
                != 1
        {
            return Err("Optional master needs an empty trailing paragraph".into());
        }
        at(i - 1, 0x45, 1)?;
        let body = Style::read(at(i - 3, 0x42, 0)?, at(i - 2, 0x44, 1)?)?;
        Content::Optional(literal, body)
    };
    Ok(Master {
        width: word(list, 8),
        height: word(list, 12),
        line,
        column,
        anchor,
        content,
        frame,
    })
}

fn utf8(data: &[u8]) -> Result<&str, String> {
    std::str::from_utf8(data).map_err(|_| "Invalid generated master XML".into())
}

pub(crate) fn manifest(data: &[u8]) -> Result<Vec<u8>, String> {
    let x = utf8(data)?;
    if x.contains("masterpage0") || x.matches("</opf:manifest>").count() != 1 {
        return Err("Duplicate or missing master manifest item".into());
    }
    Ok(
        x.replacen("</opf:manifest>", &format!("{ITEM}</opf:manifest>"), 1)
            .into_bytes(),
    )
}
impl Master {
    pub(crate) fn has_column(&self) -> bool {
        matches!(self.content, Content::Grid(_, Some(_)))
    }
    fn grid(&self) -> String {
        format!(
            r#"<hp:grid lineGrid="{}" charGrid="{}" wonggojiFormat="{}"/>"#,
            self.line,
            self.column,
            u8::from(self.line != 0)
        )
    }
    fn prefix(&self) -> String {
        let (kind, page) = match &self.content {
            Content::Grid(..) => ("BOTH", 0),
            Content::Optional(..) => ("OPTIONAL_PAGE", 2),
        };
        format!(
            r#"<?xml version="1.0" encoding="UTF-8" standalone="yes" ?><masterPage xmlns:hp="http://www.hancom.co.kr/hwpml/2011/paragraph" xmlns:hc="http://www.hancom.co.kr/hwpml/2011/core" id="masterpage0" type="{kind}" pageNumber="{page}" pageDuplicate="0" pageFront="0"><hp:subList id="" textDirection="HORIZONTAL" lineWrap="BREAK" vertAlign="TOP" linkListIDRef="0" linkListNextIDRef="0" textWidth="{}" textHeight="{}" hasTextRef="0" hasNumRef="0">"#,
            self.width, self.height
        )
    }
    // First undo the serializer's merged paragraph. This restores the original
    // paragraph order for inline mark repair and the independent style audits.
    pub(crate) fn separate(&self, data: &[u8]) -> Result<Vec<u8>, String> {
        let xml = utf8(data)?;
        if !xml.ends_with("</hs:sec>")
            || xml.matches(GRID).count() != 1
            || xml.matches("<hp:grid ").count() != 1
            || xml.matches("<hp:secPr ").count() != 1
            || xml.matches(r#"masterPageCnt="0""#).count() != 1
            || xml.contains("<hp:masterPage")
            || xml.matches("</hp:secPr>").count() != 1
        {
            return Err("Unexpected master section defaults".into());
        }
        let xml = xml
            .replacen(GRID, &self.grid(), 1)
            .replacen(r#"masterPageCnt="0""#, r#"masterPageCnt="1""#, 1)
            .replacen("</hp:secPr>", &format!("{REF}</hp:secPr>"), 1);
        let mut out = String::new();
        match &self.content {
            Content::Grid(body, label) => {
                let (prefix, tail) = xml
                    .split_once("<hp:p ")
                    .ok_or("Missing manuscript paragraph")?;
                let (_, remaining) = tail
                    .split_once("<hp:secPr ")
                    .ok_or("Missing manuscript section")?;
                let (section, table) = remaining
                    .split_once("<hp:tbl ")
                    .ok_or("Missing manuscript table")?;
                let (before, after) = section
                    .split_once("</hp:secPr>")
                    .ok_or("Missing master section end")?;
                if before.contains("<hp:p ")
                    || !after.starts_with("<hp:ctrl><hp:colPr ")
                    || !after.ends_with("/></hp:ctrl>")
                    || after.matches('<').count() != 3
                    || table.contains("<hp:tbl ")
                    || !table.contains("</hp:tbl>")
                {
                    return Err("Unexpected body or nested manuscript content".into());
                }
                out.push_str(prefix);
                out.push_str(&body.start());
                out.push_str("<hp:secPr ");
                out.push_str(section);
                out.push_str("<hp:t/></hp:run></hp:p>");
                out.push_str(&self.anchor.start());
                let (grid, tail) = table
                    .split_once("</hp:tbl>")
                    .ok_or("Missing master table end")?;
                if let Some((style, value)) = label {
                    let old = format!(
                        r#"</hp:run><hp:run charPrIDRef="{}"><hp:t>{value}</hp:t>{BODY_END}"#,
                        self.anchor.ch
                    );
                    if tail != old
                        && tail
                            != format!(
                                r#"</hp:run><hp:run charPrIDRef="{style}"><hp:t>{value}</hp:t>{BODY_END}"#
                            )
                    {
                        return Err("Unexpected master label".into());
                    }
                    out.push_str(after);
                    out.push_str("<hp:tbl ");
                    out.push_str(grid);
                    out.push_str(&format!(r#"</hp:tbl></hp:run><hp:run charPrIDRef="{style}"><hp:t>{value}</hp:t>{BODY_END}"#));
                } else if let Some(frame) = &self.frame {
                    let start = format!(r#"</hp:run><hp:run charPrIDRef="{}">"#, self.anchor.ch);
                    let projected = tail
                        .strip_prefix(&start)
                        .and_then(|t| t.strip_suffix(BODY_END))
                        .ok_or("Unexpected master frame run")?;
                    if !projected.starts_with("<hp:rect ")
                        || !projected.ends_with("</hp:rect>")
                        || projected.matches("<hp:rect ").count() != 1
                        || projected.contains("<hp:p ")
                        || projected.contains("<hp:t>")
                        || projected.contains("<hp:ctrl")
                    {
                        return Err("Unverified manuscript frame text".into());
                    }
                    out.push_str("<hp:tbl ");
                    out.push_str(grid);
                    out.push_str("</hp:tbl>");
                    out.push_str(&start);
                    out.push_str(frame);
                    out.push_str(BODY_END);
                } else {
                    if tail != BODY_END {
                        return Err("Unexpected master table suffix".into());
                    }
                    out.push_str("<hp:tbl ");
                    out.push_str(table);
                }
            }
            Content::Optional(value, body) => {
                let start = xml.rfind("<hp:p ").ok_or("Missing trailing paragraph")?;
                let end = xml[start..]
                    .find('>')
                    .ok_or("Truncated trailing paragraph")?
                    + start
                    + 1;
                let tail = &xml[end..];
                if !tail.starts_with("<hp:run ")
                    || tail.matches("<hp:run ").count() != 1
                    || tail.matches("<hp:t>").count() != 1
                    || !tail.ends_with(&format!("</hp:t>{BODY_END}"))
                    || tail.matches('<').count() != 6
                {
                    return Err("Unexpected projected optional master content".into());
                }
                out.push_str(&xml[..start]);
                out.push_str(&body.start());
                out.push_str("<hp:t/></hp:run></hp:p>");
                out.push_str(&self.anchor.start());
                out.push_str("<hp:t>");
                out.push_str(&quick_xml::escape::escape(value.as_str()));
                out.push_str("</hp:t>");
                out.push_str(BODY_END);
            }
        }
        Ok(out.into_bytes())
    }

    pub(crate) fn split(&self, data: &[u8]) -> Result<(Vec<u8>, Vec<u8>), String> {
        let xml = utf8(data)?;
        let (body, master) = match &self.content {
            Content::Grid(..) => {
                let (body, tail) = xml
                    .split_once("</hp:p>")
                    .ok_or("Missing master table paragraph")?;
                (format!("{body}</hp:p></hs:sec>"), tail)
            }
            Content::Optional(..) => {
                let start = xml
                    .rfind("<hp:p ")
                    .ok_or("Missing optional master paragraph")?;
                (format!("{}</hs:sec>", &xml[..start]), &xml[start..])
            }
        };
        let part = master
            .strip_suffix("</hs:sec>")
            .ok_or("Missing master section end")?;
        if !part.starts_with(&self.anchor.start()) {
            return Err("Master paragraph style differs".into());
        }
        Ok((
            body.into_bytes(),
            format!("{}{part}{END}", self.prefix()).into_bytes(),
        ))
    }

    pub(crate) fn join(&self, body: &[u8], part: &[u8], hpf: &[u8]) -> Result<Vec<u8>, String> {
        let b = utf8(body)?;
        let m = utf8(part)?
            .strip_prefix(&self.prefix())
            .and_then(|t| t.strip_suffix(END))
            .ok_or("Missing or mismatched master list")?;
        let hpf = utf8(hpf)?;
        if hpf.matches(ITEM).count() != 1
            || hpf.matches(r#"id="masterpage0""#).count() != 1
            || hpf.matches(PATH).count() != 1
            || b.matches("<hp:masterPage ").count() != 1
            || b.matches("<hp:grid ").count() != 1
            || !b.contains(&format!("{REF}</hp:secPr>"))
            || b.matches(REF).count() != 1
            || b.matches(r#"masterPageCnt="1""#).count() != 1
            || b.matches(&self.grid()).count() != 1
            || !m.starts_with(&self.anchor.start())
            || m.contains("<hp:secPr ")
        {
            return Err("Master reference or grid differs".into());
        }
        match &self.content {
            Content::Grid(s, _)
                if b.matches("<hp:p ").count() != 1
                    || !b.contains(&s.start())
                    || b.contains("<hp:tbl ")
                    || m.matches("<hp:tbl ").count() != 1 =>
            {
                return Err("A manuscript table must belong to the master".into())
            }
            Content::Optional(s, _)
                if m != format!(
                    "{}<hp:t>{}</hp:t></hp:run></hp:p>",
                    self.anchor.start(),
                    quick_xml::escape::escape(s.as_str())
                ) =>
            {
                return Err("Changed optional master paragraph".into())
            }
            _ => {}
        }
        if m.matches("<hp:rect ").count() != usize::from(self.frame.is_some())
            || self.frame.as_ref().is_some_and(|f| !m.contains(f))
            || b.contains("<hp:rect ")
        {
            return Err("The manuscript frame was moved or changed".into());
        }
        if let Content::Grid(_, label) = &self.content {
            if m.matches("<hp:colPr ").count() != usize::from(label.is_some()) {
                return Err("Master column count differs".into());
            }
        }
        let head = b
            .strip_suffix("</hs:sec>")
            .ok_or("Missing master section end")?;
        Ok(format!("{head}{m}</hs:sec>").into_bytes())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn style(ch: u32) -> Style {
        Style {
            para: 2,
            style: 1,
            ch,
        }
    }
    fn grid_master() -> Master {
        Master {
            width: 48000,
            height: 61000,
            line: 3000,
            column: 2000,
            anchor: style(3),
            content: Content::Grid(style(1), None),
            frame: None,
        }
    }
    fn section(tail: &str) -> String {
        format!(
            r#"<hs:sec><hp:p id="0"><hp:run charPrIDRef="3"><hp:secPr masterPageCnt="0">{GRID}</hp:secPr><hp:ctrl><hp:colPr colCount="1"/></hp:ctrl>{tail}{BODY_END}"#
        )
    }
    const TABLE: &str = r#"<hp:tbl id="42"></hp:tbl>"#;
    const HPF: &[u8] = b"<opf:manifest></opf:manifest>";

    #[test]
    fn manuscript_table_is_never_emitted_in_the_body() {
        let m = grid_master();
        let separated = m.separate(section(TABLE).as_bytes()).unwrap();
        let (b, p) = m.split(&separated).unwrap();
        let h = manifest(HPF).unwrap();
        assert!(!utf8(&b).unwrap().contains(TABLE));
        assert!(utf8(&p).unwrap().contains(TABLE));
        assert!(utf8(&b)
            .unwrap()
            .contains(r#"lineGrid="3000" charGrid="2000" wonggojiFormat="1""#));
        assert_eq!(m.join(&b, &p, &h).unwrap(), separated);
        for (old, new) in [
            (REF, ""),
            (REF, r#"<hp:masterPage idRef="other"/>"#),
            ("masterPageCnt=\"1\"", "masterPageCnt=\"0\""),
            ("3000", "3001"),
            ("</hp:secPr>", "<hp:masterPage idRef=\"alt\"/></hp:secPr>"),
        ] {
            let bad = utf8(&b).unwrap().replace(old, new);
            assert!(m.join(bad.as_bytes(), &p, &h).is_err());
        }
        for (old, new) in [
            (TABLE, ""),
            ("BOTH", "ODD"),
            ("masterpage0", "another"),
            ("48000", "48001"),
        ] {
            let bad = utf8(&p).unwrap().replace(old, new);
            assert!(m.join(&b, bad.as_bytes(), &h).is_err());
        }
        assert!(manifest(&h).is_err());
        assert!(m.join(&b, &p, HPF).is_err());
        assert!(m.separate(section("").as_bytes()).is_err());
        assert!(m
            .separate(section(TABLE).replace(GRID, "").as_bytes())
            .is_err());
        assert!(m
            .separate(section(TABLE).replace(GRID, &GRID.repeat(2)).as_bytes())
            .is_err());
    }

    #[test]
    fn optional_page_keeps_its_own_escaped_text_and_empty_body_anchor() {
        let mut m = grid_master();
        m.line = 0;
        m.column = 0;
        m.content = Content::Optional("쪽 & <2>".into(), style(2));
        let input = section(
            r#"<hp:t/></hp:run></hp:p><hp:p id="88"><hp:run charPrIDRef="3"><hp:t>쪽 &amp; &lt;2&gt;</hp:t>"#,
        );
        let s = m.separate(input.as_bytes()).unwrap();
        let (b, p) = m.split(&s).unwrap();
        let h = manifest(HPF).unwrap();
        assert_eq!(m.join(&b, &p, &h).unwrap(), s);
        let part = utf8(&p).unwrap();
        assert!(part.contains(r#"type="OPTIONAL_PAGE" pageNumber="2""#));
        assert!(part.contains("쪽 &amp; &lt;2&gt;"));
        assert!(!utf8(&b).unwrap().contains("쪽"));
        assert!(m
            .join(&b, part.replace("쪽", "본문").as_bytes(), &h)
            .is_err());
        assert!(m
            .separate(input.replace("<hp:t>", "<hp:ctrl/><hp:t>").as_bytes())
            .is_err());
    }

    #[test]
    fn malformed_control_records_do_not_grant_master_ownership() {
        assert!(source(&[]).is_err());
        assert!(source(&[0; 128]).is_err());
        assert!(!declared(b"dces"));
        assert!(!grid_flag(b"dces"));
        let mut rec = [0; 47];
        rec[..4].copy_from_slice(b"dces");
        rec[4..8].copy_from_slice(&0x2040_0000u32.to_le_bytes());
        assert!(declared(&rec) && grid_flag(&rec));
        assert!(source(&rec).is_err());
        assert!(Style::read(&[0; 24], &[0; 8]).is_err());
        assert!(Style::read(&[0; 4], &[0; 4]).is_err());
    }
}
