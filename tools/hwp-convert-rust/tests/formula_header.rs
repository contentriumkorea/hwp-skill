use hwpforge_smithy_hwp5::formula::{parse_formula_header, FormulaHeaderError};

#[test]
fn formula_command_parts_are_lossless_and_reject_ambiguity() {
    use hwpforge_smithy_hwp5::formula::{split_formula_command, FormulaCommandError};
    let original = "=SUM(B?:E?)??%g,;;5,710";
    let parts = split_formula_command(original).unwrap();
    assert_eq!(parts.formula, "=SUM(B?:E?)");
    assert_eq!(parts.result_format, "%g,");
    assert_eq!(parts.last_result, "5,710");
    assert_eq!(
        format!(
            "{}??{};;{}",
            parts.formula, parts.result_format, parts.last_result
        ),
        original
    );
    assert_eq!(
        split_formula_command("=1??x??y;;1").unwrap_err(),
        FormulaCommandError::Ambiguous
    );
    assert_eq!(
        split_formula_command("=1??x;;1;;2").unwrap_err(),
        FormulaCommandError::Ambiguous
    );
    assert_eq!(
        split_formula_command("=1???x;;1").unwrap_err(),
        FormulaCommandError::Ambiguous
    );
    assert_eq!(
        split_formula_command("=1??x;;;1").unwrap_err(),
        FormulaCommandError::Ambiguous
    );
    assert_eq!(
        split_formula_command("1??x;;1").unwrap_err(),
        FormulaCommandError::Unsupported
    );
    assert_eq!(
        split_formula_command("=1;;1??x").unwrap_err(),
        FormulaCommandError::Unsupported
    );
}

#[test]
fn source_formula_header_can_be_emitted_as_a_hwpx_field_run() {
    use hwpforge_smithy_hwp5::formula::split_formula_command;
    use hwpforge_smithy_hwpx::formula_field::{encode_formula_run, FormulaXmlValues};
    let source = field("=SUM(B?:E?)??%g,;;5,710");
    let parsed = parse_formula_header(&source).unwrap();
    let parts = split_formula_command(&parsed.command).unwrap();
    let values = FormulaXmlValues {
        command: &parsed.command,
        formula: parts.formula,
        result_format: parts.result_format,
        last_result: parts.last_result,
        display_text: "5,710",
    };
    let xml = encode_formula_run(&values, 4, 123).unwrap();
    assert!(xml.contains("=SUM(B?:E?)??%g,;;5,710"));
    assert!(xml.contains(r#"type="FORMULA""#));
    assert!(xml.contains(r#"beginIDRef="123""#));
    assert!(xml.contains("<hp:t>5,710</hp:t>"));
}

fn field(command: &str) -> Vec<u8> {
    let units: Vec<u16> = command.encode_utf16().collect();
    let mut bytes = b"umf%".to_vec();
    bytes.extend_from_slice(&0x0012_3456u32.to_le_bytes());
    bytes.push(8);
    bytes.extend_from_slice(&(units.len() as u16).to_le_bytes());
    for unit in units {
        bytes.extend_from_slice(&unit.to_le_bytes());
    }
    bytes.extend_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
    bytes
}

#[test]
fn preserves_formula_command_and_all_header_fields() {
    let command = "=SUM(B?:E?)??%g,;;5,710";
    let parsed = parse_formula_header(&field(command)).unwrap();
    assert_eq!(parsed.properties, 0x0012_3456);
    assert_eq!(parsed.flags, 8);
    assert_eq!(parsed.command, command);
    assert_eq!(parsed.trailer, [1, 2, 3, 4, 5, 6, 7, 8]);
}

#[test]
fn counts_utf16_code_units_and_rejects_invalid_input() {
    let valid = field("=SUM(😀)??%g;;0");
    assert_eq!(
        parse_formula_header(&valid).unwrap().command,
        "=SUM(😀)??%g;;0"
    );
    assert_eq!(
        parse_formula_header(&valid[..valid.len() - 1]).unwrap_err(),
        FormulaHeaderError::Truncated
    );
    let mut extra = valid.clone();
    extra.push(0);
    assert_eq!(
        parse_formula_header(&extra).unwrap_err(),
        FormulaHeaderError::TrailingBytes
    );
    let mut wrong_id = valid.clone();
    wrong_id[0] = b'x';
    assert_eq!(
        parse_formula_header(&wrong_id).unwrap_err(),
        FormulaHeaderError::WrongControl
    );
    let mut too_long = valid.clone();
    too_long[9..11].copy_from_slice(&u16::MAX.to_le_bytes());
    assert_eq!(
        parse_formula_header(&too_long).unwrap_err(),
        FormulaHeaderError::CommandTooLong
    );
    let mut invalid_utf16 = field("A");
    invalid_utf16[11..13].copy_from_slice(&0xd800u16.to_le_bytes());
    assert_eq!(
        parse_formula_header(&invalid_utf16).unwrap_err(),
        FormulaHeaderError::InvalidUtf16
    );
}
