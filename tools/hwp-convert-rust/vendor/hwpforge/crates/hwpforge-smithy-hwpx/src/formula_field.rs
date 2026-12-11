//! Strict HWPX FORMULA field run construction for the observed five-parameter form.
//!
//! This low-level encoder does not prove that an HWP source field maps to it,
//! evaluate formulas, or establish Hancom rendering or recalculation fidelity.

use crate::encoder::escape_xml;
use crate::inline_text::build_text_element_xml;

/// Error from formula field construction.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FormulaXmlError {
    /// The source command does not match the supplied components exactly.
    CommandMismatch,
    /// The requested begin ID is not a positive signed 32-bit value.
    InvalidId,
    /// At least one value contains an XML-forbidden or normalized character.
    InvalidXmlCharacter,
}

/// The source command and the components recovered from it.
pub struct FormulaXmlValues<'a> {
    /// Original command string, retained verbatim.
    pub command: &'a str,
    /// Expression beginning with `=`.
    pub formula: &'a str,
    /// Formatting pattern between `??` and `;;`.
    pub result_format: &'a str,
    /// Cached result inside the command.
    pub last_result: &'a str,
    /// Cached visible field body, retained separately.
    pub display_text: &'a str,
}

fn xml_preserves_text(value: &str) -> bool {
    value.chars().all(|ch| matches!(ch, '\t' | '\n' | '\u{20}'..='\u{D7FF}' | '\u{E000}'..='\u{FFFD}' | '\u{10000}'..='\u{10FFFF}'))
}

/// Builds a single HWPX formula field run in the observed five-parameter form.
///
/// The caller must allocate a document-unique `begin_id` and independently
/// verify the source field's properties, anchor and corresponding output.
///
/// # Errors
/// Returns an error on inconsistent components, invalid ID, or lossy XML text.
pub fn encode_formula_run(
    values: &FormulaXmlValues<'_>,
    char_pr_id_ref: u32,
    begin_id: u32,
) -> Result<String, FormulaXmlError> {
    if begin_id == 0 || begin_id > i32::MAX as u32 {
        return Err(FormulaXmlError::InvalidId);
    }
    if !values.formula.starts_with('=')
        || values.formula.len() <= 1
        || values
            .command
            .as_bytes()
            .windows(2)
            .filter(|p| *p == b"??")
            .count()
            != 1
        || values
            .command
            .as_bytes()
            .windows(2)
            .filter(|p| *p == b";;")
            .count()
            != 1
        || format!(
            "{}??{};;{}",
            values.formula, values.result_format, values.last_result
        ) != values.command
    {
        return Err(FormulaXmlError::CommandMismatch);
    }
    if [
        values.command,
        values.formula,
        values.result_format,
        values.last_result,
        values.display_text,
    ]
    .iter()
    .any(|v| !xml_preserves_text(v))
    {
        return Err(FormulaXmlError::InvalidXmlCharacter);
    }
    let command = escape_xml(values.command);
    let formula = escape_xml(values.formula);
    let result_format = escape_xml(values.result_format);
    let last_result = escape_xml(values.last_result);
    let display = build_text_element_xml(values.display_text);
    Ok(format!(
        concat!(
            r#"<hp:run charPrIDRef="{cpr}"><hp:ctrl>"#,
            r#"<hp:fieldBegin id="{id}" type="FORMULA" name="" editable="0" dirty="0" zorder="-1" fieldid="627469685" metaTag="">"#,
            r#"<hp:parameters cnt="5" name=""><hp:integerParam name="Prop">8</hp:integerParam>"#,
            r#"<hp:stringParam name="Command" xml:space="preserve">{command}</hp:stringParam>"#,
            r#"<hp:stringParam name="Formula" xml:space="preserve">{formula}</hp:stringParam>"#,
            r#"<hp:stringParam name="ResultFormat" xml:space="preserve">{result_format}</hp:stringParam>"#,
            r#"<hp:stringParam name="LastResult" xml:space="preserve">{last_result}</hp:stringParam>"#,
            r#"</hp:parameters></hp:fieldBegin></hp:ctrl>{display}"#,
            r#"<hp:ctrl><hp:fieldEnd beginIDRef="{id}" fieldid="627469685"/></hp:ctrl><hp:t/></hp:run>"#
        ),
        cpr = char_pr_id_ref,
        id = begin_id,
        command = command,
        formula = formula,
        result_format = result_format,
        last_result = last_result,
        display = display
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn emits_a_well_formed_field_with_exact_escaped_parts_and_paired_ids() {
        let values = FormulaXmlValues {
            command: "=IF(A1<2??%g,;;A&B)",
            formula: "=IF(A1<2",
            result_format: "%g,",
            last_result: "A&B)",
            display_text: "A&B)",
        };
        let xml = encode_formula_run(&values, 3, 42).unwrap();
        assert!(xml.contains(r#"type="FORMULA""#));
        assert!(xml.contains(
            r#"name="Command" xml:space="preserve">=IF(A1&lt;2??%g,;;A&amp;B)</hp:stringParam>"#
        ));
        assert!(xml.contains(r#"name="Formula" xml:space="preserve">=IF(A1&lt;2</hp:stringParam>"#));
        assert!(xml.contains("<hp:t>A&amp;B)</hp:t>"));
        assert!(xml.contains(r#"<hp:fieldEnd beginIDRef="42" fieldid="627469685"/>"#));
        let start = xml.find("<hp:fieldBegin").unwrap();
        let end = xml.find("</hp:fieldBegin>").unwrap() + "</hp:fieldBegin>".len();
        let field: crate::schema::section::HxFieldBegin =
            quick_xml::de::from_str(&xml[start..end]).unwrap();
        assert_eq!(field.id, "42");
        assert_eq!(field.field_type, "FORMULA");
        let params = field.parameters.unwrap();
        assert_eq!(params.cnt, 5);
        assert_eq!(params.integer_params[0].name, "Prop");
        assert_eq!(params.integer_params[0].value, "8");
        let read = |name: &str| {
            params
                .string_params
                .iter()
                .find(|p| p.name == name)
                .unwrap()
                .value
                .as_str()
        };
        assert_eq!(read("Command"), values.command);
        assert_eq!(read("Formula"), values.formula);
        assert_eq!(read("ResultFormat"), values.result_format);
        assert_eq!(read("LastResult"), values.last_result);
        let mut reader = quick_xml::Reader::from_str(&xml);
        loop {
            match reader.read_event() {
                Ok(quick_xml::events::Event::Eof) => break,
                Ok(_) => {}
                Err(e) => panic!("invalid XML: {e}"),
            }
        }
    }

    #[test]
    fn rejects_command_mismatch_invalid_ids_and_lossy_xml() {
        let mut values = FormulaXmlValues {
            command: "=1??%g;;1",
            formula: "=1",
            result_format: "%g",
            last_result: "1",
            display_text: "1",
        };
        assert_eq!(
            encode_formula_run(&values, 0, 0).unwrap_err(),
            FormulaXmlError::InvalidId
        );
        assert_eq!(
            encode_formula_run(&values, 0, u32::MAX).unwrap_err(),
            FormulaXmlError::InvalidId
        );
        values.last_result = "2";
        assert_eq!(
            encode_formula_run(&values, 0, 42).unwrap_err(),
            FormulaXmlError::CommandMismatch
        );
        values.command = "=1???%g;;1";
        values.formula = "=1?";
        values.last_result = "1";
        assert_eq!(
            encode_formula_run(&values, 0, 42).unwrap_err(),
            FormulaXmlError::CommandMismatch
        );
        values.command = "=1??%g;;1";
        values.formula = "=1";
        values.last_result = "1";
        values.display_text = "1\r2";
        assert_eq!(
            encode_formula_run(&values, 0, 42).unwrap_err(),
            FormulaXmlError::InvalidXmlCharacter
        );
        values.display_text = "1\0";
        assert_eq!(
            encode_formula_run(&values, 0, 42).unwrap_err(),
            FormulaXmlError::InvalidXmlCharacter
        );
    }
}
