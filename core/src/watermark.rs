use std::slice;

type Pixel = [u8; 4];
const TILE: usize = 16;
const FAINT: u8 = 80;

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_filter_watermarks(pixels: *mut u8, width: i32, height: i32) -> bool {
    if pixels.is_null() || width < 16 || height < 16 || width > 64_000_000 / height {
        return false;
    }
    // The screen recognizer lends a writable, tightly packed BGRA bitmap for this call.
    let image =
        unsafe { slice::from_raw_parts_mut(pixels.cast::<Pixel>(), (width * height) as usize) };
    filter(image, width as usize, height as usize)
}

#[derive(Default, Clone, Copy)]
struct Tile {
    background: Pixel,
    faint: u16,
    columns: [u8; TILE],
    contrast: u8,
    strong: u16,
    suppress: u8,
}

fn difference(a: Pixel, b: Pixel) -> u8 {
    let d = [0, 1, 2].map(|i| a[i] as i16 - b[i] as i16);
    let min = d[0].min(d[1]).min(d[2]);
    let max = d[0].max(d[1]).max(d[2]);
    // Preserve colored ink even when it has the same luminance as a gray stamp.
    if max - min > 12 {
        255
    } else {
        max.abs().max(min.abs()) as u8
    }
}

// Compare the distribution of strokes, not just the amount of gray in two lines.
fn profile(group: &[usize], tiles: &[Tile], cols: usize) -> Vec<u32> {
    let left = group.iter().map(|i| i % cols).min().unwrap();
    let right = group.iter().map(|i| i % cols).max().unwrap();
    let mut counts = vec![0; (right - left + 1) * TILE];
    for &j in group {
        let start = (j % cols - left) * TILE;
        for (i, &count) in tiles[j].columns.iter().enumerate() {
            counts[start + i] += u32::from(count);
        }
    }
    let start = counts.iter().position(|&v| v > 0).unwrap();
    let end = counts.iter().rposition(|&v| v > 0).unwrap();
    counts[start..=end]
        .chunks(8)
        .map(|c| c.iter().sum())
        .collect()
}

fn filter(image: &mut [Pixel], w: usize, h: usize) -> bool {
    let cols = w.div_ceil(TILE);
    let rows = h.div_ceil(TILE);
    let mut tiles = vec![Tile::default(); cols * rows];
    let neighbors = |i: usize| {
        let (x, y) = (i % cols, i / cols);
        (y.saturating_sub(1)..rows.min(y + 2)).flat_map(move |row| {
            (x.saturating_sub(1)..cols.min(x + 2)).map(move |col| row * cols + col)
        })
    };
    let positions = |i: usize| {
        let x = i % cols * TILE;
        let y = i / cols * TILE;
        (y..h.min(y + TILE)).flat_map(move |row| (x..w.min(x + TILE)).map(move |col| row * w + col))
    };
    for (i, tile) in tiles.iter_mut().enumerate() {
        // Find the local paper color by majority vote. Skip gradients and photographic areas.
        let mut bg = [0; 4];
        let mut votes = 0;
        let x = i % cols * TILE;
        let y = i / cols * TILE;
        for row in (y.saturating_sub(24)..h.min(y + 40)).step_by(5) {
            for col in (x.saturating_sub(24)..w.min(x + 40)).step_by(5) {
                let pixel = image[row * w + col];
                if votes == 0 {
                    bg = pixel;
                }
                votes += if pixel == bg { 1 } else { -1 };
            }
        }
        if bg[3] != 255 || votes < 4 {
            continue;
        }
        tile.background = bg;
        for p in positions(i) {
            if image[p] == bg {
                continue;
            }
            let delta = difference(image[p], bg);
            if delta > FAINT {
                tile.strong += 1;
            } else if delta >= 6
                && p >= w
                && p + w < image.len()
                && p % w > 0
                && p % w < w - 1
                && [p - 1, p + 1, p - w, p + w]
                    .iter()
                    .all(|&n| difference(image[n], bg) <= FAINT)
            {
                // Ignore antialiased edges of darker text.
                tile.faint += 1;
                tile.columns[p % w - x] += 1;
                tile.contrast = tile.contrast.max(delta);
            }
        }
    }

    let mut seen = vec![false; tiles.len()];
    let mut shapes = Vec::new();
    for i in 0..tiles.len() {
        if seen[i] || tiles[i].faint < 5 {
            continue;
        }
        let mut group = vec![i];
        seen[i] = true;
        let mut cursor = 0;
        let (mut sx, mut sy, mut xx, mut yy, mut xy) = (0., 0., 0., 0., 0.);
        let (mut ink, mut peak, mut overlap) = (0, 0, 0);
        while cursor < group.len() {
            let j = group[cursor];
            cursor += 1;
            let (x, y) = (j % cols, j / cols);
            let tile = tiles[j];
            ink += u32::from(tile.faint);
            peak = peak.max(tile.contrast);
            overlap += usize::from(tile.strong >= 8);
            sx += x as f64;
            sy += y as f64;
            xx += (x * x) as f64;
            yy += (y * y) as f64;
            xy += (x * y) as f64;
            for next in neighbors(j) {
                if !seen[next] && tiles[next].faint >= 5 {
                    seen[next] = true;
                    group.push(next);
                }
            }
        }
        if group.len() < 3 || ink < 48 {
            continue;
        }
        // A diagonal band has correlated tile coordinates and a nontrivial slope.
        let n = group.len() as f64;
        let (dx, dy, cov) = (n * xx - sx * sx, n * yy - sy * sy, n * xy - sx * sy);
        let tilted = cov * cov > 0.36 * dx * dy && cov.abs() > 0.15 * dx.max(dy);
        if tilted || overlap >= 2 {
            for j in group {
                tiles[j].suppress = peak;
            }
        } else {
            shapes.push((ink, peak, profile(&group, &tiles, cols), group));
        }
    }

    // Horizontal stamps need corroboration from a second impression of the same ink.
    shapes.sort_unstable_by_key(|s| (s.2.len(), s.0));
    for (i, (ink, peak, bars, group)) in shapes.iter().enumerate() {
        for (other, level, pattern, second) in &shapes[i + 1..] {
            if pattern.len() != bars.len() || other - ink > ink / 20 {
                break;
            }
            if peak.abs_diff(*level) <= 3
                && bars
                    .iter()
                    .zip(pattern)
                    .map(|(x, y)| x.abs_diff(*y))
                    .sum::<u32>()
                    <= ink / 8
            {
                for &j in group.iter().chain(second) {
                    tiles[j].suppress = tiles[j].suppress.max(*peak.max(level));
                }
            }
        }
    }
    let mut changed = false;
    for (i, tile) in tiles.iter().enumerate() {
        let bg = tile.background;
        let threshold = neighbors(i).map(|j| tiles[j].suppress).max().unwrap_or(0);
        if bg[3] == 0 || threshold == 0 {
            continue;
        }
        for p in positions(i) {
            if difference(image[p], bg) <= threshold {
                image[p] = bg;
            }
        }
        changed = true;
    }
    changed
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_across_an_intervening_unrelated_pattern() {
        let white = [255; 4];
        let gray = [222, 222, 222, 255];
        let mut image = vec![white; 160 * 192];
        // Three profiles of equal width and 200, 201, 202 ink pixels.
        for (n, y) in [16, 80, 144].into_iter().enumerate() {
            for x in [18, 33, 54, 68, 87] {
                let x = if n == 1 { 105 - x } else { x };
                for row in y..y + 10 {
                    image[row * 160 + x..row * 160 + x + 4].fill(gray);
                }
            }
            image[(y + 10) * 160 + 18..(y + 10) * 160 + 18 + n].fill(gray);
        }
        assert!(filter(&mut image, 160, 192));
        assert_eq!(image[16 * 160 + 18], white);
        assert_eq!(image[80 * 160 + 18], gray);
        assert_eq!(image[144 * 160 + 18], white);
    }

    #[test]
    fn repeated_ink_needs_a_matching_pattern_and_keeps_foreground() {
        const WHITE: Pixel = [255; 4];
        const GRAY: Pixel = [222, 222, 222, 255];
        let mut image = vec![WHITE; 160 * 128];
        let stroke = |pixels: &mut [Pixel], x: usize, y: usize| {
            for row in y..y + 10 {
                pixels[row * 160 + x..row * 160 + x + 4].fill(GRAY);
            }
        };
        for x in [18, 33, 54, 68, 87] {
            stroke(&mut image, x, 16);
            stroke(&mut image, 112 - x, 80);
        }
        let original = image.clone();
        assert!(!filter(&mut image, 160, 128));
        assert_eq!(image, original);

        image[64 * 160..].fill(WHITE);
        for x in [18, 33, 54, 68, 87] {
            stroke(&mut image, x + 32, 80);
        }
        let color = [225, 210, 238, 255];
        image[16 * 160 + 45] = color;
        assert!(filter(&mut image, 160, 128));
        assert_eq!(image[16 * 160 + 18], WHITE);
        assert_eq!(image[80 * 160 + 50], WHITE);
        assert_eq!(image[16 * 160 + 45], color);
    }
}
