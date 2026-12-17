//! Narrow, lossless inspection of picture records seen in native HWP5 files.
//!
//! This module alone does not establish that every picture effect can be
//! written to HWPX. The caller must audit all remaining bytes and placement.

/// Reason a picture record cannot be safely decoded by this narrow parser.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PictureWireError {
    /// The record is shorter than its fixed fields.
    Truncated,
    /// A size, prefix, or matrix count is not the observed supported shape.
    Unsupported,
    /// A transformation matrix includes NaN or infinity.
    NonFiniteMatrix,
}

/// Picture-specific data; the uninterpreted trailer is retained verbatim.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PictureRecord {
    /// Original border bytes, not yet interpreted.
    pub border: [u8; 12],
    /// Four original image rectangle points in x/y order.
    pub rectangle: [[i32; 2]; 4],
    /// Clip bounds in left, top, right, bottom order.
    pub clip: [i32; 4],
    /// Inner margins in left, right, top, bottom order.
    pub inner_margin: [u16; 4],
    /// Original brightness byte.
    pub brightness: i8,
    /// Original contrast byte.
    pub contrast: i8,
    /// Original effect discriminator, not yet interpreted.
    pub effect: u8,
    /// One-based HWP binary asset ID.
    pub binary_data_id: u16,
    /// Bytes after the binary ID; kept until all variants are understood.
    pub trailer: Vec<u8>,
}

/// Top-level picture geometry and a single set of transform matrices.
#[derive(Debug, Clone, PartialEq)]
pub struct PictureComponent {
    /// Shape-local x and y offsets.
    pub offset: [i32; 2],
    /// Raw group and component-version bytes.
    pub group_and_version: [u8; 4],
    /// Original width and height.
    pub original_size: [i32; 2],
    /// Current width and height.
    pub current_size: [i32; 2],
    /// Raw transform flags; no unverified bit interpretation is applied.
    pub flags: u32,
    /// Raw signed rotation angle.
    pub angle: i16,
    /// Rotation center x and y.
    pub rotation_center: [i32; 2],
    /// Translation, scale, and rotation matrices, each in e1..e6 order.
    pub matrices: [[f64; 6]; 3],
}

/// Common object data from a top-level picture's control header.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PictureCommon {
    /// Drawing order, as signed in the original format.
    pub z_order: i32,
    /// Outer margins in left, right, top, bottom order.
    pub outer_margin: [u16; 4],
    /// Source object identifier.
    pub object_id: u32,
    /// Raw page-break protection value.
    pub page_break_protection: i32,
    /// Object description, decoded as strict UTF-16.
    pub description: String,
}

fn i32_at(bytes: &[u8], p: usize) -> i32 {
    i32::from_le_bytes(bytes[p..p + 4].try_into().expect("bounded by parser"))
}
fn u16_at(bytes: &[u8], p: usize) -> u16 {
    u16::from_le_bytes(bytes[p..p + 2].try_into().expect("bounded by parser"))
}

/// Parses picture rectangle, clipping and asset reference without discarding
/// the unrecognized trailer.
///
/// # Errors
/// Returns an error on truncation or an excessively large unknown trailer.
pub fn parse_picture_record(data: &[u8]) -> Result<PictureRecord, PictureWireError> {
    if data.len() < 73 { return Err(PictureWireError::Truncated); }
    if data.len() > 4096 { return Err(PictureWireError::Unsupported); }
    let mut border = [0u8; 12];
    border.copy_from_slice(&data[..12]);
    let mut rectangle = [[0; 2]; 4];
    for (i, point) in rectangle.iter_mut().enumerate() {
        *point = [i32_at(data, 12 + 8 * i), i32_at(data, 16 + 8 * i)];
    }
    let clip = [i32_at(data, 44), i32_at(data, 48), i32_at(data, 52), i32_at(data, 56)];
    let inner_margin = [u16_at(data, 60), u16_at(data, 62), u16_at(data, 64), u16_at(data, 66)];
    Ok(PictureRecord {
        border, rectangle, clip, inner_margin, brightness: data[68] as i8,
        contrast: data[69] as i8, effect: data[70], binary_data_id: u16_at(data, 71),
        trailer: data[73..].to_vec(),
    })
}

/// Parses the observed 196-byte top-level picture component containing one
/// complete translation, scale and rotation matrix set.
///
/// # Errors
/// Rejects unrecognized layouts, truncated records and nonfinite matrices.
pub fn parse_picture_component(data: &[u8]) -> Result<PictureComponent, PictureWireError> {
    if data.len() < 196 { return Err(PictureWireError::Truncated); }
    if data.len() != 196 || &data[..8] != b"cip$cip$" || u16_at(data, 50) != 1 {
        return Err(PictureWireError::Unsupported);
    }
    let mut matrices = [[0.0; 6]; 3];
    for (row, matrix) in matrices.iter_mut().enumerate() {
        for (col, value) in matrix.iter_mut().enumerate() {
            let offset = 52 + 48 * row + 8 * col;
            *value = f64::from_le_bytes(data[offset..offset + 8].try_into().expect("fixed size"));
            if !value.is_finite() { return Err(PictureWireError::NonFiniteMatrix); }
        }
    }
    Ok(PictureComponent {
        offset: [i32_at(data, 8), i32_at(data, 12)],
        group_and_version: data[16..20].try_into().expect("fixed size"),
        original_size: [i32_at(data, 20), i32_at(data, 24)],
        current_size: [i32_at(data, 28), i32_at(data, 32)],
        flags: u32::from_le_bytes(data[36..40].try_into().expect("fixed size")),
        angle: i16::from_le_bytes(data[40..42].try_into().expect("fixed size")),
        rotation_center: [i32_at(data, 42), i32_at(data, 46)],
        matrices,
    })
}

/// Parses the complete observed common object header, including description.
///
/// # Errors
/// Rejects truncation, unsupported headers and invalid UTF-16 descriptions.
pub fn parse_picture_common(data: &[u8]) -> Result<PictureCommon, PictureWireError> {
    // HWP 5.0.5.0 permits the legacy common header without a description.
    // It is accepted only with the matching legacy component and picture tail.
    if data.len() == 44 && data.starts_with(b" osg") && data[40..44] == [0; 4] {
        return Ok(PictureCommon {
            z_order: i32_at(data, 24),
            outer_margin: [u16_at(data, 28), u16_at(data, 30), u16_at(data, 32), u16_at(data, 34)],
            object_id: u32::from_le_bytes(data[36..40].try_into().unwrap()),
            page_break_protection: 0,
            description: String::new(),
        });
    }
    if data.len() < 46 { return Err(PictureWireError::Truncated); }
    if &data[..4] != b" osg" { return Err(PictureWireError::Unsupported); }
    let units = u16_at(data, 44) as usize;
    let end = 46 + 2 * units;
    if data.len() < end { return Err(PictureWireError::Truncated); }
    // Some native HWP writers append a UTF-16 NUL after the counted string;
    // accept only that exact trailer rather than ignoring arbitrary bytes.
    if data.len() != end && (data.len() != end + 2 || data[end..] != [0, 0]) {
        return Err(PictureWireError::Unsupported);
    }
    let text: Vec<u16> = data[46..end].chunks_exact(2).map(|b| u16::from_le_bytes([b[0], b[1]])).collect();
    let description = String::from_utf16(&text).map_err(|_| PictureWireError::Unsupported)?;
    Ok(PictureCommon {
        z_order: i32_at(data, 24),
        outer_margin: [u16_at(data, 28), u16_at(data, 30), u16_at(data, 32), u16_at(data, 34)],
        object_id: u32::from_le_bytes(data[36..40].try_into().expect("fixed size")),
        page_break_protection: i32_at(data, 40),
        description,
    })
}
