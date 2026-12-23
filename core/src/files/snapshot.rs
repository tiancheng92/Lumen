use super::{Entry, Exclusions, State, prefix, scan, split_path, walk};
use std::{
    collections::HashMap,
    fs::{self, OpenOptions},
    hash::{DefaultHasher, Hash, Hasher},
    io::Write,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::{Arc, RwLock},
    time::{SystemTime, UNIX_EPOCH},
};

pub(super) struct Snapshot {
    path: PathBuf,
    scope: DefaultHasher,
    started: u64,
}

fn changed(meta: &fs::Metadata, since: u64) -> bool {
    i128::from(meta.ctime()) * 1_000_000_000 + i128::from(meta.ctime_nsec()) >= i128::from(since)
}

fn stamp(path: &Path) -> Result<(u64, i64, i64), std::io::ErrorKind> {
    path.metadata()
        .map(|m| (m.ino(), m.ctime(), m.ctime_nsec()))
        .map_err(|e| e.kind())
}

fn rules(dir: &Path) -> u64 {
    let mut hash = DefaultHasher::new();
    for file in super::IGNORE_FILES {
        stamp(&dir.join(file)).hash(&mut hash);
    }
    hash.finish()
}

impl Snapshot {
    pub(super) fn new(path: PathBuf, roots: &[PathBuf], blocked: &Exclusions) -> Self {
        let mut scope = DefaultHasher::new();
        ("Lumen index v3", roots, &blocked.paths).hash(&mut scope);
        if !blocked.patterns.is_empty() {
            blocked.patterns.hash(&mut scope);
        }
        for root in roots {
            root.metadata()
                .ok()
                .map(|m| (m.dev(), m.ino()))
                .hash(&mut scope);
            for parent in root.ancestors().skip(1) {
                rules(parent).hash(&mut scope);
            }
        }
        if let Some(global) = ignore::gitignore::gitconfig_excludes_path() {
            (&global, stamp(&global)).hash(&mut scope);
        }
        // Subscriptions precede traversal. Changes during the walk must also be replayed on restart.
        let started = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos() as u64;
        Self {
            path,
            scope,
            started,
        }
    }

    fn checksum(&self, bytes: &[u8]) -> [u8; 8] {
        let mut hash = self.scope.clone();
        hash.write(bytes);
        hash.finish().to_le_bytes()
    }

    pub(super) fn load(
        &self,
        state: &Arc<RwLock<State>>,
        roots: &[PathBuf],
        blocked: &Arc<Exclusions>,
    ) -> Option<bool> {
        let meta = self.path.symlink_metadata().ok()?;
        if !meta.is_file() || meta.mode() & 0o077 != 0 {
            return None;
        }
        let bytes = fs::read(&self.path).ok()?;
        let (data, checksum) = bytes.split_at(bytes.len().checked_sub(8)?);
        if self.checksum(data) != checksum {
            return None;
        }
        let since = u64::from_le_bytes(data.get(..8)?.try_into().ok()?);
        if since == 0 || since > self.started {
            return None;
        }

        let mut groups = HashMap::new();
        let mut remaining = &data[8..];
        while !remaining.is_empty() {
            let size = u32::from_le_bytes(remaining.get(..4)?.try_into().ok()?) as usize;
            let signature = u64::from_le_bytes(remaining.get(4..12)?.try_into().ok()?);
            let (group, rest) = remaining[12..].split_at_checked(size)?;
            let (dir, names) = std::str::from_utf8(group).ok()?.split_once('\0')?;
            groups.insert(dir, (signature, names));
            remaining = rest;
        }

        let mut dirty = false;
        let mut pending = roots.to_vec();
        while let Some(dir) = pending.pop() {
            if Arc::strong_count(state) == 1 {
                return Some(false);
            }
            let Ok(meta) = dir.symlink_metadata() else {
                scan(state, &dir, blocked);
                dirty = true;
                continue;
            };
            if !meta.is_dir() {
                dirty = true;
                continue;
            }
            let Some((_, names)) = groups
                .remove(dir.to_str()?)
                .filter(|(sig, _)| *sig == rules(&dir))
            else {
                // New subtree or changed ignore rules: reuse the normal recursive walker.
                scan(state, &dir, blocked);
                dirty = true;
                continue;
            };
            let mut children = Vec::new();
            let mut invalid = false;
            let mut add = |name: &str, directory: bool| {
                let Some(entry) = Entry::new(name, directory) else {
                    invalid = true;
                    return;
                };
                if directory {
                    pending.push(dir.join(name));
                }
                children.push(entry);
            };
            if changed(&meta, since) {
                // A new child does not invalidate the listings of its siblings.
                walk(state, &dir, blocked, Some(1), |path, directory| {
                    add(split_path(&path).1, directory);
                });
                dirty = true;
            } else {
                for record in names.split_terminator('\0') {
                    let name = record.strip_suffix('/').unwrap_or(record);
                    if name.is_empty() || name.contains('/') || name.starts_with('.') {
                        return None;
                    }
                    // Older snapshots skipped only lowercase .app bundles.
                    if super::is_app_bundle(name) {
                        dirty = true;
                        continue;
                    }
                    add(name, record != name);
                }
            }
            if invalid {
                return None;
            }
            children.sort_unstable_by(|a, b| a.name().cmp(b.name()));
            children.dedup_by(|a, b| a.name() == b.name());
            children.shrink_to_fit();
            let mut index = state.write().unwrap();
            index.count += children.len();
            if let Some(previous) = index.folders_mut().insert(prefix(dir.to_str()?), children) {
                index.count -= previous.len();
            }
        }
        Some(dirty)
    }

    // Only the active index can publish or remove a snapshot during a scope switch.
    fn commit(&self, state: &Arc<RwLock<State>>, action: impl FnOnce() -> std::io::Result<()>) {
        let active = crate::FILES.read().unwrap();
        if active
            .as_ref()
            .is_some_and(|index| Arc::ptr_eq(&index.state, state))
            && let Err(error) = action()
            && error.kind() != std::io::ErrorKind::NotFound
        {
            state.write().unwrap().errors += 1;
        }
    }

    pub(super) fn clear(&self, state: &Arc<RwLock<State>>) {
        self.commit(state, || fs::remove_file(&self.path));
    }

    pub(super) fn save(&self, state: &Arc<RwLock<State>>) {
        if Arc::strong_count(state) == 1 {
            return;
        }
        let mut data = self.started.to_le_bytes().to_vec();
        let index = state.read().unwrap();
        for (prefix, children) in &index.folders {
            let dir = if prefix == "/" {
                "/"
            } else {
                prefix.trim_end_matches('/')
            };
            // Unreadable directories must be retried instead of being cached as empty.
            if index.incomplete.contains(Path::new(dir)) {
                continue;
            }
            let start = data.len();
            data.extend_from_slice(&[0; 4]);
            data.extend_from_slice(&rules(Path::new(dir)).to_le_bytes());
            data.extend_from_slice(dir.as_bytes());
            data.push(0);
            for entry in children {
                data.extend_from_slice(entry.name().as_bytes());
                if entry.directory {
                    data.push(b'/');
                }
                data.push(0);
            }
            let Ok(size) = u32::try_from(data.len() - start - 12) else {
                return;
            };
            data[start..start + 4].copy_from_slice(&size.to_le_bytes());
        }
        drop(index);
        data.extend_from_slice(&self.checksum(&data));
        let tmp = self.path.with_extension(format!(
            "{}.{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let mut file = match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
        {
            Ok(file) => file,
            Err(_) => {
                state.write().unwrap().errors += 1;
                return;
            }
        };
        if file.write_all(&data).is_ok() {
            self.commit(state, || fs::rename(&tmp, &self.path));
        } else {
            state.write().unwrap().errors += 1;
        }
        let _ = fs::remove_file(tmp);
    }
}
