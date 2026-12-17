//! Identify the narrowly verified section-presentation data.
//!
//! Other controls (for example click-here fields) may also own CTRL_DATA;
//! those records have their own independent audits and must not be confused
//! with an immediate child of a section definition.

use sha2::{Digest, Sha256};

const PRESENTATION_HASHES: [[u8; 32]; 2] = [
    [
        0x7b, 0x7d, 0x79, 0x7f, 0x78, 0xe5, 0xa3, 0x07, 0x07, 0xda, 0x88, 0xa1, 0xcf, 0xa3, 0x69,
        0xff, 0xcb, 0xbb, 0xb0, 0xf6, 0x3d, 0xc0, 0x4c, 0x25, 0x24, 0xa8, 0x4e, 0x67, 0x47, 0x32,
        0xf1, 0x2c,
    ],
    [
        0x6e, 0x32, 0x3a, 0x37, 0x20, 0x9c, 0xa7, 0x80, 0xbd, 0xb2, 0x47, 0x8a, 0xb7, 0x09, 0x5b,
        0x71, 0x87, 0xf0, 0xf7, 0x90, 0xb2, 0x44, 0x5e, 0x97, 0xb0, 0x03, 0x73, 0x9f, 0x65, 0xd9,
        0x85, 0x6c,
    ],
];

pub(crate) fn check(source: &[u8]) -> Result<bool, String> {
    let mut offset = 0usize;
    let mut section_level: Option<u32> = None;
    let mut count = 0usize;
    let mut found = false;
    while offset < source.len() {
        let read_word = |at: usize| -> Result<u32, String> {
            let bytes = source
                .get(at..at.checked_add(4).ok_or("Invalid HWP record offset")?)
                .ok_or("Truncated HWP record header")?;
            Ok(u32::from_le_bytes(bytes.try_into().unwrap()))
        };
        let word = read_word(offset)?;
        offset += 4;
        let mut length = (word >> 20) as usize;
        if length == 0xfff {
            length = read_word(offset)? as usize;
            offset += 4;
        }
        let end = offset
            .checked_add(length)
            .filter(|end| *end <= source.len())
            .ok_or("HWP record exceeds section stream")?;
        count += 1;
        if count > 1_000_000 {
            return Err("Too many HWP section records".into());
        }
        let tag = word & 0x3ff;
        if tag == 0x46 {
            return Err("Unverified HWP range annotations".into());
        }
        let level = (word >> 10) & 0x3ff;
        if section_level.is_some_and(|parent| level <= parent) {
            section_level = None;
        }
        if tag == 0x48 && section_level.is_some_and(|parent| level == parent + 1) {
            if length != 34 || level != 2 || crate::master::source(source).is_err() {
                return Err("HWP master page lists need a matching HWPX master page".into());
            }
        }
        if tag == 0x57 && section_level.is_some_and(|parent| level == parent + 1) {
            if found
                || length != 280
                || !PRESENTATION_HASHES
                    .iter()
                    .any(|v| Sha256::digest(&source[offset..end]).as_slice() == v)
            {
                return Err("HWP section control data has no verified HWPX mapping".into());
            }
            found = true;
        }
        if tag == 0x47 && source[offset..end].starts_with(b"dces") {
            section_level = Some(level);
        }
        offset = end;
    }
    Ok(found)
}

#[cfg(test)]
mod tests {
    use super::check;
    fn record(tag: u32, level: u32, payload: &[u8]) -> Vec<u8> {
        let word = tag | (level << 10) | ((payload.len() as u32) << 20);
        let mut bytes = word.to_le_bytes().to_vec();
        bytes.extend_from_slice(payload);
        bytes
    }
    #[test]
    fn blocks_only_section_owned_control_data() {
        let section = record(0x47, 1, b"dces\0\0\0\0");
        let master = record(0x48, 2, &[0; 30]);
        assert!(check(&[section.clone(), master].concat()).is_err());
        let own = record(0x57, 2, b"unverified");
        assert!(check(&[section.clone(), own.clone()].concat()).is_err());
        let sibling = record(0x47, 1, b"klc%\0\0\0\0");
        assert_eq!(
            check(&[section.clone(), sibling, own.clone()].concat()).unwrap(),
            false
        );
        let nested = record(0x47, 2, b"klc%\0\0\0\0");
        assert_eq!(
            check(&[section, nested, record(0x57, 3, b"field")].concat()).unwrap(),
            false
        );
        assert!(check(&own[..own.len() - 1]).is_err());
    }
}
