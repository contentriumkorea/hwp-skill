//! End-to-end native-worker smoke tests, usable unchanged on Windows and macOS.
use flate2::read::DeflateDecoder;
use hwpforge_smithy_hwpx::HwpxDecoder;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::sync::atomic::{AtomicU64, Ordering};
use std::{
    fs,
    io::{Cursor, Read, Write},
    path::PathBuf,
    process::Command,
    time::{SystemTime, UNIX_EPOCH},
};

static WORKSPACE_COUNTER: AtomicU64 = AtomicU64::new(0);

const FIXTURE: &[u8] = include_bytes!("../../../tests/fixtures/source/native-fixture.hwp");

struct Workspace(PathBuf);
impl Workspace {
    fn new() -> Self {
        let repo = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../..")
            .canonicalize()
            .unwrap();
        let root = repo.join("tmp");
        fs::create_dir_all(&root).unwrap();
        let root = root.canonicalize().unwrap();
        assert!(
            root.starts_with(&repo),
            "test workspace must stay inside the project"
        );
        let name = format!(
            "rust-worker-test-{}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos(),
            WORKSPACE_COUNTER.fetch_add(1, Ordering::Relaxed)
        );
        let path = root.join(name);
        fs::create_dir(&path).unwrap();
        Self(path.canonicalize().unwrap())
    }
    fn path(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }
}
impl Drop for Workspace {
    fn drop(&mut self) {
        for name in ["입력.hwp", "결과.hwpx", "report.json"] {
            let _ = fs::remove_file(self.path(name));
        }
        let _ = fs::remove_dir(&self.0);
    }
}

fn read_stream(compound: &mut cfb::CompoundFile<Cursor<&[u8]>>, path: &str) -> Vec<u8> {
    let mut result = Vec::new();
    compound
        .open_stream(path)
        .unwrap()
        .read_to_end(&mut result)
        .unwrap();
    result
}

fn clean_fixture(cell_flags: u16) -> Vec<u8> {
    clean_fixture_with_margins(cell_flags, None)
}

fn fixture_with_header() -> Vec<u8> {
    fn record(tag: u32, level: u32, payload: &[u8]) -> Vec<u8> {
        assert!(payload.len() < 0xfff);
        let mut x = (tag | (level << 10) | ((payload.len() as u32) << 20))
            .to_le_bytes()
            .to_vec();
        x.extend_from_slice(payload);
        x
    }
    let mut c = cfb::CompoundFile::open(Cursor::new(clean_fixture(0))).unwrap();
    let mut original = Vec::new();
    c.open_stream("/BodyText/Section0")
        .unwrap()
        .read_to_end(&mut original)
        .unwrap();
    let mut body = Vec::new();
    let mut at = 0usize;
    let mut root = 0usize;
    let mut inserted = false;
    while at < original.len() {
        let word = u32::from_le_bytes(original[at..at + 4].try_into().unwrap());
        let tag = word & 0x3ff;
        let level = (word >> 10) & 0x3ff;
        let mut size = (word >> 20) as usize;
        let start = at;
        at += 4;
        if size == 0xfff {
            size = u32::from_le_bytes(original[at..at + 4].try_into().unwrap()) as usize;
            at += 4;
        }
        let end = at + size;
        let mut payload = original[at..end].to_vec();
        at = end;
        if tag == 0x42 && level == 0 {
            root += 1;
        }
        if root == 1 && tag == 0x42 && level == 0 {
            let count = u32::from_le_bytes(payload[..4].try_into().unwrap());
            payload[..4].copy_from_slice(&(count + 8).to_le_bytes());
            let mask = u32::from_le_bytes(payload[4..8].try_into().unwrap());
            payload[4..8].copy_from_slice(&(mask | 0x10000).to_le_bytes());
        }
        if root == 1 && tag == 0x43 && level == 1 {
            assert_eq!(&payload[2..6], b"dces");
            assert_eq!(&payload[18..22], b"dloc");
            let mut marker = [0u8; 16];
            marker[0] = 16;
            marker[2..6].copy_from_slice(b"daeh");
            marker[14] = 16;
            payload.splice(32..32, marker);
        }
        if root == 1 && (tag == 0x42 && level == 0 || tag == 0x43 && level == 1) {
            body.extend(record(tag, level, &payload));
        } else {
            body.extend_from_slice(&original[start..end]);
        }
        if root == 1 && tag == 0x47 && level == 1 && payload.starts_with(b"dloc") {
            let mut ctrl = [0u8; 12];
            ctrl[..4].copy_from_slice(b"daeh");
            ctrl[8] = 3;
            body.extend(record(0x47, 1, &ctrl));
            let mut list = [0u8; 34];
            list[0] = 1;
            list[8..12].copy_from_slice(&42520u32.to_le_bytes());
            list[12..16].copy_from_slice(&4252u32.to_le_bytes());
            body.extend(record(0x48, 2, &list));
            let mut para = [0u8; 24];
            para[..4].copy_from_slice(&0x8000_0007u32.to_le_bytes());
            para[12] = 1;
            body.extend(record(0x42, 2, &para));
            let text: Vec<u8> = "Header\r"
                .encode_utf16()
                .flat_map(u16::to_le_bytes)
                .collect();
            body.extend(record(0x43, 3, &text));
            body.extend(record(0x44, 3, &[0u8; 8]));
            inserted = true;
        }
    }
    assert!(inserted);
    c.remove_stream("/BodyText/Section0").unwrap();
    c.create_stream("/BodyText/Section0")
        .unwrap()
        .write_all(&body)
        .unwrap();
    c.into_inner().into_inner()
}

#[test]
fn native_worker_requires_header_footer_audit_and_preserves_geometry() {
    let input = fixture_with_header();
    let before = Sha256::digest(&input);
    let w = Workspace::new();
    let (result, report) = run_worker(&w, &input);
    assert!(!result.status.success());
    assert_eq!(report["status"], "BLOCKED");
    assert!(!w.path("결과.hwpx").exists());
    let w = Workspace::new();
    let (result, report) = run_worker_mode(&w, &input, true);
    assert!(result.status.success(), "{report}");
    assert_eq!(report["status"], "PENDING_AUDIT");
    assert_eq!(report["audits"], serde_json::json!(["header_footer"]));
    let output = fs::read(w.path("결과.hwpx")).unwrap();
    let mut z = zip::ZipArchive::new(Cursor::new(&output)).unwrap();
    let mut section = String::new();
    z.by_name("Contents/section0.xml")
        .unwrap()
        .read_to_string(&mut section)
        .unwrap();
    assert!(section.contains("<hp:header"));
    assert!(section.contains("textWidth=\"42520\""));
    assert!(section.contains("textHeight=\"4252\""));
    assert_eq!(
        Sha256::digest(fs::read(w.path("입력.hwp")).unwrap()),
        before
    );
}

fn fixture_with_auto_spacing(flags: u32) -> Vec<u8> {
    with_auto_spacing(clean_fixture(0), flags)
}

fn with_auto_spacing(input: Vec<u8>, flags: u32) -> Vec<u8> {
    assert_eq!(flags & !0x30, 0);
    let mut compound = cfb::CompoundFile::open(Cursor::new(input)).unwrap();
    let mut info = Vec::new();
    compound
        .open_stream("/DocInfo")
        .unwrap()
        .read_to_end(&mut info)
        .unwrap();
    let mut pos = 0usize;
    let mut changed = 0;
    while pos < info.len() {
        let word = u32::from_le_bytes(info[pos..pos + 4].try_into().unwrap());
        let tag = word & 0x3ff;
        let mut size = (word >> 20) as usize;
        pos += 4;
        if size == 0xfff {
            size = u32::from_le_bytes(info[pos..pos + 4].try_into().unwrap()) as usize;
            pos += 4;
        }
        if tag == 0x19 {
            assert!(size >= 46);
            let prior = u32::from_le_bytes(info[pos + 42..pos + 46].try_into().unwrap());
            info[pos + 42..pos + 46].copy_from_slice(&((prior & !0x30) | flags).to_le_bytes());
            changed += 1;
        }
        pos += size;
    }
    assert!(changed > 0);
    compound
        .open_stream("/DocInfo")
        .unwrap()
        .write_all(&info)
        .unwrap();
    compound.into_inner().into_inner()
}

#[test]
fn native_worker_preserves_automatic_spacing_without_changing_input() {
    for flags in [0u32, 0x10, 0x20, 0x30] {
        let workspace = Workspace::new();
        let input = fixture_with_auto_spacing(flags);
        let before = Sha256::digest(&input);
        let (result, report) = run_worker(&workspace, &input);
        assert!(result.status.success(), "flags={flags:x}: {report}");
        assert_eq!(report["status"], "PASS");
        let output = fs::read(workspace.path("결과.hwpx")).unwrap();
        let mut zip = zip::ZipArchive::new(Cursor::new(&output)).unwrap();
        let mut header = String::new();
        zip.by_name("Contents/header.xml")
            .unwrap()
            .read_to_string(&mut header)
            .unwrap();
        let expected = format!(
            "eAsianEng=\"{}\" eAsianNum=\"{}\"",
            u8::from(flags & 0x10 != 0),
            u8::from(flags & 0x20 != 0)
        );
        assert!(header.contains(&expected), "flags={flags:x}");
        assert_eq!(
            Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
            before
        );
    }
}

#[test]
fn automatic_spacing_does_not_allow_unsupported_cell_flags() {
    let workspace = Workspace::new();
    let input = with_auto_spacing(clean_fixture(0x0200), 0x30);
    let before = Sha256::digest(&input);
    let (result, report) = run_worker(&workspace, &input);
    assert!(!result.status.success());
    assert_eq!(report["status"], "BLOCKED");
    assert!(!workspace.path("결과.hwpx").exists());
    assert_eq!(
        Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
        before
    );
}

fn clean_fixture_with_margins(cell_flags: u16, margins: Option<[u16; 4]>) -> Vec<u8> {
    clean_fixture_with_options(cell_flags, margins, None, None)
}

fn clean_fixture_with_options(
    cell_flags: u16,
    margins: Option<[u16; 4]>,
    position: Option<(u32, i32, i32, i32)>,
    size: Option<(u32, u32)>,
) -> Vec<u8> {
    let mut original = cfb::CompoundFile::open(Cursor::new(FIXTURE)).unwrap();
    let mut header = read_stream(&mut original, "/FileHeader");
    let mut docinfo = read_stream(&mut original, "/DocInfo");
    let mut body = read_stream(&mut original, "/BodyText/Section0");
    if u32::from_le_bytes(header[36..40].try_into().unwrap()) & 1 != 0 {
        let inflate = |bytes: &[u8]| {
            let mut out = Vec::new();
            DeflateDecoder::new(bytes).read_to_end(&mut out).unwrap();
            out
        };
        docinfo = inflate(&docinfo);
        body = inflate(&body);
    }
    header[36..40].copy_from_slice(&0u32.to_le_bytes());
    let mut roots = Vec::new();
    let mut offset = 0usize;
    let mut first_cell = None;
    let mut first_table = None;
    while offset < body.len() {
        let word = u32::from_le_bytes(body[offset..offset + 4].try_into().unwrap());
        let tag = word & 0x3ff;
        let level = (word >> 10) & 0x3ff;
        if tag == 0x42 && level == 0 {
            roots.push(offset);
        }
        if tag == 0x48 && level == 2 && first_cell.is_none() {
            first_cell = Some(offset + if word >> 20 == 0xfff { 8 } else { 4 });
        }
        let payload = offset + if word >> 20 == 0xfff { 8 } else { 4 };
        if tag == 0x47 && body.get(payload..payload + 4) == Some(b" lbt") && first_table.is_none() {
            first_table = Some(payload);
        }
        let size = (word >> 20) as usize;
        if size == 0xfff {
            let n = u32::from_le_bytes(body[offset + 4..offset + 8].try_into().unwrap()) as usize;
            offset += 8 + n;
        } else {
            offset += 4 + size;
        }
    }
    let flag_offset = first_cell.expect("fixture contains table cell") + 6;
    let original = u16::from_le_bytes(body[flag_offset..flag_offset + 2].try_into().unwrap());
    body[flag_offset..flag_offset + 2].copy_from_slice(&(original | cell_flags).to_le_bytes());
    if let Some(margins) = margins {
        let start = first_table.expect("fixture contains a table control") + 28;
        for (i, value) in margins.iter().enumerate() {
            body[start + 2 * i..start + 2 * i + 2].copy_from_slice(&value.to_le_bytes());
        }
    }
    if let Some((flags, x, y, z)) = position {
        let start = first_table.expect("fixture contains a table control");
        body[start + 4..start + 8].copy_from_slice(&flags.to_le_bytes());
        body[start + 8..start + 12].copy_from_slice(&y.to_le_bytes());
        body[start + 12..start + 16].copy_from_slice(&x.to_le_bytes());
        body[start + 24..start + 28].copy_from_slice(&z.to_le_bytes());
    }
    if let Some((width, height)) = size {
        let start = first_table.expect("fixture contains a table control");
        body[start + 16..start + 20].copy_from_slice(&width.to_le_bytes());
        body[start + 20..start + 24].copy_from_slice(&height.to_le_bytes());
    }
    assert!(roots.len() >= 6);
    body.drain(roots[4]..roots[5]);
    let mut output = cfb::CompoundFile::create(Cursor::new(Vec::new())).unwrap();
    output
        .create_stream("/FileHeader")
        .unwrap()
        .write_all(&header)
        .unwrap();
    output
        .create_stream("/DocInfo")
        .unwrap()
        .write_all(&docinfo)
        .unwrap();
    output.create_storage("/BodyText").unwrap();
    output
        .create_stream("/BodyText/Section0")
        .unwrap()
        .write_all(&body)
        .unwrap();
    output.into_inner().into_inner()
}

#[test]
fn native_worker_preserves_table_outer_margins() {
    let workspace = Workspace::new();
    let input = clean_fixture_with_margins(0, Some([120, 130, 140, 150]));
    let before = Sha256::digest(&input);
    let (result, report) = run_worker(&workspace, &input);
    assert!(result.status.success());
    assert_eq!(report["status"], "PASS");
    let output = fs::read(workspace.path("결과.hwpx")).unwrap();
    let mut zip = zip::ZipArchive::new(Cursor::new(&output)).unwrap();
    let mut section = String::new();
    zip.by_name("Contents/section0.xml")
        .unwrap()
        .read_to_string(&mut section)
        .unwrap();
    assert!(section.contains(r#"<hp:outMargin left="120" right="130" top="140" bottom="150""#));
    assert_eq!(
        Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
        before
    );
}

#[test]
fn native_worker_preserves_table_position_and_refuses_unverified_flags() {
    for (flags, ok) in [
        (0x082A2210, true),
        (0x082A2211, true),
        (0x082A2214, true),
        (0x082A2215, true),
        (0x082A2310, true),
        (0x082A2311, true),
        (0x082A2314, true),
        (0x082A2315, true),
        (0x182A2315, true),
        (0x183A2215, true),
        (0x482A2315, false),
        (0x082A2212, false),
    ] {
        let workspace = Workspace::new();
        let inline = flags & 1 != 0;
        let (x, y) = if inline { (0, 0) } else { (50, 1451) };
        let input = clean_fixture_with_options(0, None, Some((flags, x, y, 2)), None);
        let before = Sha256::digest(&input);
        let (result, report) = run_worker(&workspace, &input);
        assert_eq!(result.status.success(), ok);
        if ok {
            assert_eq!(report["status"], "PASS");
            let output = fs::read(workspace.path("결과.hwpx")).unwrap();
            let mut zip = zip::ZipArchive::new(Cursor::new(&output)).unwrap();
            let mut section = String::new();
            zip.by_name("Contents/section0.xml")
                .unwrap()
                .read_to_string(&mut section)
                .unwrap();
            assert!(section.contains("zOrder=\"2\""));
            assert!(section.contains(&format!("horzOffset=\"{x}\"")));
            assert!(section.contains(&format!("vertOffset=\"{y}\"")));
            assert!(section.contains(&format!("treatAsChar=\"{}\"", u8::from(inline))));
            assert!(section.contains(&format!(
                "heightRelTo=\"ABSOLUTE\" protect=\"{}\"",
                u8::from(flags & 0x10_0000 != 0)
            )));
            assert!(section.contains(&format!("affectLSpacing=\"{}\"", u8::from(flags & 4 != 0))));
            assert!(section.contains(if flags & 0x100 != 0 {
                "horzRelTo=\"PARA\""
            } else {
                "horzRelTo=\"COLUMN\""
            }));
        } else {
            assert_eq!(report["status"], "BLOCKED");
            assert!(!workspace.path("결과.hwpx").exists());
        }
        assert_eq!(
            Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
            before
        );
    }
}

#[test]
fn native_worker_preserves_stored_table_extent() {
    let workspace = Workspace::new();
    let input = clean_fixture_with_options(0, None, None, Some((21415, 3066)));
    let before = Sha256::digest(&input);
    let (result, report) = run_worker(&workspace, &input);
    assert!(result.status.success(), "{report:?}");
    let output = fs::read(workspace.path("결과.hwpx")).unwrap();
    let mut zip = zip::ZipArchive::new(Cursor::new(output)).unwrap();
    let mut section = String::new();
    zip.by_name("Contents/section0.xml")
        .unwrap()
        .read_to_string(&mut section)
        .unwrap();
    assert!(section.contains("width=\"21415\""));
    assert!(section.contains("height=\"3066\""));
    assert_eq!(
        Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
        before
    );
}

fn run_worker(workspace: &Workspace, input: &[u8]) -> (std::process::Output, Value) {
    run_worker_mode(workspace, input, false)
}

fn run_worker_mode(
    workspace: &Workspace,
    input: &[u8],
    candidate: bool,
) -> (std::process::Output, Value) {
    fs::write(workspace.path("입력.hwp"), input).unwrap();
    let mut command = Command::new(env!("CARGO_BIN_EXE_contentrium-hwp-convert"));
    command
        .current_dir(&workspace.0)
        .arg("--input")
        .arg(workspace.path("입력.hwp"))
        .arg("--output")
        .arg(workspace.path("결과.hwpx"))
        .arg("--report")
        .arg(workspace.path("report.json"));
    if candidate {
        command.arg("--candidate-mode").arg("image-audit");
    }
    let result = command.output().unwrap();
    let report = serde_json::from_slice(&fs::read(workspace.path("report.json")).unwrap()).unwrap();
    (result, report)
}

#[test]
fn native_worker_rejects_all_protection_flags_without_writing_output() {
    let clean = clean_fixture(0);
    let mut original = cfb::CompoundFile::open(Cursor::new(clean.as_slice())).unwrap();
    let header = read_stream(&mut original, "/FileHeader");
    let doc = read_stream(&mut original, "/DocInfo");
    let body = read_stream(&mut original, "/BodyText/Section0");
    for bit in [1, 2, 4, 7, 8, 9, 10, 13] {
        let mut protected = header.clone();
        let flags = u32::from_le_bytes(protected[36..40].try_into().unwrap()) | (1 << bit);
        protected[36..40].copy_from_slice(&flags.to_le_bytes());
        let mut compound = cfb::CompoundFile::create(Cursor::new(Vec::new())).unwrap();
        compound
            .create_stream("/FileHeader")
            .unwrap()
            .write_all(&protected)
            .unwrap();
        compound
            .create_stream("/DocInfo")
            .unwrap()
            .write_all(&doc)
            .unwrap();
        compound.create_storage("/BodyText").unwrap();
        compound
            .create_stream("/BodyText/Section0")
            .unwrap()
            .write_all(&body)
            .unwrap();
        let input = compound.into_inner().into_inner();
        let before = Sha256::digest(&input);
        let workspace = Workspace::new();
        let (result, report) = run_worker(&workspace, &input);
        assert!(!result.status.success(), "flag {bit}");
        assert_eq!(report["status"], "BLOCKED");
        assert_eq!(report["error"], "Protected HWP is not supported");
        assert!(!workspace.path("결과.hwpx").exists());
        assert_eq!(
            Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
            before
        );
    }
}

#[test]
fn native_worker_preserves_special_spaces_and_hyphen() {
    let clean = clean_fixture(0);
    let mut original = cfb::CompoundFile::open(Cursor::new(clean.as_slice())).unwrap();
    let header = read_stream(&mut original, "/FileHeader");
    let doc = read_stream(&mut original, "/DocInfo");
    let body = read_stream(&mut original, "/BodyText/Section0");
    for (code, expected) in [
        (0x1eu16, "<hp:nbSpace/>"),
        (0x1f, "<hp:fwSpace/>"),
        (0x18, "<hp:hypen/>"),
    ] {
        let mut modified = body.clone();
        let mut at = 0;
        let mut changed = false;
        while at < modified.len() {
            let word = u32::from_le_bytes(modified[at..at + 4].try_into().unwrap());
            let size = (word >> 20) as usize;
            assert_ne!(size, 0xfff);
            let end = at + 4 + size;
            if word & 0x3ff == 0x43 {
                let mut i = at + 4;
                while i + 1 < end {
                    let v = u16::from_le_bytes([modified[i], modified[i + 1]]);
                    if v == 32 {
                        modified[i..i + 2].copy_from_slice(&code.to_le_bytes());
                        changed = true;
                        break;
                    }
                    i += if matches!(v,1..=9|11|12|14..=23) {
                        16
                    } else {
                        2
                    };
                }
                if changed {
                    break;
                }
            }
            at = end;
        }
        assert!(changed, "fixture needs a literal space");
        let mut compound = cfb::CompoundFile::create(Cursor::new(Vec::new())).unwrap();
        compound
            .create_stream("/FileHeader")
            .unwrap()
            .write_all(&header)
            .unwrap();
        compound
            .create_stream("/DocInfo")
            .unwrap()
            .write_all(&doc)
            .unwrap();
        compound.create_storage("/BodyText").unwrap();
        compound
            .create_stream("/BodyText/Section0")
            .unwrap()
            .write_all(&modified)
            .unwrap();
        let input = compound.into_inner().into_inner();
        let before = Sha256::digest(&input);
        let workspace = Workspace::new();
        let (result, report) = run_worker(&workspace, &input);
        assert!(result.status.success(), "{report:?}");
        let output = fs::read(workspace.path("결과.hwpx")).unwrap();
        let mut zip = zip::ZipArchive::new(Cursor::new(output)).unwrap();
        let mut section = String::new();
        zip.by_name("Contents/section0.xml")
            .unwrap()
            .read_to_string(&mut section)
            .unwrap();
        assert!(section.contains(expected));
        assert_eq!(report["nativeHyphenMappingUnverified"], code == 0x18);
        if code == 0x18 {
            let decoded = HwpxDecoder::decode_file(workspace.path("결과.hwpx")).unwrap();
            assert!(decoded
                .document
                .sections()
                .iter()
                .flat_map(|s| &s.paragraphs)
                .flat_map(|p| &p.runs)
                .any(|r| r.content.as_text().is_some_and(|s| s.contains('\u{0018}'))));
        }
        assert_eq!(
            Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
            before
        );
    }
}

#[test]
fn native_worker_preserves_initial_unequal_column_settings() {
    let clean = clean_fixture(0);
    let mut original = cfb::CompoundFile::open(Cursor::new(clean.as_slice())).unwrap();
    let header = read_stream(&mut original, "/FileHeader");
    let doc = read_stream(&mut original, "/DocInfo");
    let mut body = read_stream(&mut original, "/BodyText/Section0");
    let mut at = 0;
    let mut found = false;
    while at < body.len() {
        let word = u32::from_le_bytes(body[at..at + 4].try_into().unwrap());
        let size = (word >> 20) as usize;
        assert_ne!(size, 0xfff);
        let end = at + 4 + size;
        if word & 0x3ff == 0x47 && body.get(at + 4..at + 8) == Some(b"dloc") {
            let mut payload = Vec::from(&b"dloc\x08\0\0\0"[..]);
            for n in [10339u16, 1747, 20682, 0, 0, 0, 0] {
                payload.extend(n.to_le_bytes());
            }
            let replacement_word = (word & 0xfffff) | ((payload.len() as u32) << 20);
            let mut replacement = replacement_word.to_le_bytes().to_vec();
            replacement.extend(payload);
            body.splice(at..end, replacement);
            found = true;
            break;
        }
        at = end;
    }
    assert!(found);
    let mut compound = cfb::CompoundFile::create(Cursor::new(Vec::new())).unwrap();
    compound
        .create_stream("/FileHeader")
        .unwrap()
        .write_all(&header)
        .unwrap();
    compound
        .create_stream("/DocInfo")
        .unwrap()
        .write_all(&doc)
        .unwrap();
    compound.create_storage("/BodyText").unwrap();
    compound
        .create_stream("/BodyText/Section0")
        .unwrap()
        .write_all(&body)
        .unwrap();
    let input = compound.into_inner().into_inner();
    let before = Sha256::digest(&input);
    let workspace = Workspace::new();
    let (result, report) = run_worker(&workspace, &input);
    assert!(result.status.success(), "{report:?}");
    assert_eq!(report["status"], "PASS");
    let output = fs::read(workspace.path("결과.hwpx")).unwrap();
    let mut zip = zip::ZipArchive::new(Cursor::new(output)).unwrap();
    let mut section = String::new();
    zip.by_name("Contents/section0.xml")
        .unwrap()
        .read_to_string(&mut section)
        .unwrap();
    assert!(section.contains("sameSz=\"0\""));
    assert!(section.contains("<hp:colSz width=\"10339\" gap=\"1747\"/>"));
    assert!(section.contains("<hp:colSz width=\"20682\" gap=\"0\"/>"));
    assert_eq!(
        Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
        before
    );
}

#[test]
fn native_worker_converts_synthetic_table_without_changing_source() {
    let workspace = Workspace::new();
    let input = clean_fixture(0);
    let before = Sha256::digest(&input);
    let (result, report) = run_worker(&workspace, &input);
    assert!(result.status.success(), "{:?}", report);
    assert_eq!(report["status"], "PASS");
    assert_eq!(
        Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
        before
    );
    let output = fs::read(workspace.path("결과.hwpx")).unwrap();
    assert_eq!(
        report["outputSha256"],
        format!("{:x}", Sha256::digest(&output))
    );
    let decoded = HwpxDecoder::decode_file(workspace.path("결과.hwpx")).unwrap();
    assert!(!decoded.document.sections().is_empty());
    let tables: Vec<_> = decoded
        .document
        .sections()
        .iter()
        .flat_map(|s| &s.paragraphs)
        .flat_map(|p| &p.runs)
        .filter_map(|r| r.content.as_table())
        .collect();
    assert_eq!(tables.len(), 1);
    assert_eq!(tables[0].rows.len(), 2);
    assert!(tables[0].rows.iter().all(|row| row.cells.len() == 2));
    let mut zip = zip::ZipArchive::new(Cursor::new(&output)).unwrap();
    let mut section = String::new();
    zip.by_name("Contents/section0.xml")
        .unwrap()
        .read_to_string(&mut section)
        .unwrap();
    let table = &section[section.find("<hp:tbl ").unwrap()..];
    let pos = &table[table.find("<hp:pos ").unwrap()..];
    assert!(pos[..pos.find('>').unwrap()].contains("treatAsChar=\"1\""));
}

#[test]
fn native_worker_preserves_the_paragraph_mark_font_after_a_table() {
    let original = clean_fixture(0);
    let mut source = cfb::CompoundFile::open(Cursor::new(original.as_slice())).unwrap();
    let header = read_stream(&mut source, "/FileHeader");
    let docinfo = read_stream(&mut source, "/DocInfo");
    let mut body = read_stream(&mut source, "/BodyText/Section0");
    let (mut root_header, mut root_runs, mut at) = (None, None, 0usize);
    while at < body.len() {
        let word = u32::from_le_bytes(body[at..at + 4].try_into().unwrap());
        let tag = word & 0x3ff;
        let level = (word >> 10) & 0x3ff;
        let mut size = (word >> 20) as usize;
        let extra = if size == 0xfff {
            size = u32::from_le_bytes(body[at + 4..at + 8].try_into().unwrap()) as usize;
            4
        } else {
            0
        };
        let start = at + 4 + extra;
        let end = start + size;
        if tag == 0x42 && level == 0 {
            root_header = Some(start);
            root_runs = None;
        }
        if tag == 0x44 && level == 1 {
            root_runs = Some((at, start, end));
        }
        if tag == 0x47 && level == 1 && body.get(start..start + 4) == Some(b" lbt") {
            break;
        }
        at = end;
    }
    let header_offset = root_header.expect("table anchor paragraph");
    let (record_offset, payload, end) = root_runs.expect("table anchor font runs");
    assert_eq!(end - payload, 8);
    assert_eq!(
        u32::from_le_bytes(body[payload + 4..payload + 8].try_into().unwrap()),
        0
    );
    body[header_offset + 12..header_offset + 14].copy_from_slice(&2u16.to_le_bytes());
    let word = u32::from_le_bytes(body[record_offset..record_offset + 4].try_into().unwrap());
    body[record_offset..record_offset + 4]
        .copy_from_slice(&((word & 0xfffff) | (16u32 << 20)).to_le_bytes());
    let mut extra = Vec::new();
    extra.extend_from_slice(&8u32.to_le_bytes()); // after the eight-unit table marker
    extra.extend_from_slice(&2u32.to_le_bytes()); // fixture's 9-point character shape
    body.splice(end..end, extra);
    let mut compound = cfb::CompoundFile::create(Cursor::new(Vec::new())).unwrap();
    compound
        .create_stream("/FileHeader")
        .unwrap()
        .write_all(&header)
        .unwrap();
    compound
        .create_stream("/DocInfo")
        .unwrap()
        .write_all(&docinfo)
        .unwrap();
    compound.create_storage("/BodyText").unwrap();
    compound
        .create_stream("/BodyText/Section0")
        .unwrap()
        .write_all(&body)
        .unwrap();
    let input = compound.into_inner().into_inner();
    let workspace = Workspace::new();
    let before = Sha256::digest(&input);
    let (result, report) = run_worker(&workspace, &input);
    assert!(result.status.success(), "{report:?}");
    assert_eq!(report["status"], "PASS");
    let output = fs::read(workspace.path("결과.hwpx")).unwrap();
    let mut zip = zip::ZipArchive::new(Cursor::new(output)).unwrap();
    let mut section = String::new();
    zip.by_name("Contents/section0.xml")
        .unwrap()
        .read_to_string(&mut section)
        .unwrap();
    assert!(section.contains(r#"</hp:tbl></hp:run><hp:run charPrIDRef="2"><hp:t/></hp:run>"#));
    assert_eq!(
        Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
        before
    );
}

#[test]
fn native_worker_blocks_unsupported_cell_without_output() {
    for flags in [2, 8, 0x200, 0x600, 0x8000] {
        let workspace = Workspace::new();
        let input = clean_fixture(flags);
        let before = Sha256::digest(&input);
        let (result, report) = run_worker(&workspace, &input);
        assert!(!result.status.success(), "flags={flags:#x}");
        assert_eq!(report["status"], "BLOCKED", "flags={flags:#x}");
        assert_eq!(
            report["reasonCodes"],
            serde_json::json!(["UNVERIFIED_CELL_FLAGS"]),
            "flags={flags:#x}"
        );
        assert!(!workspace.path("결과.hwpx").exists());
        assert_eq!(
            Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
            before
        );
    }
}

#[test]
fn native_worker_requires_explicit_audit_for_hwp_only_cell_state() {
    for flags in [0x100, 0x400, 0x500] {
        let workspace = Workspace::new();
        let input = clean_fixture(flags);
        let before = Sha256::digest(&input);
        let (result, report) = run_worker(&workspace, &input);
        assert!(!result.status.success());
        assert_eq!(report["warnings"][0]["code"], "CELL_STATE_AUDIT_REQUIRED");
        assert!(!workspace.path("결과.hwpx").exists());
        assert_eq!(
            Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
            before
        );

        let candidate = Workspace::new();
        let (result, report) = run_worker_mode(&candidate, &input, true);
        assert!(result.status.success(), "flags={flags:#x}: {report}");
        assert_eq!(report["status"], "PENDING_AUDIT");
        assert_eq!(report["audits"], serde_json::json!(["cell_state"]));
        assert_eq!(report["transientCellCount"], 1);
        assert_eq!(report["warningCount"], 1);
        assert!(candidate.path("결과.hwpx").exists());
        assert_eq!(
            Sha256::digest(fs::read(candidate.path("입력.hwp")).unwrap()),
            before
        );
    }
}

fn fixture_with_section_control_data(payload: &[u8]) -> Vec<u8> {
    let original = clean_fixture(0);
    let mut source = cfb::CompoundFile::open(Cursor::new(original.as_slice())).unwrap();
    let header = read_stream(&mut source, "/FileHeader");
    let docinfo = read_stream(&mut source, "/DocInfo");
    let mut body = read_stream(&mut source, "/BodyText/Section0");
    let mut at = 0usize;
    let insertion = loop {
        let word = u32::from_le_bytes(body[at..at + 4].try_into().unwrap());
        let length = (word >> 20) as usize;
        let extra = if length == 0xfff { 4 } else { 0 };
        let size = if extra == 0 {
            length
        } else {
            u32::from_le_bytes(body[at + 4..at + 8].try_into().unwrap()) as usize
        };
        let start = at + 4 + extra;
        let end = start + size;
        if word & 0x3ff == 0x47 && body[start..end].starts_with(b"dces") {
            let child_level = ((word >> 10) & 0x3ff) + 1;
            break (end, child_level);
        }
        at = end;
        assert!(at < body.len(), "section definition is required");
    };
    assert!(payload.len() < 0xfff);
    let word = 0x57u32 | (insertion.1 << 10) | ((payload.len() as u32) << 20);
    let mut data = word.to_le_bytes().to_vec();
    data.extend_from_slice(payload);
    body.splice(insertion.0..insertion.0, data);
    let mut target = cfb::CompoundFile::create(Cursor::new(Vec::new())).unwrap();
    target
        .create_stream("/FileHeader")
        .unwrap()
        .write_all(&header)
        .unwrap();
    target
        .create_stream("/DocInfo")
        .unwrap()
        .write_all(&docinfo)
        .unwrap();
    target.create_storage("/BodyText").unwrap();
    target
        .create_stream("/BodyText/Section0")
        .unwrap()
        .write_all(&body)
        .unwrap();
    target.into_inner().into_inner()
}

#[test]
fn native_worker_blocks_unmapped_section_control_data_without_output() {
    let input = fixture_with_section_control_data(&[1, 2, 3, 4]);
    let before = Sha256::digest(&input);
    let workspace = Workspace::new();
    let (result, report) = run_worker(&workspace, &input);
    assert!(!result.status.success(), "{report:?}");
    assert_eq!(report["status"], "BLOCKED");
    assert_eq!(
        report["error"],
        "HWP section control data has no verified HWPX mapping"
    );
    assert!(!workspace.path("결과.hwpx").exists());
    assert_eq!(
        Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
        before
    );
}

#[test]
fn native_worker_preserves_verified_section_presentation() {
    let cases: [&[u8]; 2] = [
        include_bytes!("../../../tests/fixtures/source/section-presentation-a.bin"),
        include_bytes!("../../../tests/fixtures/source/section-presentation-b.bin"),
    ];
    for payload in cases {
        let input = fixture_with_section_control_data(payload);
        let before = Sha256::digest(&input);
        let workspace = Workspace::new();
        let (result, report) = run_worker(&workspace, &input);
        assert!(result.status.success(), "{report:?}");
        assert_eq!(report["status"], "PASS");
        let output = fs::read(workspace.path("결과.hwpx")).unwrap();
        let mut zip = zip::ZipArchive::new(Cursor::new(output)).unwrap();
        let mut xml = String::new();
        zip.by_name("Contents/section0.xml")
            .unwrap()
            .read_to_string(&mut xml)
            .unwrap();
        assert!(xml.contains("<hp:presentation "));
        assert!(xml.contains("<hc:color value=\"#0000FF\"/>"));
        assert_eq!(
            Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
            before
        );
    }
    let mut changed = cases[0].to_vec();
    changed[100] ^= 1;
    let input = fixture_with_section_control_data(&changed);
    let workspace = Workspace::new();
    let (result, report) = run_worker(&workspace, &input);
    assert!(!result.status.success());
    assert_eq!(report["status"], "BLOCKED");
    assert!(!workspace.path("결과.hwpx").exists());
}

#[test]
fn native_worker_blocks_unverified_field_even_without_a_projection_warning() {
    let workspace = Workspace::new();
    let before = Sha256::digest(FIXTURE);
    let (result, report) = run_worker(&workspace, FIXTURE);
    assert!(!result.status.success());
    assert_eq!(report["status"], "BLOCKED");
    assert_eq!(report["warnings"][0]["code"], "UNVERIFIED_SOURCE_CONTROL");
    assert!(!workspace.path("결과.hwpx").exists());
    assert_eq!(
        Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
        before
    );
}

#[test]
fn native_hyperlink_fixture_requires_independent_candidate_audit() {
    let input = include_bytes!("../../../tests/fixtures/source/native-hyperlink-fixture.hwp");
    let before = Sha256::digest(input);
    for candidate in [false, true] {
        let workspace = Workspace::new();
        fs::write(workspace.path("입력.hwp"), input).unwrap();
        let mut command = Command::new(env!("CARGO_BIN_EXE_contentrium-hwp-convert"));
        command
            .current_dir(&workspace.0)
            .arg("--input")
            .arg(workspace.path("입력.hwp"))
            .arg("--output")
            .arg(workspace.path("결과.hwpx"))
            .arg("--report")
            .arg(workspace.path("report.json"));
        if candidate {
            command.arg("--candidate-mode").arg("image-audit");
        }
        let result = command.output().unwrap();
        let report_text = fs::read_to_string(workspace.path("report.json")).unwrap();
        let report: Value = serde_json::from_str(&report_text).unwrap();
        if candidate {
            assert!(result.status.success());
            assert_eq!(report["status"], "PENDING_AUDIT");
            assert_eq!(report["audits"][0], "hyperlink");
            assert!(workspace.path("결과.hwpx").exists());
        } else {
            assert!(!result.status.success());
            assert_eq!(report["status"], "BLOCKED");
            assert_eq!(report["warnings"][0]["code"], "HYPERLINK_AUDIT_REQUIRED");
            assert!(!workspace.path("결과.hwpx").exists());
        }
        assert!(!report_text.contains("openai.com"));
        assert_eq!(
            Sha256::digest(fs::read(workspace.path("입력.hwp")).unwrap()),
            before
        );
    }
}

#[test]
fn filled_clickhere_research_conversion_keeps_the_user_value() {
    use hwpforge_convert::ops::{convert_hwp5, ConvertHwp5Options};
    use hwpforge_core::control::Control;
    // The worker still blocks this field until independent metadata auditing
    // and native field behavior are verified; this exercises the core only.
    let result = convert_hwp5(FIXTURE, &ConvertHwp5Options::default()).unwrap();
    let decoded = HwpxDecoder::decode(&result.bytes).unwrap();
    let values: Vec<_> = decoded
        .document
        .sections()
        .iter()
        .flat_map(|s| &s.paragraphs)
        .flat_map(|p| &p.runs)
        .filter_map(|run| match run.content.as_control() {
            Some(Control::Field {
                hint_text,
                name,
                display_text,
                help_text,
                ..
            }) => Some((hint_text, name, display_text, help_text)),
            _ => None,
        })
        .collect();
    assert_eq!(values.len(), 1);
    assert_eq!(values[0].0.as_deref(), Some("{{담당자}}"));
    assert_eq!(values[0].1.as_deref(), Some("담당자"));
    assert_eq!(values[0].2, "시험 담당자");
    assert_eq!(values[0].3.as_deref(), Some("시험용 담당자 필드"));
}
