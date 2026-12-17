use hwpforge_convert::ops::{convert_hwp5, ConvertHwp5Options, ConvertOpsWarning};
use hwpforge_convert::ConvertWarning;
use hwpforge_smithy_hwp5::Hwp5Warning;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::env;
use std::fs::{File, OpenOptions};
use std::io::{Cursor, Read, Write};
use std::path::{Path, PathBuf};

mod break_audit;
mod char_effects;
mod column_audit;
mod column_patch;
mod dynamic_fields;
mod font_audit;
mod font_resources;
mod header_footer;
mod horizontal_line;
mod hyperlink_patch;
mod hyperlink_wire;
mod image_assets;
mod image_brush;
mod image_geometry;
mod image_placement;
mod image_refs;
mod image_transform;
mod inline_marks;
mod master;
mod page_audit;
mod page_number_audit;
mod paragraph_audit;
mod rectangle;
mod section_data_audit;
mod section_options;
mod section_presentation;
mod spacing_audit;
mod table_audit;
mod table_margin_audit;
mod table_placement_audit;
mod table_placement_patch;
mod table_zones;
mod text_audit;
mod wrap_audit;

const MAX_BYTES: u64 = 100 * 1024 * 1024;
const SIGNATURE: [u8; 8] = [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1];

fn check_source_protection(data: &[u8]) -> Result<(), String> {
    let mut compound =
        cfb::CompoundFile::open(Cursor::new(data)).map_err(|_| "Invalid HWP compound file")?;
    let mut header = Vec::new();
    compound
        .open_stream("/FileHeader")
        .map_err(|_| "Missing HWP FileHeader")?
        .take(256)
        .read_to_end(&mut header)
        .map_err(|_| "Cannot read HWP FileHeader")?;
    if header.len() != 256
        || &header[..17] != b"HWP Document File"
        || header[17..32].iter().any(|&b| b != 0)
        || header[35] != 5
    {
        return Err("Invalid HWP 5 FileHeader".into());
    }
    let flags = u32::from_le_bytes(header[36..40].try_into().unwrap());
    const PROTECTED: u32 =
        (1 << 1) | (1 << 2) | (1 << 4) | (1 << 7) | (1 << 8) | (1 << 9) | (1 << 10) | (1 << 13);
    if flags & PROTECTED != 0 {
        return Err("Protected HWP is not supported".into());
    }
    if flags & (1 << 14) != 0 {
        return Err("Tracked HWP revisions cannot be preserved".into());
    }
    Ok(())
}

fn parse_args() -> Result<(PathBuf, PathBuf, PathBuf, bool), String> {
    let mut input = None;
    let mut output = None;
    let mut report = None;
    let mut candidate_mode = None;
    let mut args = env::args_os().skip(1);
    while let Some(key) = args.next() {
        let value = args.next().ok_or("Missing argument value")?;
        let slot = match key.to_str() {
            Some("--input") => &mut input,
            Some("--output") => &mut output,
            Some("--report") => &mut report,
            Some("--candidate-mode") => &mut candidate_mode,
            _ => return Err("Unknown argument".into()),
        };
        if slot.replace(PathBuf::from(value)).is_some() {
            return Err("Duplicate argument".into());
        }
    }
    let image_audit = match candidate_mode.as_deref().and_then(|p| p.to_str()) {
        None if candidate_mode.is_none() => false,
        Some("image-audit") => true,
        _ => return Err("Unsupported candidate mode".into()),
    };
    Ok((
        input.ok_or("Missing --input")?,
        output.ok_or("Missing --output")?,
        report.ok_or("Missing --report")?,
        image_audit,
    ))
}

fn direct_child(path: &Path, parent: &Path) -> Result<(), String> {
    let name = path.file_name().ok_or("Invalid file path")?;
    let actual = path
        .parent()
        .ok_or("Missing parent")?
        .canonicalize()
        .map_err(|e| e.to_string())?;
    if actual != parent || name.is_empty() {
        return Err("Worker paths must be direct children of its private directory".into());
    }
    if path
        .symlink_metadata()
        .map(|m| m.file_type().is_symlink())
        .unwrap_or(false)
    {
        return Err("Symbolic link refused".into());
    }
    Ok(())
}

fn audit_warnings(enabled: bool, warnings: &[ConvertOpsWarning]) -> Option<(bool, bool)> {
    if !enabled {
        return None;
    }
    let (mut image, mut formula) = (false, false);
    for warning in warnings {
        match warning {
            ConvertOpsWarning::Convert(ConvertWarning::Hwp5(Hwp5Warning::ProjectionFallback {
                subject: "image.geometry.audit_pending",
                ..
            })) if !image => image = true,
            ConvertOpsWarning::Convert(ConvertWarning::Hwp5(Hwp5Warning::ProjectionFallback {
                subject: "field.formula.audit_pending",
                ..
            })) if !formula => formula = true,
            _ => return None,
        }
    }
    Some((image, formula))
}

fn blocked_reason_codes(warnings: &[ConvertOpsWarning]) -> Vec<&'static str> {
    let mut codes = Vec::new();
    if warnings.iter().any(|warning| {
        matches!(
            warning,
            ConvertOpsWarning::Convert(ConvertWarning::Hwp5(Hwp5Warning::ProjectionFallback {
                subject: "table.cell.flags",
                ..
            }))
        )
    }) {
        codes.push("UNVERIFIED_CELL_FLAGS");
    }
    codes
}

fn is_supported_control_for_review(id: &str) -> bool {
    // The final caller still independently checks every supported record.
    inline_marks::CODES.contains(&id)
        || dynamic_fields::TYPES.iter().any(|(code, _)| *code == id)
        || matches!(
            id,
            "0x73656364"
                | "0x636F6C64"
                | "0x74626C20"
                | "0x67736F20"
                | "0x25666D75"
                | "0x25636C6B"
                | "0x70676E70"
                | "0x25686C6B"
                | "0x68656164"
                | "0x666F6F74"
        )
}

fn convert(input: &Path, output: &Path, report: &Path, image_audit: bool) -> Result<Value, String> {
    let dir = env::current_dir()
        .and_then(|p| p.canonicalize())
        .map_err(|e| e.to_string())?;
    for path in [input, output, report] {
        direct_child(path, &dir)?;
    }
    if output.exists() || report.exists() || input == output || input == report || output == report
    {
        return Err("Output and report must be new distinct files".into());
    }
    let file = File::open(input).map_err(|e| e.to_string())?;
    if !file.metadata().map_err(|e| e.to_string())?.is_file() {
        return Err("Input must be a regular file".into());
    }
    let mut data = Vec::new();
    file.take(MAX_BYTES + 1)
        .read_to_end(&mut data)
        .map_err(|e| e.to_string())?;
    if data.len() as u64 > MAX_BYTES || !data.starts_with(&SIGNATURE) {
        return Err("Input is not a bounded HWP5 file".into());
    }
    check_source_protection(&data)?;
    // Some controls project to changed visible text without a converter warning.
    // Refuse unknown header IDs before projection; the outer independent audit
    // remains mandatory even for this conservative allowlist.
    let census = hwpforge_smithy_hwp5::census_hwp5(&data).map_err(|e| e.to_string())?;
    let controls: Vec<_> = census.sections.iter().flat_map(|s| &s.ctrl_ids).collect();
    let click_count: usize = controls
        .iter()
        .filter(|id| id.ctrl_id_hex == "0x25636C6B")
        .map(|c| c.count)
        .sum();
    let has_click = click_count > 0;
    let mut click_fallbacks = 0usize;
    let mut click_drops = 0usize;
    let mut legacy_drops = 0usize;
    let has_formula = controls.iter().any(|id| id.ctrl_id_hex == "0x25666D75");
    let has_page_number = controls.iter().any(|id| id.ctrl_id_hex == "0x70676E70");
    let has_hyperlink = controls.iter().any(|id| id.ctrl_id_hex == "0x25686C6B");
    let has_header_footer = controls
        .iter()
        .any(|id| matches!(id.ctrl_id_hex.as_str(), "0x68656164" | "0x666F6F74"));
    let mut field_drops = std::collections::HashSet::new();
    let mut field_count = 0usize;
    for (code, name) in dynamic_fields::TYPES {
        let n: usize = controls
            .iter()
            .filter(|c| c.ctrl_id_hex == code)
            .map(|c| c.count)
            .sum();
        if n > 0 {
            field_count += n;
            field_drops.insert(format!(
                "unsupported ctrl '{name}' dropped {n} time(s) during projection"
            ));
        }
    }
    let mark_count: usize = controls
        .iter()
        .filter(|c| inline_marks::CODES.contains(&c.ctrl_id_hex.as_str()))
        .map(|c| c.count)
        .sum();
    let mut bookmarks: usize = controls
        .iter()
        .filter(|c| c.ctrl_id_hex == "0x626F6B6D")
        .map(|c| c.count)
        .sum();
    let compose_count: usize = controls
        .iter()
        .filter(|c| c.ctrl_id_hex == "0x74637073")
        .map(|c| c.count)
        .sum();
    if (field_count > 0 || mark_count > 0)
        && (!image_audit
            || field_count > dynamic_fields::LIMIT
            || mark_count > dynamic_fields::LIMIT
            || has_formula
            || has_hyperlink
            || has_header_footer)
    {
        return Err(
            "Automatic fields require separate verification without mixed field types".into(),
        );
    }
    let link = if has_hyperlink {
        if !image_audit
            || controls.iter().any(|id| {
                !matches!(
                    id.ctrl_id_hex.as_str(),
                    "0x73656364" | "0x636F6C64" | "0x25686C6B"
                )
            })
        {
            return Ok(
                json!({"status":"BLOCKED","engine":"HwpForge Rust","version":"0.16.11","warnings":[{"code":"HYPERLINK_AUDIT_REQUIRED"}],"warningCount":1,"error":"Hyperlink requires independent verification and supported controls"}),
            );
        }
        match hyperlink_wire::collect(&data) {
            Ok(links) if !links.is_empty() && links.len() <= 1024 => Some(links),
            _ => {
                return Ok(
                    json!({"status":"BLOCKED","engine":"HwpForge Rust","version":"0.16.11","warnings":[{"code":"HYPERLINK_UNSUPPORTED"}],"warningCount":1,"error":"Hyperlink structure or options are not supported"}),
                )
            }
        }
    } else {
        None
    };
    if controls
        .iter()
        .any(|id| !is_supported_control_for_review(&id.ctrl_id_hex))
        || ((has_click || has_formula || has_page_number || has_header_footer) && !image_audit)
    {
        return Ok(
            json!({"status":"BLOCKED","engine":"HwpForge Rust","version":"0.16.11","warnings":[{"code":"UNVERIFIED_SOURCE_CONTROL"}],"warningCount":1,"error":"Source control has no independent preservation check"}),
        );
    }
    let result = convert_hwp5(&data, &ConvertHwp5Options::default()).map_err(|e| e.to_string())?;
    let is_repairable_spacing = |warning: &ConvertOpsWarning| {
        matches!(
            warning,
            ConvertOpsWarning::Convert(ConvertWarning::Hwp5(Hwp5Warning::ProjectionFallback {
                subject: "style.para_shape.auto_spacing"
                    | "style.para_shape.border_offsets"
                    | "style.para_shape.border_connect"
                    | "style.para_shape.border_ignore_margin"
                    | "style.para_shape.font_line_height",
                ..
            }))
        )
    };
    let needs_spacing_repair = result.warnings.iter().any(is_repairable_spacing);
    // section_options parses the complete raw header, rejects unverified
    // combinations and rechecks the emitted startNum in every section.
    let remaining_warnings: Vec<_> = result.warnings.iter().filter(|w| {
        if let ConvertOpsWarning::Convert(ConvertWarning::Hwp5(Hwp5Warning::DroppedControl {
            control: "unknown_control", reason,
        })) = w {
            // Consume only the exact per-kind count before reconstruction.
            if field_drops.remove(reason) { return false; }
            if click_count > 0 && click_drops == 0 {
                if let Some(n) = reason.strip_prefix("unsupported ctrl '%clk' dropped ")
                    .and_then(|s| s.strip_suffix(" time(s) during projection"))
                    .and_then(|s| s.parse::<usize>().ok()).filter(|n| *n > 0 && *n <= click_count) {
                    // Every such omission needs an exact matching warning AND an
                    // independently reconstructed, count-checked blank prompt.
                    click_drops = n;
                    return false;
                }
            }
            // Old packed compose labels may not be projected. Every marker,
            // header and preserved character reference is checked downstream.
            if compose_count > 0 && *reason == format!("unsupported ctrl 'tcps' dropped {compose_count} time(s) during projection") {
                return false;
            }
        }
        // The decoder emits one matching grammar warning per pass for old
        // literal prompts. Their record shape, command and count must be
        // verified independently below, including the two warning passes.
        if image_audit && legacy_drops < click_count.saturating_mul(2) && matches!(w,
            ConvertOpsWarning::Convert(ConvertWarning::Hwp5(Hwp5Warning::DroppedControl {
                 control: "clickhere", reason,
            })) if reason == "malformed %clk CtrlHeader payload (command does not match Clickhere:set grammar); dropping press-field metadata") {
            legacy_drops += 1;
            return false;
        }
        if click_fallbacks < click_count && matches!(w, ConvertOpsWarning::Convert(ConvertWarning::Hwp5(
            Hwp5Warning::ProjectionFallback { subject:"field.clickhere", reason }
        )) if reason == "click-here press-field metadata unavailable; preserving only visible text") {
            click_fallbacks += 1;
            return false;
        }
        if bookmarks > 0 && matches!(w, ConvertOpsWarning::Convert(ConvertWarning::Hwp5(
            Hwp5Warning::ProjectionFallback { subject:"field.bookmark_point", .. }
        ))) {
            bookmarks -= 1;
            return false;
        }
        !is_repairable_spacing(w) && !matches!(w,
        ConvertOpsWarning::Convert(ConvertWarning::Hwp5(Hwp5Warning::ProjectionFallback {
            subject: "section.begin_num" | "style.char_shape.outline_kind" | "style.char_shape.shadow_kind" |
                "style.char_shape.shadow_color" | "style.char_shape.shadow_offset", ..
        }))
    )}).cloned().collect();
    if !field_drops.is_empty() {
        return Err("Unexpected projection of automatic fields".into());
    }
    let mut warnings: Vec<Value> = remaining_warnings
        .iter()
        .take(32)
        .map(|w| {
            let parts = w.parts();
            json!({"code": parts.code, "message": parts.message, "location": parts.location})
        })
        .collect();
    let audit = audit_warnings(image_audit, &remaining_warnings);
    if (!remaining_warnings.is_empty() && audit.is_none())
        || (has_formula && !audit.is_some_and(|(_, formula)| formula))
    {
        // Count structurally parseable formula headers without exposing command
        // contents. This does not turn a warning into a successful conversion.
        let formula_headers =
            if result.warnings.iter().any(|w| {
                let message = w.parts().message;
                message.contains("%fmu") || message.contains("formula field")
            }) {
                Some(census.sections.iter().fold(
                    (0usize, 0usize),
                    |(parsed, rejected), section| {
                        (
                            parsed.saturating_add(section.formula_headers.parsed),
                            rejected.saturating_add(section.formula_headers.rejected),
                        )
                    },
                ))
            } else {
                None
            };
        return Ok(
            json!({"status":"BLOCKED","engine":"HwpForge Rust","version":"0.16.11","warnings":warnings,"warningCount":remaining_warnings.len(),"reasonCodes":blocked_reason_codes(&remaining_warnings),"formulaHeaders":formula_headers.map(|(parsed, rejected)| json!({"parsed":parsed,"rejected":rejected})),"error":"Conversion reported unsupported or changed content"}),
        );
    }
    let bytes = if let Some(ref links) = link {
        hyperlink_patch::patch_archive(&result.bytes, links)?
    } else {
        result.bytes
    };
    let bytes = text_audit::auto_spacing::patch_archive(&data, bytes, needs_spacing_repair)?;
    let bytes = table_placement_patch::patch_archive(&data, &bytes)?;
    let bytes = column_patch::patch_archive(&data, &bytes)?;
    let (bytes, prompts, legacy, master_page) =
        section_presentation::patch_archive(&data, &bytes, field_count, mark_count, click_count)?;
    if master_page && !image_audit {
        return Err("Master pages require independent verification".into());
    }
    if legacy_drops != legacy * 2
        || click_fallbacks != click_drops + legacy
        || click_fallbacks > prompts
    {
        return Err("Unverified click field projection".into());
    }
    let bytes = if has_header_footer {
        header_footer::patch_archive(&data, &bytes)?
    } else {
        bytes
    };
    if bytes.len() as u64 > MAX_BYTES || !bytes.starts_with(b"PK\x03\x04") {
        return Err("Invalid HWPX output".into());
    }
    let (hyphen_inferred, transient_cells, image_fills, lines, rectangles) =
        match text_audit::compare(&data, &bytes) {
            Ok(summary) => summary,
            Err(reason) => {
                return Ok(
                    json!({"status":"BLOCKED","engine":"HwpForge Rust","version":"0.16.11","warnings":[{"code":"PRESERVATION_AUDIT_FAILED"}],"warningCount":1,"error":reason}),
                )
            }
        };
    if (image_fills || lines || rectangles) && !image_audit {
        return Err("Image fills, lines and rectangles require independent verification".into());
    }
    if transient_cells > 0 {
        if !image_audit {
            return Ok(
                json!({"status":"BLOCKED","engine":"HwpForge Rust","version":"0.16.11","warnings":[{"code":"CELL_STATE_AUDIT_REQUIRED"}],"warningCount":1,"error":"HWP-only cell state requires independent verification and an explicit warning"}),
            );
        }
        warnings.push(json!({"code":"PROJECTION_FALLBACK","message":"table.cell.state.audit_pending: HWP-only cell state requires independent verification and disclosure","location":null}));
    }
    let hash = format!("{:x}", Sha256::digest(&bytes));
    let mut out = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(output)
        .map_err(|e| e.to_string())?;
    out.write_all(&bytes)
        .and_then(|_| out.sync_all())
        .map_err(|e| e.to_string())?;
    let (pending_image, pending_formula) = audit.unwrap_or((false, false));
    let mut audits = Vec::new();
    if master_page {
        audits.push("master_page");
    }
    if pending_image {
        audits.push("image");
    }
    if image_fills {
        audits.push("image_fill");
    }
    if lines {
        audits.push("line");
    }
    if rectangles {
        audits.push("rectangle");
    }
    if field_count > 0 {
        audits.push("dynamic_fields");
    }
    if mark_count > 0 {
        audits.push("inline_marks");
    }
    if has_click {
        audits.push(if prompts > 0 { "click_prompt" } else { "click" });
    }
    if pending_formula {
        audits.push("formula");
    }
    if has_page_number {
        audits.push("page_number");
    }
    if has_hyperlink {
        audits.push("hyperlink");
    }
    if has_header_footer {
        audits.push("header_footer");
    }
    if transient_cells > 0 {
        audits.push("cell_state");
    }
    Ok(if !audits.is_empty() {
        json!({"status":"PENDING_AUDIT","engine":"HwpForge Rust","version":"0.16.11","audits":audits,"warnings":warnings,"warningCount":remaining_warnings.len()+usize::from(transient_cells>0),"transientCellCount":transient_cells,"outputSha256":hash,"nativeHyphenMappingUnverified":hyphen_inferred})
    } else {
        json!({"status":"PASS","engine":"HwpForge Rust","version":"0.16.11","warnings":[],"warningCount":0,"outputSha256":hash,"nativeHyphenMappingUnverified":hyphen_inferred})
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn warning(subject: &'static str) -> ConvertOpsWarning {
        ConvertOpsWarning::Convert(ConvertWarning::Hwp5(Hwp5Warning::ProjectionFallback {
            subject,
            reason: "test".to_owned(),
        }))
    }

    #[test]
    fn audit_candidates_require_known_unique_warnings_and_explicit_mode() {
        assert_eq!(
            audit_warnings(true, &[warning("image.geometry.audit_pending")]),
            Some((true, false))
        );
        assert_eq!(
            audit_warnings(
                true,
                &[
                    warning("field.formula.audit_pending"),
                    warning("image.geometry.audit_pending")
                ]
            ),
            Some((true, true))
        );
        assert_eq!(
            audit_warnings(false, &[warning("image.geometry.audit_pending")]),
            None
        );
        assert_eq!(audit_warnings(true, &[]), Some((false, false)));
        assert_eq!(
            audit_warnings(true, &[warning("image.geometry.unsupported")]),
            None
        );
        assert_eq!(
            audit_warnings(
                true,
                &[
                    warning("field.formula.audit_pending"),
                    warning("field.formula.audit_pending")
                ]
            ),
            None
        );
        assert_eq!(
            audit_warnings(
                true,
                &[
                    warning("image.geometry.audit_pending"),
                    warning("table.cell.flags")
                ]
            ),
            None
        );
    }

    #[test]
    fn blocked_cell_reason_is_deduplicated_and_content_free() {
        assert_eq!(
            blocked_reason_codes(&[warning("table.cell.flags"), warning("table.cell.flags")]),
            vec!["UNVERIFIED_CELL_FLAGS"]
        );
        assert!(blocked_reason_codes(&[warning("another.subject")]).is_empty());
        let mut many = (0..40)
            .map(|_| warning("another.subject"))
            .collect::<Vec<_>>();
        many.push(warning("table.cell.flags"));
        assert_eq!(blocked_reason_codes(&many), vec!["UNVERIFIED_CELL_FLAGS"]);
    }

    #[test]
    fn unknown_control_ids_never_use_the_verified_path() {
        for id in [
            "0x73656364",
            "0x636F6C64",
            "0x74626C20",
            "0x67736F20",
            "0x25666D75",
            "0x25636C6B",
            "0x70676E70",
            "0x25686C6B",
        ] {
            assert!(is_supported_control_for_review(id));
        }
        for id in ["0x2568756E", "0x00000000", "0x636f6c64", "", "0x74626C200"] {
            assert!(!is_supported_control_for_review(id));
        }
    }
}

fn main() {
    let (input, output, report, image_audit) = match parse_args() {
        Ok(v) => v,
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(2)
        }
    };
    let dir = match env::current_dir().and_then(|p| p.canonicalize()) {
        Ok(dir) => dir,
        Err(_) => {
            eprintln!("Cannot resolve private directory");
            std::process::exit(2)
        }
    };
    if [input.as_path(), output.as_path(), report.as_path()]
        .iter()
        .any(|p| direct_child(p, &dir).is_err())
        || input == output
        || input == report
        || output == report
        || output.exists()
        || report.exists()
    {
        eprintln!("Unsafe worker paths");
        std::process::exit(2);
    }
    let response = convert(&input, &output, &report, image_audit).unwrap_or_else(|e| json!({"status":"BLOCKED","engine":"HwpForge Rust","version":"0.16.11","warnings":[],"error":e}));
    // The caller owns the private directory and independently validates output.
    let write_result = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&report)
        .and_then(|mut file| file.write_all(response.to_string().as_bytes()));
    if write_result.is_err() {
        eprintln!("Cannot create report");
        std::process::exit(2);
    }
    println!(
        "{{\"status\":\"{}\"}}",
        response["status"].as_str().unwrap_or("BLOCKED")
    );
    if response["status"] != "PASS" && response["status"] != "PENDING_AUDIT" {
        std::process::exit(2);
    }
}
