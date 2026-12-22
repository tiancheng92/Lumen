use std::slice;

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_scroll_match(
    previous: *const u8,
    next: *const u8,
    width: i32,
    height: i32,
    top: *mut i32,
    bottom: *mut i32,
) -> i32 {
    if previous.is_null()
        || next.is_null()
        || top.is_null()
        || bottom.is_null()
        || !(8..=192).contains(&width)
        || !(24..=16384).contains(&height)
    {
        return -1;
    }
    // Swift lends two packed grayscale buffers and two writable row counts for this call.
    let len = (width * height) as usize;
    let a = unsafe { slice::from_raw_parts(previous, len) };
    let b = unsafe { slice::from_raw_parts(next, len) };
    let (distance, header, footer) = displacement(a, b, width as usize);
    unsafe {
        *top = header as i32;
        *bottom = footer as i32;
    }
    distance
}

fn difference(a: &[u8], b: &[u8]) -> u32 {
    a.iter()
        .zip(b)
        .map(|(&x, &y)| x.abs_diff(y).saturating_sub(2) as u32)
        .sum()
}

fn displacement<'a>(a: &'a [u8], b: &'a [u8], width: usize) -> (i32, usize, usize) {
    let height = a.len() / width;
    // Ignore the scrollbar at the right edge.
    let row = |image: &'a [u8], y: usize| {
        let start = y * width;
        &image[start..start + width - width / 20]
    };
    let delta: Vec<_> = (0..height)
        .map(|y| difference(row(a, y), row(b, y)))
        .collect();
    let changed = |d: &u32| *d >= width as u32;
    let Some(start) = delta.iter().position(changed) else {
        return (0, 0, 0);
    };
    let end = delta.iter().rposition(changed).unwrap() + 1;
    let body = end - start;
    if body < 8 {
        return (0, 0, 0);
    }
    // Compare both sides of moving edges, excluding blank rows and static toolbars.
    let anchors = |image| {
        (start..end - 1)
            .filter(|&y| {
                (changed(&delta[y]) || changed(&delta[y + 1]))
                    && difference(row(image, y), row(image, y + 1)) >= width as u32
            })
            .collect::<Vec<_>>()
    };
    let old = anchors(a);
    let new = anchors(b);
    let limit = (height * 3 / 4).min(body - (body / 5).clamp(4, 48)) as i32;
    let score = |shift: i32| {
        let mut error = 0;
        let mut reference = 0;
        for (rows, src, dst, offset) in [(&old, a, b, -shift), (&new, b, a, shift)] {
            let mut count = 0;
            let stride = rows.len().div_ceil(32).max(1);
            for &y in rows.iter().step_by(stride) {
                let other = (y as i32 + offset) as usize;
                if (start..end - 1).contains(&other) {
                    error += difference(row(src, y), row(dst, other));
                    error += difference(row(src, y + 1), row(dst, other + 1));
                    reference += delta[y] + delta[y + 1];
                    count += 1;
                }
            }
            if count < 2 {
                return 1.0;
            }
        }
        error as f32 / reference as f32
    };
    // A reverse or repeated match must not append duplicate content.
    let scores: Vec<_> = (-limit..=limit).map(score).collect();
    let Some((i, &best)) = scores.iter().enumerate().min_by(|a, b| a.1.total_cmp(b.1)) else {
        return (-1, 0, 0);
    };
    let distance = i as i32 - limit;
    if distance <= 0
        || best > 0.40
        || scores
            .iter()
            .enumerate()
            .any(|(j, &s)| i.abs_diff(j) > 1 && s <= best * 1.2 + 0.003)
    {
        return (-1, 0, 0);
    }
    (distance, start, height - end)
}

#[cfg(test)]
mod tests {
    use super::*;

    const W: usize = 80;
    const H: usize = 240;

    fn frame(offset: usize, content: impl Fn(usize, usize) -> u8) -> Vec<u8> {
        (0..W * H)
            .map(|i| {
                let (x, y) = (i % W, i / W);
                if x >= W - 3 {
                    return (y + offset) as u8;
                }
                if !(20..H - 12).contains(&y) {
                    return (x * y) as u8;
                }
                content(x, y + offset)
            })
            .collect()
    }

    fn texture(x: usize, y: usize) -> u8 {
        (x * y * 19 + y * y * 7 + x * 5 + y / 256 * 101) as u8
    }

    #[test]
    fn overlap_ignores_header_footer_scrollbar_and_minor_color_noise() {
        let a = frame(0, texture);
        for offset in [1, 15, 72, 127, 149] {
            let b = frame(offset, |x, y| texture(x, y).saturating_add(2));
            let (mut top, mut bottom) = (0, 0);
            let d = unsafe {
                lumen_scroll_match(
                    a.as_ptr(),
                    b.as_ptr(),
                    W as i32,
                    H as i32,
                    &mut top,
                    &mut bottom,
                )
            };
            assert_eq!((d, top, bottom), (offset as i32, 20, 12));
            assert_eq!(displacement(&b, &a, W).0, -1);
        }
    }

    #[test]
    fn sparse_text_and_subpixel_motion() {
        let text = |x, y| {
            if x < 45 && y % 32 < 10 && texture(x, y) < 120 {
                45u8
            } else {
                255
            }
        };
        let a = frame(0, text);
        let b = frame(33, |x, y| {
            ((3 * text(x, y) as u16 + text(x, y + 1) as u16) / 4) as u8
        });
        assert_eq!(displacement(&a, &b, W).0, 33);
    }

    #[test]
    fn rejects_unrelated_and_repeating_patterns() {
        let a = frame(0, texture);
        assert_eq!(displacement(&a, &a, W).0, 0);
        assert_eq!(displacement(&a, &frame(0, |x, y| texture(y, x)), W).0, -1);
        let stripe = |_, y: usize| if y % 24 < 10 { 240 } else { 64 };
        assert_eq!(displacement(&frame(0, stripe), &frame(7, stripe), W).0, -1);
        let white = frame(0, |_, _| 255);
        assert_eq!(displacement(&white, &frame(61, |_, _| 255), W).0, 0);
    }

    #[test]
    fn scroll_smaller_than_a_solid_row_height() {
        let bands = |_, y: usize| texture(23, y / 20);
        for d in [1, 7, 16] {
            assert_eq!(
                displacement(&frame(0, bands), &frame(d, bands), W).0,
                d as i32
            );
        }
    }
}
