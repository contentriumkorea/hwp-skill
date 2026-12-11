use hwpforge_smithy_hwp5::picture_wire::{parse_picture_common, parse_picture_component, parse_picture_record, PictureWireError};

fn put_i32(buf: &mut [u8], offset: usize, value: i32) {
    buf[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
}

#[test]
fn picture_crop_preserves_the_reference_and_unknown_trailer() {
    let mut wire = vec![0; 91];
    for (i, value) in [0, 0, 275220, 0, 275220, 153600, 0, 153600].into_iter().enumerate() {
        put_i32(&mut wire, 12 + 4 * i, value);
    }
    for (i, value) in [54464, 21128, 151936, 115200].into_iter().enumerate() {
        put_i32(&mut wire, 44 + 4 * i, value);
    }
    wire[71..73].copy_from_slice(&1u16.to_le_bytes());
    wire[73..].copy_from_slice(&[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17]);
    let picture = parse_picture_record(&wire).unwrap();
    assert_eq!(picture.rectangle, [[0, 0], [275220, 0], [275220, 153600], [0, 153600]]);
    assert_eq!(picture.clip, [54464, 21128, 151936, 115200]);
    assert_eq!(picture.binary_data_id, 1);
    assert_eq!(picture.trailer, wire[73..]);
    assert_eq!(parse_picture_record(&wire[..72]), Err(PictureWireError::Truncated));
    assert_eq!(parse_picture_record(&vec![0; 4097]), Err(PictureWireError::Unsupported));
}

#[test]
fn picture_component_preserves_crop_transform_and_rejects_unknown_layouts() {
    let mut wire = vec![0; 196];
    wire[..8].copy_from_slice(b"cip$cip$");
    put_i32(&mut wire, 8, -11220);
    put_i32(&mut wire, 12, -4352);
    for (i, value) in [275220, 153600, 20080, 19377].into_iter().enumerate() {
        put_i32(&mut wire, 20 + i * 4, value);
    }
    wire[50..52].copy_from_slice(&1u16.to_le_bytes());
    for (i, value) in [1.0f64, 0.0, -11220.0, 0.0, 1.0, -4352.0].into_iter().enumerate() {
        wire[52 + i * 8..60 + i * 8].copy_from_slice(&value.to_le_bytes());
    }
    let component = parse_picture_component(&wire).unwrap();
    assert_eq!(component.offset, [-11220, -4352]);
    assert_eq!(component.original_size, [275220, 153600]);
    assert_eq!(component.current_size, [20080, 19377]);
    assert_eq!(component.matrices[0], [1.0, 0.0, -11220.0, 0.0, 1.0, -4352.0]);
    assert_eq!(parse_picture_component(&wire[..195]), Err(PictureWireError::Truncated));
    let mut bad = wire.clone();bad[50] = 2;
    assert_eq!(parse_picture_component(&bad), Err(PictureWireError::Unsupported));
    let mut bad = wire;bad[52..60].copy_from_slice(&f64::NAN.to_le_bytes());
    assert_eq!(parse_picture_component(&bad), Err(PictureWireError::NonFiniteMatrix));
}

#[test]
fn picture_common_preserves_stacking_margins_and_unicode_description() {
    let text: Vec<u16> = "그림 🚀".encode_utf16().collect();
    let mut wire = vec![0u8; 46 + text.len() * 2];
    wire[..4].copy_from_slice(b" osg");
    put_i32(&mut wire, 24, 3);
    wire[28..30].copy_from_slice(&100u16.to_le_bytes());
    wire[36..40].copy_from_slice(&456u32.to_le_bytes());
    wire[44..46].copy_from_slice(&(text.len() as u16).to_le_bytes());
    for (i, unit) in text.iter().enumerate() { wire[46 + 2*i..48 + 2*i].copy_from_slice(&unit.to_le_bytes()); }
    let common = parse_picture_common(&wire).unwrap();
    assert_eq!((common.z_order, common.object_id), (3, 456));
    assert_eq!(common.outer_margin, [100, 0, 0, 0]);
    assert_eq!(common.description, "그림 🚀");
    let mut nul_terminated = wire.clone();nul_terminated.extend_from_slice(&[0, 0]);
    assert_eq!(parse_picture_common(&nul_terminated).unwrap().description, "그림 🚀");
    let mut unknown_trailer = wire.clone();unknown_trailer.extend_from_slice(&[1, 0]);
    assert_eq!(parse_picture_common(&unknown_trailer), Err(PictureWireError::Unsupported));
    assert_eq!(parse_picture_common(&wire[..wire.len()-1]), Err(PictureWireError::Truncated));
    let mut invalid = wire.clone();invalid[46..48].copy_from_slice(&0xd800u16.to_le_bytes());
    assert_eq!(parse_picture_common(&invalid), Err(PictureWireError::Unsupported));
}
