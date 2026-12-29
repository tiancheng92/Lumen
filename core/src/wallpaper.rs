// Count the total covered height under each node of a tree of adjacent y intervals.
fn update(tree: &mut [(i32, f64)], node: usize, ys: &[f64], top: f64, bottom: f64, delta: i32) {
    let last = ys.len() - 1;
    if top <= ys[0] && ys[last] <= bottom {
        tree[node].0 += delta;
    } else {
        let mid = last / 2;
        if top < ys[mid] {
            update(tree, node * 2, &ys[..=mid], top, bottom, delta);
        }
        if bottom > ys[mid] {
            update(tree, node * 2 + 1, &ys[mid..], top, bottom, delta);
        }
    }
    tree[node].1 = if tree[node].0 > 0 {
        ys[last] - ys[0]
    } else if last == 1 {
        0.0
    } else {
        tree[node * 2].1 + tree[node * 2 + 1].1
    };
}

// The caller provides length readable doubles for this call only.
#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_window_coverage(rects: *const f64, length: usize) -> f64 {
    const MAX_LENGTH: usize = 4 * (65_536 + 1);
    if rects.is_null()
        || !rects.is_aligned()
        || !(4..=MAX_LENGTH).contains(&length)
        || length % 4 != 0
    {
        return -1.0;
    }
    let values = unsafe { std::slice::from_raw_parts(rects, length) };
    if !values.iter().all(|n| n.is_finite() && n.abs() <= 1e9) {
        return -1.0;
    }
    let (windows, _) = values.as_chunks::<4>();
    let [x, y, w, h] = windows[0];
    if w < 1.0 || h < 1.0 {
        return -1.0;
    }
    let mut events = Vec::with_capacity(length / 2);
    let mut ys = Vec::with_capacity(length / 2);
    for &[left, top, width, height] in &windows[1..] {
        let (left, right) = (left.max(x), (left + width).min(x + w));
        let (top, bottom) = (top.max(y), (top + height).min(y + h));
        if left < right && top < bottom {
            events.extend([(left, top, bottom, 1), (right, top, bottom, -1)]);
            ys.extend([top, bottom]);
        }
    }
    if events.is_empty() {
        return 0.;
    }
    events.sort_unstable_by(|a, b| a.0.total_cmp(&b.0));
    ys.sort_unstable_by(f64::total_cmp);
    ys.dedup();
    let mut tree = vec![(0, 0.); 2 * (ys.len() - 1).next_power_of_two()];
    let mut area = 0.0;
    let mut previous = x;
    for (edge, top, bottom, delta) in events {
        area += tree[1].1 * (edge - previous);
        update(&mut tree, 1, &ys, top, bottom, delta);
        previous = edge;
    }
    (area / (w * h)).clamp(0.0, 1.0)
}

#[test]
fn clipped_windows_count_overlap_only_once() {
    let coverage = |r: &[f64]| unsafe { lumen_window_coverage(r.as_ptr(), r.len()) };
    assert_eq!(coverage(&[-100., 0., 100., 100.]), 0.);
    assert_eq!(
        coverage(&[
            -100., 0., 100., 100., -120., -20., 90., 150., -50., 0., 90., 50.
        ]),
        0.85
    );
    assert_eq!(coverage(&[0., 0., 0., 50.]), -1.);
    assert_eq!(coverage(&[0., 0., 1., 1., f64::NAN, 0., 2., 2.]), -1.);
    assert_eq!(unsafe { lumen_window_coverage(std::ptr::null(), 4) }, -1.);
    let mut many = vec![0., 0., 100., 100.];
    for _ in 0..1024 {
        many.extend([0., 0., 50., 100.]);
    }
    many.extend([50., 0., 50., 100.]);
    assert_eq!(coverage(&many), 1.);
    assert_eq!(coverage(&vec![0.; 4 * (65_536 + 2)]), -1.);
}

#[test]
fn sweep_matches_pixel_union() {
    let mut input = vec![0., 0., 32., 32.];
    let mut covered = [[false; 32]; 32];
    for i in 0..80 {
        let x = (i * 19) % 41;
        let y = (i * 17) % 37;
        let w = i % 7 + 1;
        let h = i % 13 + 1;
        input.extend([x as f64, y as f64, w as f64, h as f64]);
        for row in covered.iter_mut().skip(y).take(h) {
            for pixel in row.iter_mut().skip(x).take(w) {
                *pixel = true;
            }
        }
        let expected = covered.iter().flatten().filter(|p| **p).count() as f64 / 1024.;
        assert_eq!(
            unsafe { lumen_window_coverage(input.as_ptr(), input.len()) },
            expected
        );
    }
}
