//! Independent HWP/HWPX table geometry and cell-property comparison.
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};

#[derive(Debug, Clone, PartialEq, Eq)]
struct Cell {
    row: u32,
    col: u32,
    row_span: u32,
    col_span: u32,
    width: u32,
    height: u32,
    has_margin: bool,
    protect: bool,
    header: bool,
    editable: bool,
    dirty: bool,
    margins: [u32; 4],
    direction: u32,
    wrap: u32,
    vertical: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Table {
    rows: u32,
    cols: u32,
    spacing: u32,
    page_break: u32,
    repeat: bool,
    margins: [u32; 4],
    cells: Vec<Cell>,
}

fn u16at(bytes: &[u8], offset: usize) -> Result<u32, String> {
    let b = bytes
        .get(offset..offset + 2)
        .ok_or("Truncated HWP table record")?;
    Ok(u16::from_le_bytes([b[0], b[1]]) as u32)
}
fn u32at(bytes: &[u8], offset: usize) -> Result<u32, String> {
    let b = bytes
        .get(offset..offset + 4)
        .ok_or("Truncated HWP table record")?;
    Ok(u32::from_le_bytes(b.try_into().unwrap()))
}
fn four_u16(bytes: &[u8], offset: usize) -> Result<[u32; 4], String> {
    Ok([
        u16at(bytes, offset)?,
        u16at(bytes, offset + 2)?,
        u16at(bytes, offset + 4)?,
        u16at(bytes, offset + 6)?,
    ])
}

fn native_tables(bytes: &[u8]) -> Result<(Vec<Table>, usize), String> {
    let mut out: Vec<Table> = Vec::new();
    let mut transient_cells = 0usize;
    let mut stack: Vec<(u32, usize)> = Vec::new();
    let mut at = 0usize;
    while at < bytes.len() {
        let word = u32at(bytes, at)?;
        at += 4;
        let tag = word & 0x3ff;
        let level = (word >> 10) & 0x3ff;
        let mut size = (word >> 20) as usize;
        if size == 0xfff {
            size = u32at(bytes, at)? as usize;
            at += 4;
        }
        let end = at
            .checked_add(size)
            .filter(|end| *end <= bytes.len())
            .ok_or("HWP table record exceeds stream")?;
        let data = &bytes[at..end];
        while stack.last().is_some_and(|(depth, _)| level < *depth) {
            stack.pop();
        }
        if tag == 0x4d {
            while stack.last().is_some_and(|(depth, _)| level <= *depth) {
                stack.pop();
            }
            if out.len() >= 100_000 {
                return Err("Too many HWP tables".into());
            }
            let props = u32at(data, 0)?;
            let rows = u16at(data, 4)?;
            let cols = u16at(data, 6)?;
            if rows == 0
                || cols == 0
                || u64::from(rows) * u64::from(cols) > 5_000_000
                || props & 3 == 3
            {
                return Err("Unsupported HWP table dimensions or page split".into());
            }
            let table = Table {
                rows,
                cols,
                spacing: u16at(data, 8)?,
                page_break: props & 3,
                repeat: props & 4 != 0,
                margins: four_u16(data, 10)?,
                cells: Vec::new(),
            };
            out.push(table);
            stack.push((level, out.len() - 1));
        } else if tag == 0x48 && stack.last().is_some_and(|(depth, _)| level == *depth) {
            let index = stack.last().unwrap().1;
            if out[index].cells.len() >= 5_000_000 {
                return Err("Too many HWP cells".into());
            }
            let base = if data.len() >= 34 {
                8
            } else if data.len() >= 32 {
                6
            } else {
                return Err("Truncated HWP cell".into());
            };
            let flags = if base == 8 { u16at(data, 6)? } else { 0 };
            if flags & !0x0505 != 0 {
                return Err("Unsupported HWP cell flags".into());
            }
            if flags & 0x0500 != 0 {
                transient_cells += 1;
            }
            let props = u32at(data, base - 4)?;
            let direction = props & 7;
            let wrap = (props >> 3) & 3;
            let vertical = (props >> 5) & 3;
            if direction > 2 || wrap > 2 || vertical > 2 {
                return Err("Unsupported HWP cell text direction, wrapping or alignment".into());
            }
            let mut margins = four_u16(data, base + 16)?;
            if flags & 1 == 0 {
                margins = out[index].margins;
            }
            out[index].cells.push(Cell {
                col: u16at(data, base)?,
                row: u16at(data, base + 2)?,
                col_span: u16at(data, base + 4)?,
                row_span: u16at(data, base + 6)?,
                width: u32at(data, base + 8)?,
                height: u32at(data, base + 12)?,
                has_margin: flags & 1 != 0,
                protect: flags & 2 != 0,
                header: flags & 4 != 0,
                editable: flags & 8 != 0,
                dirty: flags & 16 != 0,
                margins,
                direction,
                wrap,
                vertical,
            });
        }
        at = end;
    }
    Ok((out, transient_cells))
}

fn attribute(e: &BytesStart<'_>, name: &str) -> Result<String, String> {
    let mut value = None;
    for a in e.attributes() {
        let a = a.map_err(|_| "Invalid HWPX table attribute")?;
        if a.key.as_ref() == name {
            if value.is_some() {
                return Err("Duplicate HWPX table attribute".into());
            }
            value = Some(a.value.to_string());
        }
    }
    value.ok_or_else(|| format!("Missing HWPX table attribute {name}"))
}
fn integer(e: &BytesStart<'_>, name: &str) -> Result<u32, String> {
    attribute(e, name)?
        .parse()
        .map_err(|_| format!("Invalid HWPX table attribute {name}"))
}
fn boolean(e: &BytesStart<'_>, name: &str) -> Result<bool, String> {
    match attribute(e, name)?.as_str() {
        "0" | "false" => Ok(false),
        "1" | "true" => Ok(true),
        _ => Err(format!("Invalid HWPX table flag {name}")),
    }
}
fn margins(e: &BytesStart<'_>) -> Result<[u32; 4], String> {
    Ok([
        integer(e, "left")?,
        integer(e, "right")?,
        integer(e, "top")?,
        integer(e, "bottom")?,
    ])
}

#[derive(Default)]
struct XmlCell {
    data: Option<Cell>,
    addr: bool,
    span: bool,
    size: bool,
    margin: bool,
    sublist: bool,
}
struct XmlTable {
    index: usize,
    depth: usize,
    cell_depth: Option<usize>,
    cell: Option<XmlCell>,
    margin: bool,
}

fn xml_tables(bytes: &[u8]) -> Result<Vec<Table>, String> {
    let mut reader = Reader::from_reader(bytes);
    let mut out: Vec<Table> = Vec::new();
    let mut stack: Vec<XmlTable> = Vec::new();
    let mut depth = 0usize;
    loop {
        let event = reader.read_event().map_err(|_| "Invalid HWPX table XML")?;
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                match e.local_name().as_ref() {
                    "tbl" => {
                        if empty || out.len() >= 100_000 {
                            return Err("Invalid HWPX table".into());
                        }
                        let break_value = match attribute(&e, "pageBreak")?.as_str() {
                            "NONE" => 0,
                            "TABLE" => 1,
                            "CELL" => 2,
                            _ => return Err("Invalid HWPX table page split".into()),
                        };
                        let table = Table {
                            rows: integer(&e, "rowCnt")?,
                            cols: integer(&e, "colCnt")?,
                            spacing: integer(&e, "cellSpacing")?,
                            page_break: break_value,
                            repeat: boolean(&e, "repeatHeader")?,
                            margins: [0; 4],
                            cells: Vec::new(),
                        };
                        out.push(table);
                        stack.push(XmlTable {
                            index: out.len() - 1,
                            depth,
                            cell_depth: None,
                            cell: None,
                            margin: false,
                        });
                    }
                    "tc" if !stack.is_empty() => {
                        let current = stack.last_mut().unwrap();
                        if empty || current.cell.is_some() {
                            return Err("Invalid HWPX cell nesting".into());
                        }
                        let c = Cell {
                            row: 0,
                            col: 0,
                            row_span: 0,
                            col_span: 0,
                            width: 0,
                            height: 0,
                            has_margin: boolean(&e, "hasMargin")?,
                            protect: boolean(&e, "protect")?,
                            header: boolean(&e, "header")?,
                            editable: boolean(&e, "editable")?,
                            dirty: boolean(&e, "dirty")?,
                            margins: [0; 4],
                            direction: 0,
                            wrap: 0,
                            vertical: 0,
                        };
                        current.cell = Some(XmlCell {
                            data: Some(c),
                            ..Default::default()
                        });
                        current.cell_depth = Some(depth);
                    }
                    "inMargin" if !stack.is_empty() && depth == stack.last().unwrap().depth + 1 => {
                        let current = stack.last_mut().unwrap();
                        if current.margin {
                            return Err("Duplicate HWPX table margin".into());
                        }
                        out[current.index].margins = margins(&e)?;
                        current.margin = true;
                    }
                    "cellAddr" | "cellSpan" | "cellSz" | "cellMargin" | "subList"
                        if !stack.is_empty()
                            && stack
                                .last()
                                .unwrap()
                                .cell_depth
                                .is_some_and(|d| depth == d + 1) =>
                    {
                        let cell = stack.last_mut().unwrap().cell.as_mut().unwrap();
                        let c = cell.data.as_mut().unwrap();
                        match e.local_name().as_ref() {
                            "cellAddr" => {
                                if cell.addr {
                                    return Err("Duplicate cell address".into());
                                }
                                c.row = integer(&e, "rowAddr")?;
                                c.col = integer(&e, "colAddr")?;
                                cell.addr = true;
                            }
                            "cellSpan" => {
                                if cell.span {
                                    return Err("Duplicate cell span".into());
                                }
                                c.row_span = integer(&e, "rowSpan")?;
                                c.col_span = integer(&e, "colSpan")?;
                                cell.span = true;
                            }
                            "cellSz" => {
                                if cell.size {
                                    return Err("Duplicate cell size".into());
                                }
                                c.width = integer(&e, "width")?;
                                c.height = integer(&e, "height")?;
                                cell.size = true;
                            }
                            "cellMargin" => {
                                if cell.margin {
                                    return Err("Duplicate cell margin".into());
                                }
                                c.margins = margins(&e)?;
                                cell.margin = true;
                            }
                            _ => {
                                if cell.sublist {
                                    return Err("Unsupported HWPX cell sublist".into());
                                }
                                c.wrap = match attribute(&e, "lineWrap")?.as_str() {
                                    "BREAK" => 0,
                                    "SQUEEZE" => 1,
                                    "KEEP" => 2,
                                    _ => return Err("Unknown HWPX cell wrapping".into()),
                                };
                                c.direction = match attribute(&e, "textDirection")?.as_str() {
                                    "HORIZONTAL" => 0,
                                    "VERTICAL" => 1,
                                    "VERTICALALL" => 2,
                                    _ => return Err("Unsupported HWPX cell text direction".into()),
                                };
                                c.vertical = match attribute(&e, "vertAlign")?.as_str() {
                                    "TOP" => 0,
                                    "CENTER" => 1,
                                    "BOTTOM" => 2,
                                    _ => return Err("Unsupported HWPX cell alignment".into()),
                                };
                                cell.sublist = true;
                            }
                        }
                    }
                    _ => {}
                }
                if !empty {
                    depth = depth.checked_add(1).ok_or("HWPX nesting overflow")?;
                    if depth > 4096 {
                        return Err("HWPX nesting exceeds limit".into());
                    }
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Unbalanced HWPX XML")?;
                match e.local_name().as_ref() {
                    "tc" if !stack.is_empty()
                        && stack.last().unwrap().cell_depth == Some(depth) =>
                    {
                        let current = stack.last_mut().unwrap();
                        let cell = current.cell.take().ok_or("Missing HWPX cell")?;
                        current.cell_depth = None;
                        if !cell.addr || !cell.span || !cell.size || !cell.margin || !cell.sublist {
                            return Err("Incomplete HWPX cell properties".into());
                        }
                        out[current.index].cells.push(cell.data.unwrap());
                    }
                    "tbl" if !stack.is_empty() && stack.last().unwrap().depth == depth => {
                        let current = stack.pop().unwrap();
                        if current.cell.is_some() || !current.margin {
                            return Err("Incomplete HWPX table".into());
                        }
                    }
                    _ => {}
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if depth != 0 || !stack.is_empty() {
        return Err("Incomplete HWPX table XML".into());
    }
    Ok(out)
}

// Identify each cell by its table, row and column. A nested table must
// never consume the outer cell's text flow setting.
type WrapKey = (usize, u32, u32);
pub(crate) type Wraps = std::collections::BTreeMap<WrapKey, (&'static str, &'static str)>;

pub(crate) fn cell_wraps(source: &[u8]) -> Result<Wraps, String> {
    let mut map = Wraps::new();
    for (index, table) in native_tables(source)?.0.into_iter().enumerate() {
        for cell in table.cells {
            if cell.wrap == 0 && cell.direction == 0 {
                continue;
            }
            let direction = match cell.direction {
                0 => "HORIZONTAL",
                1 => "VERTICAL",
                2 => "VERTICALALL",
                _ => return Err("Unsupported cell direction".into()),
            };
            let label = match cell.wrap {
                0 => "BREAK",
                1 => "SQUEEZE",
                2 => "KEEP",
                _ => return Err("Unsupported cell line wrapping".into()),
            };
            if map.len() >= 100_000
                || map
                    .insert((index, cell.row, cell.col), (label, direction))
                    .is_some()
            {
                return Err("Invalid or duplicate native cell wrap address".into());
            }
        }
    }
    Ok(map)
}

#[derive(Default)]
struct WrapTarget {
    addr: Option<(u32, u32)>,
    range: Option<(usize, usize)>,
    depth: usize,
}

pub(crate) fn patch_wraps(xml: Vec<u8>, mut map: Wraps) -> Result<Vec<u8>, String> {
    if map.is_empty() {
        return Ok(xml);
    }
    let mut tables: Vec<(usize, Option<WrapTarget>)> = Vec::new();
    let mut count = 0usize;
    let mut depth = 0usize;
    let mut patches = Vec::new();
    let mut reader = Reader::from_reader(xml.as_slice());
    loop {
        let start = reader.buffer_position() as usize;
        let event = reader.read_event().map_err(|_| "Invalid cell wrap XML")?;
        match event {
            Event::Empty(ref e) | Event::Start(ref e) => {
                let empty = matches!(event, Event::Empty(_));
                match e.name().as_ref() {
                    "hp:tbl" if !empty => {
                        tables.push((count, None));
                        count += 1;
                    }
                    "hp:tc" if !empty => {
                        let (_, cell) = tables.last_mut().ok_or("Orphan wrap cell")?;
                        if cell
                            .replace(WrapTarget {
                                depth,
                                ..Default::default()
                            })
                            .is_some()
                        {
                            return Err("Unclosed wrap cell".into());
                        }
                    }
                    "hp:subList" | "hp:cellAddr" => {
                        if let Some((_, Some(cell))) = tables.last_mut() {
                            if depth == cell.depth + 1 {
                                if e.name().as_ref() == "hp:cellAddr" {
                                    let addr = (integer(e, "rowAddr")?, integer(e, "colAddr")?);
                                    if cell.addr.replace(addr).is_some() {
                                        return Err("Duplicate cell wrap address".into());
                                    }
                                } else if empty
                                    || cell
                                        .range
                                        .replace((start, reader.buffer_position() as usize))
                                        .is_some()
                                {
                                    return Err("Ambiguous cell wrap list".into());
                                }
                            }
                        }
                    }
                    _ => {}
                }
                if !empty {
                    depth += 1;
                    if depth > 128 {
                        return Err("Excessive wrap depth".into());
                    }
                }
            }
            Event::End(e) => {
                depth = depth.checked_sub(1).ok_or("Invalid wrap depth")?;
                if e.name().as_ref() == "hp:tbl" {
                    let (_, cell) = tables.pop().ok_or("Orphan wrap table end")?;
                    if cell.is_some() {
                        return Err("Unclosed wrap table".into());
                    }
                } else if e.name().as_ref() == "hp:tc" {
                    let (index, slot) = tables.last_mut().ok_or("Orphan wrap cell end")?;
                    let cell = slot.take().ok_or("Missing wrap cell")?;
                    let (row, col) = cell.addr.ok_or("Missing wrap address")?;
                    if let Some((value, direction)) = map.remove(&(*index, row, col)) {
                        let (lo, hi) = cell.range.ok_or("Missing text flow list")?;
                        let mut sub = Reader::from_reader(&xml[lo..hi]);
                        let Event::Start(node) =
                            sub.read_event().map_err(|_| "Invalid wrap list")?
                        else {
                            return Err("Unexpected wrap list".into());
                        };
                        let revised = crate::table_placement_patch::rewrite(
                            &node,
                            &[
                                ("lineWrap", value.into()),
                                ("textDirection", direction.into()),
                            ],
                            false,
                        )?;
                        patches.push((lo, hi, revised));
                    }
                }
            }
            Event::Eof => break,
            Event::DocType(_) => return Err("Unexpected DTD in table XML".into()),
            _ => {}
        }
    }
    if depth != 0 || !tables.is_empty() || !map.is_empty() {
        return Err("Missing native cell wrap target".into());
    }
    patches.sort_unstable_by_key(|(lo, _, _)| *lo);
    let mut cursor = 0;
    let mut out = Vec::with_capacity(xml.len());
    for (lo, hi, revised) in patches {
        if lo < cursor {
            return Err("Overlapping cell wrap ranges".into());
        }
        out.extend_from_slice(&xml[cursor..lo]);
        out.extend(revised);
        cursor = hi;
    }
    out.extend_from_slice(&xml[cursor..]);
    Ok(out)
}

fn validate_grid(table: &Table) -> Result<(), String> {
    if table.rows == 0
        || table.cols == 0
        || u64::from(table.rows) * u64::from(table.cols) > 5_000_000
    {
        return Err("Invalid table grid dimensions".into());
    }
    let mut used = vec![false; (table.rows as usize) * (table.cols as usize)];
    for cell in &table.cells {
        if cell.row_span == 0
            || cell.col_span == 0
            || cell
                .row
                .checked_add(cell.row_span)
                .is_none_or(|v| v > table.rows)
            || cell
                .col
                .checked_add(cell.col_span)
                .is_none_or(|v| v > table.cols)
        {
            return Err("Table cell extends outside its grid".into());
        }
        for row in cell.row..cell.row + cell.row_span {
            for col in cell.col..cell.col + cell.col_span {
                let slot = (row as usize) * (table.cols as usize) + (col as usize);
                if used[slot] {
                    return Err("Overlapping table cells".into());
                }
                used[slot] = true;
            }
        }
    }
    Ok(())
}

pub(crate) fn compare_section(source: &[u8], target: &[u8]) -> Result<usize, String> {
    let (mut a, transient_cells) = native_tables(source)?;
    let mut b = xml_tables(target)?;
    if a.len() != b.len() {
        return Err("HWP and HWPX table count differs".into());
    }
    for (left, right) in a.iter_mut().zip(b.iter_mut()) {
        left.cells.sort_by_key(|c| (c.row, c.col));
        right.cells.sort_by_key(|c| (c.row, c.col));
        if left != right {
            return Err("HWP and HWPX table structure differs".into());
        }
        validate_grid(left)?;
    }
    Ok(transient_cells)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn hwp_table_with_flags(flags: u16) -> Vec<u8> {
        let mut table = vec![0u8; 18];
        table[0..4].copy_from_slice(&2u32.to_le_bytes());
        table[4..6].copy_from_slice(&1u16.to_le_bytes());
        table[6..8].copy_from_slice(&1u16.to_le_bytes());
        let mut cell = vec![0u8; 34];
        cell[6..8].copy_from_slice(&flags.to_le_bytes());
        cell[12..14].copy_from_slice(&1u16.to_le_bytes());
        cell[14..16].copy_from_slice(&1u16.to_le_bytes());
        let mut records = Vec::new();
        for (tag, data) in [(0x4du32, table), (0x48u32, cell)] {
            let header = tag | (1 << 10) | ((data.len() as u32) << 20);
            records.extend_from_slice(&header.to_le_bytes());
            records.extend_from_slice(&data);
        }
        records
    }

    #[test]
    fn cell_direction_and_wrapping_follow_the_same_native_address() {
        let xml=br#"<hp:tbl><hp:tr><hp:tc><hp:subList textDirection="HORIZONTAL" lineWrap="BREAK" vertAlign="CENTER"></hp:subList><hp:cellAddr colAddr="0" rowAddr="0"/></hp:tc></hp:tr></hp:tbl>"#;
        for (n, label, wrap) in [
            (1, "VERTICAL", "BREAK"),
            (10, "VERTICALALL", "SQUEEZE"),
            (16, "HORIZONTAL", "KEEP"),
        ] {
            let mut src = hwp_table_with_flags(0);
            let at = src.len() - 34 + 4;
            src[at] = n;
            let map = cell_wraps(&src).unwrap();
            let fixed = patch_wraps(xml.to_vec(), map.clone()).unwrap();
            let text = std::str::from_utf8(&fixed).unwrap();
            assert!(text.contains(&format!(r#"textDirection="{label}""#)));
            assert!(text.contains(&format!(r#"lineWrap="{wrap}""#)));
            assert!(text.contains(r#"vertAlign="CENTER""#));
            assert!(patch_wraps(
                std::str::from_utf8(xml)
                    .unwrap()
                    .replace("rowAddr=\"0\"", "rowAddr=\"1\"")
                    .into_bytes(),
                map
            )
            .is_err());
            src[at] = 3;
            assert!(cell_wraps(&src).is_err());
        }
    }

    #[test]
    fn native_audit_independently_rejects_unknown_cell_flags() {
        for flags in [0, 1, 4, 5, 0x100, 0x400, 0x500, 0x505] {
            let (_, count) = native_tables(&hwp_table_with_flags(flags)).unwrap();
            assert_eq!(count, usize::from(flags & 0x500 != 0));
        }
        for flags in [2, 8, 0x200, 0x600, 0x8000] {
            assert_eq!(
                native_tables(&hwp_table_with_flags(flags)).unwrap_err(),
                "Unsupported HWP cell flags"
            );
        }
    }

    fn cell(row: u32, col: u32, row_span: u32, col_span: u32) -> Cell {
        Cell {
            row,
            col,
            row_span,
            col_span,
            width: 1,
            height: 1,
            has_margin: false,
            protect: false,
            header: false,
            editable: false,
            dirty: false,
            margins: [0; 4],
            direction: 0,
            wrap: 0,
            vertical: 0,
        }
    }
    #[test]
    fn grid_accepts_merged_cells_and_rejects_overlap_and_outside_spans() {
        let mut table = Table {
            rows: 2,
            cols: 2,
            spacing: 0,
            page_break: 2,
            repeat: false,
            margins: [0; 4],
            cells: vec![cell(0, 0, 1, 2), cell(1, 0, 1, 1), cell(1, 1, 1, 1)],
        };
        assert!(validate_grid(&table).is_ok());
        table.cells.push(cell(0, 1, 1, 1));
        assert_eq!(
            validate_grid(&table).unwrap_err(),
            "Overlapping table cells"
        );
        table.cells.pop();
        table.cells[0].col_span = 3;
        assert_eq!(
            validate_grid(&table).unwrap_err(),
            "Table cell extends outside its grid"
        );
    }
}
