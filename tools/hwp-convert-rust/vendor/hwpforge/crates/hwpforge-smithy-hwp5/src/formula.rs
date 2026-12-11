//! Bounded, lossless parsing of an HWP5 `%fmu` formula control header.
//!
//! This captures source bytes and command, but does not certify their mapping
//! into HWPX or evaluate a formula. Conversion continues to warn and block.

/// Maximum accepted number of UTF-16 code units in one formula command.
pub const MAX_FORMULA_COMMAND_UNITS: usize = 32 * 1024;

/// Parsed header data. `trailer` remains opaque until its semantics are proven.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FormulaHeader {
    /// Four-byte control properties.
    pub properties: u32,
    /// Field property byte.
    pub flags: u8,
    /// Original UTF-16LE command, decoded without modifying its contents.
    pub command: String,
    /// Original eight trailing bytes, retained without interpreting them.
    pub trailer: [u8; 8],
}

/// Reason a formula header cannot safely be parsed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FormulaHeaderError {
    /// The record does not contain a complete fixed header or declared data.
    Truncated,
    /// This is not the `%fmu` control.
    WrongControl,
    /// The declared command exceeds the bounded allocation limit.
    CommandTooLong,
    /// Extra data would be discarded by this parser.
    TrailingBytes,
    /// The command is not valid UTF-16.
    InvalidUtf16,
}

/// Borrowed pieces of the observed `<formula>??<format>;;<result>` wire form.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FormulaCommandParts<'a> {
    /// Formula expression, including its initial `=`.
    pub formula: &'a str,
    /// Original result-format pattern.
    pub result_format: &'a str,
    /// Original cached result string.
    pub last_result: &'a str,
}

/// Why a formula command cannot be safely split into the observed wire form.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FormulaCommandError {
    /// Required delimiters or initial expression are absent or out of order.
    Unsupported,
    /// Repeated delimiters make the meaning ambiguous.
    Ambiguous,
}

/// Splits a supported command without changing any bytes or evaluating it.
/// Other syntax must remain unsupported until its semantics are established.
///
/// # Errors
/// Returns an error if the wire syntax is unsupported or ambiguous.
pub fn split_formula_command(
    command: &str,
) -> Result<FormulaCommandParts<'_>, FormulaCommandError> {
    let mut format_matches = command
        .as_bytes()
        .windows(2)
        .enumerate()
        .filter(|(_, pair)| *pair == b"??");
    let format_at = format_matches
        .next()
        .map(|(i, _)| i)
        .ok_or(FormulaCommandError::Unsupported)?;
    if format_matches.next().is_some() {
        return Err(FormulaCommandError::Ambiguous);
    }
    let mut result_matches = command
        .as_bytes()
        .windows(2)
        .enumerate()
        .filter(|(_, pair)| *pair == b";;");
    let result_at = result_matches
        .next()
        .map(|(i, _)| i)
        .ok_or(FormulaCommandError::Unsupported)?;
    if result_matches.next().is_some() {
        return Err(FormulaCommandError::Ambiguous);
    }
    if !command.starts_with('=') || format_at <= 1 || result_at < format_at + 2 {
        return Err(FormulaCommandError::Unsupported);
    }
    Ok(FormulaCommandParts {
        formula: &command[..format_at],
        result_format: &command[format_at + 2..result_at],
        last_result: &command[result_at + 2..],
    })
}

/// Parses one complete CtrlHeader payload. Unrecognized extensions are rejected.
///
/// # Errors
/// Returns an error for non-formula, truncated, oversized or ambiguous data.
pub fn parse_formula_header(data: &[u8]) -> Result<FormulaHeader, FormulaHeaderError> {
    if data.len() < 11 {
        return Err(FormulaHeaderError::Truncated);
    }
    if &data[..4] != b"umf%" {
        return Err(FormulaHeaderError::WrongControl);
    }
    let properties = u32::from_le_bytes([data[4], data[5], data[6], data[7]]);
    let flags = data[8];
    let units = u16::from_le_bytes([data[9], data[10]]) as usize;
    if units > MAX_FORMULA_COMMAND_UNITS {
        return Err(FormulaHeaderError::CommandTooLong);
    }
    let end = 11 + units * 2;
    let expected = end + 8;
    if data.len() < expected {
        return Err(FormulaHeaderError::Truncated);
    }
    if data.len() > expected {
        return Err(FormulaHeaderError::TrailingBytes);
    }
    let encoded: Vec<u16> = data[11..end]
        .chunks_exact(2)
        .map(|c| u16::from_le_bytes([c[0], c[1]]))
        .collect();
    let command = String::from_utf16(&encoded).map_err(|_| FormulaHeaderError::InvalidUtf16)?;
    let mut trailer = [0; 8];
    trailer.copy_from_slice(&data[end..expected]);
    Ok(FormulaHeader {
        properties,
        flags,
        command,
        trailer,
    })
}
