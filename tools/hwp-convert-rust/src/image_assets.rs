//! Compare the embedded image byte sets. Picture placement and references still need an outer audit.
use crate::paragraph_audit::{attribute, records};
use flate2::read::DeflateDecoder;
use quick_xml::{events::Event, Reader};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    io::{Cursor, Read},
};

const ASSET_LIMIT: u64 = 100 * 1024 * 1024;
const TOTAL_LIMIT: u64 = 128 * 1024 * 1024;
const MANIFEST_LIMIT: u64 = 16 * 1024 * 1024;

fn read_bounded(mut input: impl Read, limit: u64) -> Result<Vec<u8>, String> {
    let mut result = Vec::new();
    input
        .by_ref()
        .take(limit + 1)
        .read_to_end(&mut result)
        .map_err(|_| "Cannot read bounded image data")?;
    if result.len() as u64 > limit {
        return Err("Image data exceeds audit limit".into());
    }
    Ok(result)
}

fn native_digests(
    compound: &mut cfb::CompoundFile<Cursor<&[u8]>>,
    info: &[u8],
    compressed: bool,
) -> Result<HashMap<u16, [u8; 32]>, String> {
    let mut declared: HashMap<String, (u16, bool)> = HashMap::new();
    let mut ids = HashSet::new();
    for (tag, p) in records(info)? {
        if tag != 0x12 {
            continue;
        }
        if p.len() < 6 {
            return Err("Truncated HWP image metadata".into());
        }
        let flags = u16::from_le_bytes([p[0], p[1]]);
        let mode = (flags >> 4) & 3;
        if flags & 15 != 1 || mode == 3 {
            return Err("Unsupported HWP binary asset".into());
        }
        let item = u16::from_le_bytes([p[2], p[3]]);
        if item == 0 || !ids.insert(item) {
            return Err("Ambiguous HWP binary asset ID".into());
        }
        let len = usize::from(u16::from_le_bytes([p[4], p[5]]));
        let end = 6usize
            .checked_add(len * 2)
            .filter(|end| *end <= p.len())
            .ok_or("Truncated HWP image extension")?;
        let units: Vec<u16> = p[6..end]
            .chunks_exact(2)
            .map(|x| u16::from_le_bytes([x[0], x[1]]))
            .collect();
        let ext = String::from_utf16(&units)
            .map_err(|_| "Invalid HWP image extension")?
            .to_ascii_lowercase();
        if ext.is_empty() || ext.len() > 31 || !ext.bytes().all(|b| b.is_ascii_alphanumeric()) {
            return Err("Unsafe HWP image extension".into());
        }
        let name = format!("bin{item:04x}.{ext}");
        if declared
            .insert(name, (item, mode == 1 || (mode == 0 && compressed)))
            .is_some()
        {
            return Err("Duplicate HWP binary asset".into());
        }
    }
    let mut streams = HashMap::new();
    if compound.exists("/BinData") {
        for entry in compound
            .read_storage("/BinData")
            .map_err(|_| "Cannot enumerate HWP binary assets")?
        {
            if !entry.is_stream() {
                return Err("Unsupported nested HWP binary storage".into());
            }
            let name = entry.name().to_owned();
            if streams.insert(name.to_ascii_lowercase(), name).is_some() {
                return Err("Ambiguous HWP binary stream".into());
            }
        }
    }
    if declared.len() != streams.len() || declared.keys().any(|name| !streams.contains_key(name)) {
        return Err("Missing or unverified HWP binary asset".into());
    }
    let mut total = 0u64;
    let mut hashes = HashMap::new();
    for (name, (id, inflate)) in declared {
        let stream = compound
            .open_stream(format!("/BinData/{}", streams[&name]))
            .map_err(|_| "Missing HWP binary stream")?;
        let stored = read_bounded(stream, ASSET_LIMIT)?;
        let limit = ASSET_LIMIT.min(TOTAL_LIMIT - total);
        let data = if inflate {
            read_bounded(DeflateDecoder::new(stored.as_slice()), limit)?
        } else {
            if stored.len() as u64 > limit {
                return Err("HWP image total exceeds audit limit".into());
            }
            stored
        };
        if data.is_empty() {
            return Err("Empty HWP image asset".into());
        }
        total += data.len() as u64;
        hashes.insert(id, Sha256::digest(&data).into());
    }
    Ok(hashes)
}

fn safe_leaf(value: &str) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'-'))
}

fn target_digests(
    zip: &mut zip::ZipArchive<Cursor<&[u8]>>,
) -> Result<HashMap<String, [u8; 32]>, String> {
    let mut names: HashMap<String, usize> = HashMap::new();
    for i in 0..zip.len() {
        let item = zip.by_index_raw(i).map_err(|_| "Invalid HWPX entry")?;
        if item.name() == "Contents/content.hpf" || item.name().starts_with("BinData/") {
            *names.entry(item.name().to_owned()).or_default() += 1;
        }
    }
    if names.get("Contents/content.hpf") != Some(&1) {
        return Err("Missing or duplicate HWPX manifest".into());
    }
    let manifest = read_bounded(
        zip.by_name("Contents/content.hpf")
            .map_err(|_| "Missing HWPX manifest")?,
        MANIFEST_LIMIT,
    )?;
    let mut reader = Reader::from_reader(manifest.as_slice());
    let mut paths = HashSet::new();
    let mut items = HashMap::new();
    loop {
        match reader
            .read_event()
            .map_err(|_| "Invalid HWPX manifest XML")?
        {
            Event::Start(e) | Event::Empty(e) if e.local_name().as_ref() == "item" => {
                let href = attribute(&e, "href")?;
                if let Some(leaf) = href.strip_prefix("BinData/") {
                    let id = attribute(&e, "id")?;
                    if !safe_leaf(leaf)
                        || !safe_leaf(&id)
                        || !paths.insert(href.clone())
                        || items.insert(id, href).is_some()
                    {
                        return Err("Unsafe or duplicate HWPX binary manifest item".into());
                    }
                }
            }
            Event::DocType(_) => return Err("HWPX DTD is not allowed".into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if paths.iter().any(|p| names.get(p) != Some(&1))
        || names
            .keys()
            .any(|p| p.starts_with("BinData/") && !paths.contains(p))
    {
        return Err("Missing or unmanifested HWPX image asset".into());
    }
    let mut total = 0u64;
    let mut hashes = HashMap::new();
    for (id, path) in items {
        let item = zip.by_name(&path).map_err(|_| "Missing HWPX image asset")?;
        let data = read_bounded(item, ASSET_LIMIT.min(TOTAL_LIMIT - total))?;
        if data.is_empty() {
            return Err("Empty HWPX image asset".into());
        }
        total += data.len() as u64;
        hashes.insert(id, Sha256::digest(&data).into());
    }
    Ok(hashes)
}

pub(crate) struct Assets {
    pub(crate) source: HashMap<u16, [u8; 32]>,
    pub(crate) target: HashMap<String, [u8; 32]>,
}

pub(crate) fn compare(
    compound: &mut cfb::CompoundFile<Cursor<&[u8]>>,
    info: &[u8],
    compressed: bool,
    zip: &mut zip::ZipArchive<Cursor<&[u8]>>,
) -> Result<Assets, String> {
    let source = native_digests(compound, info, compressed)?;
    let target = target_digests(zip)?;
    if source.values().collect::<HashSet<_>>() != target.values().collect::<HashSet<_>>() {
        return Err("HWP and HWPX image asset bytes differ".into());
    }
    Ok(Assets { source, target })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn source(asset: &[u8], flags: u16) -> (Vec<u8>, Vec<u8>) {
        let mut payload = Vec::new();
        payload.extend_from_slice(&flags.to_le_bytes());
        payload.extend_from_slice(&1u16.to_le_bytes());
        payload.extend_from_slice(&3u16.to_le_bytes());
        for c in "png".encode_utf16() {
            payload.extend_from_slice(&c.to_le_bytes());
        }
        let mut info = ((payload.len() as u32) << 20 | 0x12).to_le_bytes().to_vec();
        info.extend_from_slice(&payload);
        let mut compound = cfb::CompoundFile::create(Cursor::new(Vec::new())).unwrap();
        compound.create_storage("/BinData").unwrap();
        compound
            .create_stream("/BinData/BIN0001.png")
            .unwrap()
            .write_all(asset)
            .unwrap();
        (compound.into_inner().into_inner(), info)
    }

    fn target(asset: &[u8], extra: bool) -> Vec<u8> {
        let mut zip = zip::ZipWriter::new(Cursor::new(Vec::new()));
        let opts = zip::write::SimpleFileOptions::default();
        zip.start_file("Contents/content.hpf", opts).unwrap();
        zip.write_all(br#"<package><item id="img1" href="BinData/img.png"/></package>"#)
            .unwrap();
        zip.start_file("BinData/img.png", opts).unwrap();
        zip.write_all(asset).unwrap();
        if extra {
            zip.start_file("BinData/extra.png", opts).unwrap();
            zip.write_all(b"other").unwrap();
        }
        zip.finish().unwrap().into_inner()
    }

    fn audit(source: &[u8], info: &[u8], target: &[u8]) -> Result<(), String> {
        let mut compound = cfb::CompoundFile::open(Cursor::new(source)).unwrap();
        let mut zip = zip::ZipArchive::new(Cursor::new(target)).unwrap();
        compare(&mut compound, info, false, &mut zip).map(|_| ())
    }

    #[test]
    fn detects_changed_missing_or_unmanifested_image_bytes() {
        let data = b"image bytes for audit";
        let (compound, info) = source(data, 0x21);
        assert!(audit(&compound, &info, &target(data, false)).is_ok());
        assert_eq!(
            audit(&compound, &info, &target(b"different", false)).unwrap_err(),
            "HWP and HWPX image asset bytes differ"
        );
        assert_eq!(
            audit(&compound, &info, &target(data, true)).unwrap_err(),
            "Missing or unmanifested HWPX image asset"
        );
        let mut bad = info.clone();
        bad[4] = 0x31;
        assert!(audit(&compound, &bad, &target(data, false)).is_err());
        let mut encoder =
            flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
        encoder.write_all(data).unwrap();
        let compressed = encoder.finish().unwrap();
        let (compound, info) = source(&compressed, 0x11);
        assert!(audit(&compound, &info, &target(data, false)).is_ok());
    }
}
