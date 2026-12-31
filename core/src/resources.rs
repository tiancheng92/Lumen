use std::collections::HashMap;

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Usage {
    cpu: f64,
    memory: f64,
    power: f64,
    download: f64,
    upload: f64,
    read_rate: f64,
    write_rate: f64,
    wakeups: f64,
    threads: f64,
    received: f64,
    sent: f64,
    read_bytes: f64,
    written_bytes: f64,
    fast_cpu: f64,
    other_cpu: f64,
    gpu: f64,
}

impl Usage {
    fn include(&mut self, other: Self) {
        fn add(a: &mut f64, b: f64) {
            if b.is_finite() {
                *a = if a.is_finite() { *a + b } else { b };
            }
        }
        add(&mut self.cpu, other.cpu);
        add(&mut self.fast_cpu, other.fast_cpu);
        add(&mut self.other_cpu, other.other_cpu);
        add(&mut self.gpu, other.gpu);
        add(&mut self.memory, other.memory);
        add(&mut self.power, other.power);
        add(&mut self.download, other.download);
        add(&mut self.upload, other.upload);
        add(&mut self.read_rate, other.read_rate);
        add(&mut self.write_rate, other.write_rate);
        add(&mut self.wakeups, other.wakeups);
        add(&mut self.threads, other.threads);
        add(&mut self.received, other.received);
        add(&mut self.sent, other.sent);
        add(&mut self.read_bytes, other.read_bytes);
        add(&mut self.written_bytes, other.written_bytes);
    }
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Resource {
    pid: i32,
    parent: i32,
    owner: i32,
    uid: u32,
    start: u64,
    coalition: u64,
    measured: u64,
    ticks: u64,
    fast_ticks: u64,
    energy: u64,
    reads: u64,
    writes: u64,
    interrupts: u64,
    usage: Usage,
    total: Usage,
}

fn counter(n: u64) -> f64 {
    if n == u64::MAX { f64::NAN } else { n as f64 }
}

fn measure(rows: &mut [Resource], previous: &[Resource], now: u64, ns_per_tick: f64) -> bool {
    let old: HashMap<_, _> = previous.iter().map(|r| (r.pid, r)).collect();
    let mut index = HashMap::with_capacity(rows.len());
    let mut apps = HashMap::new();
    for (i, row) in rows.iter_mut().enumerate() {
        if row.pid <= 0 || row.start == 0 || index.insert(row.pid, i).is_some() {
            return false;
        }
        if row.owner == row.pid && row.coalition != 0 {
            // A coalition shared by multiple applications cannot identify an XPC owner.
            apps.entry((row.uid, row.coalition))
                .and_modify(|id| *id = 0)
                .or_insert(row.pid);
        }
        let last = old
            .get(&row.pid)
            .filter(|r| r.start == row.start && r.uid == row.uid && r.measured < now);
        // Detail sampling advances only the target's counters between full passes.
        let ticks = last.map_or(0, |r| now - r.measured) as f64;
        let nanos = ticks * ns_per_tick;
        let seconds = nanos / 1e9;
        row.measured = now;
        let delta = |field: fn(&Resource) -> u64| {
            let n = field(row);
            match last.map(|r| field(r)) {
                Some(before) if n >= before && n != u64::MAX => (n - before) as f64,
                _ => f64::NAN,
            }
        };
        let total = delta(|r| r.ticks);
        let fast = delta(|r| r.fast_ticks);
        let fast = if fast <= total { fast } else { f64::NAN };
        row.usage = Usage {
            cpu: total * 100.0 / ticks,
            fast_cpu: fast * 100.0 / ticks,
            other_cpu: (total - fast) * 100.0 / ticks,
            gpu: last.map_or(f64::NAN, |_| row.usage.gpu),
            power: delta(|r| r.energy) / nanos,
            read_rate: delta(|r| r.reads) / seconds,
            write_rate: delta(|r| r.writes) / seconds,
            wakeups: delta(|r| r.interrupts) / seconds,
            read_bytes: counter(row.reads),
            written_bytes: counter(row.writes),
            ..row.usage
        };
        row.total = row.usage;
    }

    let owners: Vec<_> = rows
        .iter()
        .enumerate()
        .map(|(i, row)| {
            let mut root = i;
            for _ in 0..64 {
                let current = &rows[root];
                if let Some(&app) = index.get(&current.owner)
                    && rows[app].owner == current.owner
                    && rows[app].uid == row.uid
                {
                    return app;
                }
                if current.parent <= 1 {
                    break;
                }
                let Some(&parent) = index.get(&current.parent) else {
                    break;
                };
                if rows[parent].uid != row.uid || rows[parent].start > current.start {
                    break;
                }
                if parent == i {
                    return i;
                }
                root = parent;
            }
            if let Some(app) = apps.get(&(row.uid, row.coalition))
                && let Some(&member) = index.get(app)
            {
                return member;
            }
            root
        })
        .collect();
    for (i, &root) in owners.iter().enumerate() {
        // Include each PID exactly once, never its already aggregated children.
        let owner = if owners[root] == root { root } else { i };
        rows[i].owner = rows[owner].pid;
        if i != owner {
            let usage = rows[i].usage;
            rows[owner].total.include(usage);
        }
    }
    true
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_resources(
    rows: *mut Resource,
    count: usize,
    previous: *const Resource,
    previous_count: usize,
    now: u64,
    ns_per_tick: f64,
) -> bool {
    if rows.is_null()
        || !rows.is_aligned()
        || !(1..=131072).contains(&count)
        || previous_count > 131072
        || !ns_per_tick.is_finite()
        || ns_per_tick <= 0.0
    {
        return false;
    }
    let old = if previous_count == 0 {
        &[]
    } else {
        if previous.is_null()
            || !previous.is_aligned()
            || rows.addr().abs_diff(previous.addr())
                < std::mem::size_of::<Resource>()
                    * if rows.addr() < previous.addr() {
                        count
                    } else {
                        previous_count
                    }
        {
            return false;
        }
        unsafe { std::slice::from_raw_parts(previous, previous_count) }
    };
    let rows = unsafe { std::slice::from_raw_parts_mut(rows, count) };
    measure(rows, old, now, ns_per_tick)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(pid: i32, parent: i32) -> Resource {
        Resource {
            pid,
            parent,
            start: pid as u64,
            ticks: 40,
            reads: 175,
            energy: 1_000_000_000,
            usage: Usage {
                memory: 10.0,
                ..Usage::default()
            },
            ..Resource::default()
        }
    }

    #[test]
    fn trees_bundles_and_unambiguous_coalitions() {
        let mut rows = [
            row(2, 1),
            row(3, 2),
            row(4, 3),
            row(5, 1),
            row(6, 1),
            row(7, 2),
            row(8, 2),
        ];
        rows[0].owner = 2;
        rows[0].coalition = 11;
        rows[3].coalition = 11;
        rows[4].owner = 2;
        rows[5].uid = 1;
        rows[6].owner = 8;
        let mut old = rows;
        for r in &mut old {
            r.ticks = 10;
            r.energy = 0;
            r.reads = 25;
        }
        assert!(measure(&mut rows, &old, 20, 25_000_000.0));
        assert_eq!(rows.map(|r| r.owner), [2, 2, 2, 2, 2, 7, 8]);
        assert_eq!(rows[0].total.cpu, 750.0);
        assert_eq!(rows[0].total.power, 10.0);
        assert_eq!(rows[0].total.read_rate, 1500.0);
        assert_eq!(rows[0].total.memory, 50.0);
        old[6].coalition = 11;
        assert!(measure(&mut old, &[], 0, 1.0));
        assert_eq!(old[3].owner, 5);
    }

    #[test]
    fn cpu_tiers_and_gpu_are_additive_and_missing_data_stays_unknown() {
        let old = [row(2, 1), row(3, 2), row(4, 2)];
        let mut rows = old;
        for r in &mut rows {
            r.ticks += 30;
            r.fast_ticks = 10;
            r.usage.gpu = 45.0;
        }
        rows[0].usage.gpu = f64::NAN;
        rows[2].fast_ticks = u64::MAX;
        assert!(measure(&mut rows, &old, 20, 1.0));
        assert_eq!(rows[0].total.cpu, 450.0);
        assert_eq!(rows[0].total.fast_cpu, 100.0);
        assert_eq!(rows[0].total.other_cpu, 200.0);
        assert_eq!(rows[0].total.gpu, 90.0);
        assert!(rows[2].usage.fast_cpu.is_nan() && rows[2].usage.other_cpu.is_nan());

        rows[1].fast_ticks = 31;
        rows[2].start += 1;
        assert!(measure(&mut rows, &old, 20, 1.0));
        assert!(rows[1].usage.fast_cpu.is_nan() && rows[1].usage.other_cpu.is_nan());
        assert!(rows[2].usage.gpu.is_nan() && rows[2].usage.fast_cpu.is_nan());
        assert!(rows[0].usage.gpu.is_nan());
    }

    #[test]
    fn focused_burst_is_not_counted_again_on_the_next_full_pass() {
        let mut old = [row(2, 1), row(3, 1)];
        let mut rows = old;
        rows[0].ticks += 10;
        rows[0].energy += 1_000_000_000;
        rows[1].ticks += 5;
        assert!(measure(&mut rows[..1], &old[..1], 10, 100_000_000.0));
        assert_eq!(rows[0].usage.cpu, 100.0);
        assert_eq!(rows[0].usage.power, 1.0);
        old[0] = rows[0];
        assert!(measure(&mut rows, &old, 20, 100_000_000.0));
        assert_eq!(rows[0].usage.cpu, 0.0);
        assert_eq!(rows[0].usage.power, 0.0);
        assert_eq!(rows[1].usage.cpu, 25.0);
    }

    #[test]
    fn invalid_counters_and_reused_pids_do_not_spike() {
        let mut rows = [row(2, 1), row(3, 2)];
        let old = rows;
        rows[0].start += 1;
        rows[1].energy = u64::MAX;
        rows[1].reads = 0;
        assert!(measure(&mut rows, &old, 10, 1.0));
        assert!(rows[0].usage.cpu.is_nan() && rows[0].total.power.is_nan());
        assert!(rows[1].usage.read_rate.is_nan());
        assert_eq!(rows[0].total.cpu, 0.0);
        assert!(!unsafe { lumen_resources(rows.as_mut_ptr(), 2, rows.as_ptr(), 2, 10, 1.0) });
        rows[1].pid = 2;
        assert!(!measure(&mut rows, &[], 0, 0.0));
    }
}
