//! Validate the complete upload before allocating any GPU resources.
#[repr(C)]
pub(crate) struct Mip {
    pub(crate) width: i32,
    pub(crate) height: i32,
    pub(crate) bytes: isize,
    pub(crate) offset: usize,
}

// sr::TextureFormat. Block-compressed rows always contain at least one full block.
pub(crate) fn row_layout(width: u32, format: u32) -> Option<(usize, u32)> {
    let (block, bytes) = match format {
        0 => (4, 8),
        1..=3 => (4, 16),
        4 => (1, 3),
        5 | 9 => (1, 4),
        6 => (1, 2),
        7 => (1, 1),
        8 => (1, 8),
        _ => return None,
    };
    Some(((width.div_ceil(block) as usize).checked_mul(bytes)?, block))
}

pub(crate) fn layout(
    mut width: u32,
    mut height: u32,
    format: u32,
    levels: &mut [Mip],
) -> Option<usize> {
    if width == 0
        || height == 0
        || levels.is_empty()
        || levels.len() > width.max(height).ilog2() as usize + 1
    {
        return None;
    }
    let mut end = 0usize;
    for mip in levels {
        if mip.width <= 0
            || mip.height <= 0
            || mip.width as u32 != width
            || mip.height as u32 != height
        {
            return None;
        }
        let (row, block) = row_layout(width, format)?;
        let min_bytes = row.checked_mul(height.div_ceil(block) as usize)?;
        if usize::try_from(mip.bytes).ok()? < min_bytes {
            return None;
        }
        mip.offset = end.checked_add(15)? & !15;
        end = mip.offset.checked_add(mip.bytes as usize)?;
        width = (width / 2).max(1);
        height = (height / 2).max(1);
    }
    (end <= isize::MAX as usize).then_some(end)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_mip_layout(
    width: u32,
    height: u32,
    format: u32,
    levels: *mut Mip,
    count: usize,
) -> usize {
    if levels.is_null() || !levels.is_aligned() || !(1..=32).contains(&count) {
        return 0;
    }
    layout(width, height, format, unsafe {
        std::slice::from_raw_parts_mut(levels, count)
    })
    .unwrap_or(0)
}

#[test]
fn checked_packed_and_compressed_chains() {
    assert_eq!(row_layout(7, 0), Some((16, 4)));
    assert_eq!(row_layout(3, 5), Some((12, 1)));
    assert_eq!(row_layout(3, 8), Some((24, 1)));
    assert_eq!(row_layout(1, 99), None);
    let level = |width, height, bytes| Mip {
        width,
        height,
        bytes,
        offset: 0,
    };
    let mut chain = [level(7, 3, 21), level(3, 1, 3), level(1, 1, 1)];
    assert_eq!(layout(7, 3, 7, &mut chain), Some(49));
    assert_eq!(chain[1].offset, 32);
    assert!(layout(7, 3, 5, &mut chain).is_none());
    assert_eq!(
        layout(7, 3, 0, &mut [level(7, 3, 16), level(3, 1, 8)]),
        Some(24)
    );
    assert!(layout(1, 1, 3, &mut [level(1, 1, 8)]).is_none());
    assert!(layout(1, 1, 5, &mut [level(1, 1, -1)]).is_none());
    assert!(layout(4, 4, 5, &mut [level(4, 4, isize::MAX), level(2, 2, 16)]).is_none());
}
