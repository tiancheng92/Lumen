mod snapshot;

use super::{Status, TICKET};
use ignore::gitignore::{Gitignore, GitignoreBuilder};
use ignore::{IncrementalIgnore, WalkBuilder};
use notify::{Event, EventKind, RecursiveMode, Watcher, event::ModifyKind};
use snapshot::Snapshot;
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::Range,
    path::{Path, PathBuf},
    sync::{Arc, OnceLock, RwLock, atomic::Ordering, mpsc},
    thread,
    time::{Duration, Instant},
};

struct Entry {
    text: Box<str>,
    name_len: u16,
    lowercase_chars: u8,
    mask: u32,
    directory: bool,
}

// Missing bits rule out a match. Collisions still go through the literal UTF-8 search.
fn byte_mask(text: &str) -> u32 {
    text.bytes()
        .fold(0, |mask, b| mask | 1u32.wrapping_shl(u32::from(b)))
}

impl Entry {
    fn new(name: &str, directory: bool) -> Option<Self> {
        // Only a single filename component is stored, never a full path.
        let name_len = u16::try_from(name.len()).ok()?;
        let mut text = super::folded(name);
        let mask = byte_mask(&text);
        let lowercase_chars = text.chars().count().min(u8::MAX as usize) as u8;
        // Store a differing lowercase spelling after the original in the same allocation.
        if text != name {
            text.insert_str(0, name);
        }
        Some(Self {
            text: text.into_boxed_str(),
            name_len,
            lowercase_chars,
            mask,
            directory,
        })
    }

    fn name(&self) -> &str {
        &self.text[..usize::from(self.name_len)]
    }

    fn lowercase(&self) -> &str {
        let len = usize::from(self.name_len);
        if len == self.text.len() {
            &self.text
        } else {
            &self.text[len..]
        }
    }
}

fn split_path(path: &str) -> (&str, &str) {
    path.split_at(path.rfind('/').map_or(0, |i| i + 1))
}

fn prefix(dir: &str) -> String {
    format!("{}/", dir.trim_end_matches('/'))
}

#[derive(Default)]
struct State {
    folders: BTreeMap<Arc<str>, usize>,
    slots: Vec<(Arc<str>, Vec<Entry>)>,
    free: Vec<usize>,
    order: OnceLock<Vec<(usize, Range<usize>)>>,
    count: usize,
    incomplete: BTreeSet<PathBuf>,
    scanning: bool,
    errors: usize,
    revision: usize,
}

impl State {
    fn edit(lock: &RwLock<Self>) -> std::sync::RwLockWriteGuard<'_, Self> {
        lock.write().unwrap_or_else(|error| {
            let mut state = error.into_inner();
            *state = Self {
                errors: 1,
                ..Self::default()
            };
            lock.clear_poison();
            state
        })
    }

    fn failed(lock: &RwLock<Self>) {
        let mut state = Self::edit(lock);
        *state = Self {
            errors: 1,
            ..Self::default()
        };
    }

    fn ensure_folder(&mut self, key: String) -> usize {
        self.order.take();
        if let Some(&slot) = self.folders.get(key.as_str()) {
            return slot;
        }
        let key: Arc<str> = Arc::from(key);
        let slot = if let Some(slot) = self.free.pop() {
            self.slots[slot] = (Arc::clone(&key), Vec::new());
            slot
        } else {
            let slot = self.slots.len();
            self.slots.push((Arc::clone(&key), Vec::new()));
            slot
        };
        self.folders.insert(key, slot);
        slot
    }

    pub(super) fn insert_folder(&mut self, key: String, children: Vec<Entry>) {
        self.order.take();
        self.count += children.len();
        if let Some(&slot) = self.folders.get(key.as_str()) {
            let previous = std::mem::replace(&mut self.slots[slot].1, children);
            self.count -= previous.len();
        } else {
            let key: Arc<str> = Arc::from(key);
            let slot = if let Some(slot) = self.free.pop() {
                self.slots[slot] = (Arc::clone(&key), children);
                slot
            } else {
                let slot = self.slots.len();
                self.slots.push((Arc::clone(&key), children));
                slot
            };
            self.folders.insert(key, slot);
        }
    }

    fn build_order(&self) -> Vec<(usize, Range<usize>)> {
        let sorted: Vec<(&str, usize)> = self
            .folders
            .iter()
            .map(|(k, &slot)| (k.as_ref(), slot))
            .collect();
        path_order(&sorted, &self.slots)
    }

    fn clear(&mut self) {
        self.order.take();
        self.folders.clear();
        self.slots.clear();
        self.free.clear();
        self.count = 0;
    }

    fn insert(&mut self, path: &str, directory: bool) {
        let (parent, name) = split_path(path);
        let Some(entry) = Entry::new(name, directory) else {
            self.errors += 1;
            return;
        };
        self.order.take();
        if directory {
            let key = prefix(path);
            if !self.folders.contains_key(key.as_str()) {
                self.ensure_folder(key);
            }
        }
        let slot = match self.folders.get(parent).copied() {
            Some(slot) => slot,
            None => self.ensure_folder(parent.to_owned()),
        };
        let children = &mut self.slots[slot].1;
        if children.last().is_none_or(|last| last.name() < name) {
            children.push(entry);
        } else {
            match children.binary_search_by(|item| item.name().cmp(name)) {
                Ok(i) => {
                    children[i] = entry;
                    return;
                }
                Err(i) => children.insert(i, entry),
            }
        }
        self.count += 1;
    }

    fn remove(&mut self, path: &str, root: bool) {
        if path == "/" {
            self.clear();
            return;
        }
        self.order.take();
        let (parent, name) = split_path(path);
        let removed = self.folders.get(parent).copied().and_then(|slot| {
            let items = &mut self.slots[slot].1;
            let i = items.binary_search_by(|item| item.name().cmp(name)).ok()?;
            Some(items.remove(i))
        });
        self.count -= usize::from(removed.is_some());
        if root || removed.is_some_and(|entry| entry.directory) {
            // In UTF-8 byte order, all descendants fall between "dir/" and "dir0".
            let start: Arc<str> = Arc::from(prefix(path));
            let end: Arc<str> = Arc::from(format!("{path}0"));
            let freed: Vec<usize> = self
                .folders
                .extract_if(start..end, |_, _| true)
                .map(|(_, slot)| slot)
                .collect();
            for slot in freed {
                self.count -= self.slots[slot].1.len();
                self.slots[slot].1.clear();
                self.slots[slot].1.shrink_to_fit();
                self.free.push(slot);
            }
        }
    }
}

// Adjacent directories interrupt their parents' filename order: a, a.txt, a/b, a0.
fn path_order(
    sorted: &[(&str, usize)],
    slots: &[(Arc<str>, Vec<Entry>)],
) -> Vec<(usize, Range<usize>)> {
    let mut order = Vec::with_capacity(sorted.len());
    let mut stack = Vec::new();
    for i in 0..sorted.len() {
        stack.push((i, 0));
        while let Some((sorted_idx, start)) = stack.last_mut() {
            let (parent, slot) = sorted[*sorted_idx];
            let children = &slots[slot].1;
            let stop = sorted
                .get(i + 1)
                .and_then(|(next, _)| next.strip_prefix(parent));
            let end = stop.map_or(children.len(), |name| {
                *start + children[*start..].partition_point(|entry| entry.name() < name)
            });
            if end > *start {
                order.push((slot, *start..end));
            }
            if end < children.len() {
                *start = end;
                break;
            }
            stack.pop();
        }
    }
    order
}

pub struct Exclusions {
    paths: BTreeSet<PathBuf>,
    patterns: Vec<String>,
    matcher: Gitignore,
}

impl Exclusions {
    pub fn new(paths: Vec<PathBuf>, patterns: Vec<String>) -> Option<Self> {
        let mut builder = GitignoreBuilder::new("/");
        builder.allow_unclosed_class(false);
        for pattern in &patterns {
            if pattern.trim().is_empty()
                || pattern.starts_with(['!', '#'])
                || pattern.contains(['\0', '\r', '\n'])
            {
                return None;
            }
            // Exclude the directory itself as well as its contents for a trailing /**.
            let glob = pattern
                .strip_suffix("**")
                .filter(|dir| dir.ends_with('/'))
                .unwrap_or(pattern);
            builder.add_line(None, glob).ok()?;
        }
        let matcher = builder.build().ok()?;
        if matcher.len() != patterns.len() {
            return None;
        }
        Some(Self {
            paths: paths.into_iter().collect(),
            patterns,
            matcher,
        })
    }

    fn contains(&self, path: &Path, directory: bool) -> bool {
        self.paths.contains(path) || self.matcher.matched(path, directory).is_ignore()
    }
}

pub struct FileIndex {
    state: Arc<RwLock<State>>,
    stop: mpsc::Sender<Option<notify::Result<Event>>>,
}

impl FileIndex {
    pub fn start(
        roots: Vec<PathBuf>,
        mut exclusions: Exclusions,
        cache: Option<PathBuf>,
        rebuild: bool,
    ) -> Self {
        let state = Arc::new(RwLock::new(State {
            scanning: true,
            ..State::default()
        }));
        let (tx, rx) = mpsc::channel();
        let index = Self {
            state: state.clone(),
            stop: tx.clone(),
        };
        let worker = move || {
            exclusions.paths = exclusions.paths.into_iter().map(canonical).collect();
            let blocked = Arc::new(exclusions);
            let selected: BTreeSet<_> = roots
                .into_iter()
                .filter(|p| !p.is_symlink())
                .map(canonical)
                .filter(|p| {
                    !p.ancestors()
                        .any(|dir| dir.ends_with(".git") || blocked.contains(dir, true))
                })
                .collect();
            let mut roots = Vec::new();
            let mut watches = Vec::new();
            for path in &selected {
                if let Some(parent) = path.ancestors().skip(1).find(|p| selected.contains(*p)) {
                    // An outer walk skips e.g. ~/Library, but can still watch its selected subfolders.
                    if !path.ancestors().take_while(|p| *p != parent).any(excluded) {
                        continue;
                    }
                } else {
                    watches.push(path);
                }
                roots.push(path.clone());
            }
            let mut cache = cache.map(Snapshot::new);
            if roots.is_empty() || Arc::strong_count(&state) == 1 {
                if let Some(cache) = cache {
                    cache.clear(&state);
                }
                State::edit(&state).scanning = false;
                return;
            }
            // Only stat inherited rule files. Watching their parents would subscribe to all of /.
            let mut parents = BTreeMap::new();
            for parent in roots.iter().flat_map(|root| root.ancestors().skip(1)) {
                parents
                    .entry(parent)
                    .or_insert_with(|| snapshot::rules(parent));
            }
            if let Some(cache) = &mut cache {
                cache.set_scope(&roots, &blocked, &parents);
            }
            // Subscribe first so a rename during the initial walk is not lost.
            let scopes = roots.clone();
            let ignored = blocked.clone();
            let mut global = ignore::gitignore::gitconfig_excludes_path();
            let mut watcher =
                notify::recommended_watcher(move |mut event: notify::Result<Event>| {
                    if let Ok(e) = &mut event
                        && e.paths.iter().any(|path| {
                            Some(path) == global.as_ref()
                                || path.ends_with(".gitconfig")
                                || path.ends_with(".config/git/config")
                        })
                    {
                        global = ignore::gitignore::gitconfig_excludes_path();
                        e.paths.clone_from(&scopes);
                        let _ = tx.send(Some(event));
                        return;
                    }
                    if event
                        .as_mut()
                        .ok()
                        .is_none_or(|e| relevant(e, &scopes, &ignored))
                    {
                        let _ = tx.send(Some(event));
                    }
                });
            if let Ok(watcher) = &mut watcher {
                let mut paths = watcher.paths_mut();
                for root in watches {
                    if paths.add(root, RecursiveMode::Recursive).is_err() {
                        State::edit(&state).errors += 1;
                    }
                }
                if paths.commit().is_err() {
                    State::edit(&state).errors += 1;
                }
            } else {
                State::edit(&state).errors += 1;
            }
            // A manual rebuild leaves the old snapshot in place until atomic replacement.
            let reusable = cache.as_ref().filter(|_| !rebuild);
            let restored = reusable.and_then(|cache| cache.load(&state, &roots, &blocked));
            if restored.is_none() {
                State::edit(&state).clear();
                if let Some(cache) = reusable {
                    cache.clear(&state);
                }
                for root in &roots {
                    scan(&state, root, &blocked);
                }
            }
            if restored != Some(false)
                && let Some(cache) = &cache
            {
                cache.save(&state);
            }
            State::edit(&state).scanning = false;

            let mut next_save = Instant::now();
            let mut save_at: Option<Instant> = None;
            let mut parent_interval = Duration::from_secs(1);
            let mut check_at = Instant::now();
            loop {
                let deadline = save_at.map_or(check_at, |save| save.min(check_at));
                let first =
                    match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                        Ok(None) | Err(mpsc::RecvTimeoutError::Disconnected) => return,
                        Ok(event) => {
                            thread::sleep(Duration::from_millis(80));
                            Some(event)
                        }
                        Err(mpsc::RecvTimeoutError::Timeout) => None,
                    };
                let mut changed = BTreeSet::new();
                if Instant::now() >= check_at {
                    let mut rule_changed = false;
                    for (&parent, last) in &mut parents {
                        let current = snapshot::rules(parent);
                        if current != *last {
                            *last = current;
                            rule_changed = true;
                            changed.extend(roots.iter().filter(|r| r.starts_with(parent)).cloned());
                        }
                    }
                    if rule_changed
                        && let Some(cache) = &mut cache
                    {
                        cache.set_scope(&roots, &blocked, &parents);
                    }
                    // Back off ancestor rule polling while idle, and snap back on any activity.
                    parent_interval = if rule_changed {
                        Duration::from_secs(1)
                    } else {
                        (parent_interval * 2).min(Duration::from_secs(30))
                    };
                    check_at = Instant::now() + parent_interval;
                }
                for event in first.into_iter().chain(rx.try_iter()) {
                    let Some(event) = event else { return };
                    let Ok(event) = event else {
                        State::edit(&state).errors += 1;
                        continue;
                    };
                    changed.extend(event.paths);
                }
                if !changed.is_empty() {
                    parent_interval = Duration::from_secs(1);
                    check_at = check_at.min(Instant::now() + parent_interval);
                    refresh(&state, &roots, &blocked, changed);
                    State::edit(&state).revision += 1;
                    // Coalesce bursts and never rewrite a large snapshot for every file event.
                    save_at = cache
                        .as_ref()
                        .map(|_| next_save.max(Instant::now() + Duration::from_secs(2)));
                } else if save_at.is_some_and(|time| time <= Instant::now()) {
                    if let Some(cache) = &cache {
                        cache.save(&state);
                    }
                    next_save = Instant::now() + Duration::from_secs(60);
                    save_at = None;
                }
            }
        };
        let failed = Arc::downgrade(&index.state);
        let spawned = thread::Builder::new()
            .name("Lumen index".into())
            .spawn(move || {
                // A failed worker must never publish a partially modified index or stay "scanning".
                if std::panic::catch_unwind(worker).is_err()
                    && let Some(failed) = failed.upgrade()
                {
                    State::failed(&failed);
                }
            });
        if spawned.is_err() {
            State::failed(&index.state);
        }
        index
    }

    pub fn visit(
        &self,
        query: &str,
        ticket: u64,
        mut f: impl FnMut(&str, &str, &str, bool, usize),
    ) {
        if ticket != TICKET.load(Ordering::Relaxed) {
            return;
        }
        let path_term = query
            .split_whitespace()
            .filter_map(|term| term.rfind('/').map(|i| (term, i + 1)))
            .max_by_key(|(term, split)| (*split, term.len()))
            .map(|(term, split)| {
                let (parent, name) = term.split_at(split);
                (
                    memchr::memmem::Finder::new(term),
                    parent,
                    name,
                    byte_mask(name),
                )
            });
        let required = query
            .split_whitespace()
            .map(byte_mask)
            .fold(0, |a, b| a | b);
        let mut folded = String::new();
        let Ok(state) = self.state.read() else { return };
        let order = state.order.get_or_init(|| state.build_order());
        for &(slot, ref range) in order {
            let (parent, children) = &state.slots[slot];
            let parent: &str = parent;
            let children = &children[range.clone()];
            let Some((term, prefix, suffix, name_mask)) = &path_term else {
                for entry in children {
                    if ticket != TICKET.load(Ordering::Relaxed) {
                        return;
                    }
                    if entry.mask & required == required {
                        f(
                            parent,
                            entry.name(),
                            entry.lowercase(),
                            entry.directory,
                            usize::from(entry.lowercase_chars),
                        );
                    }
                }
                continue;
            };
            let mut needed = 0;
            let mut name_prefix = "";

            if ticket != TICKET.load(Ordering::Relaxed) {
                return;
            }
            let ascii = parent.is_ascii();
            if ascii {
                folded.clear();
                folded.push_str(parent);
                folded.make_ascii_lowercase();
            } else {
                folded = super::folded(parent);
            }
            // A path term either matches inside the parent or crosses its final slash.
            if term.find(folded.as_bytes()).is_none() {
                if suffix.is_empty() || !folded.ends_with(prefix) {
                    continue;
                }
                name_prefix = suffix;
                needed = *name_mask;
            }
            let prefix_chars = if ascii {
                folded.len()
            } else {
                folded.chars().count()
            };
            if term.needle().len() != query.len() {
                needed |= required & !byte_mask(&folded);
            }
            let prefix_len = folded.len();
            for entry in children {
                if ticket != TICKET.load(Ordering::Relaxed) {
                    return;
                }
                if entry.mask & needed != needed {
                    continue;
                }
                let name = entry.lowercase();
                if !name_prefix.is_empty() && !name.starts_with(name_prefix) {
                    continue;
                }
                folded.truncate(prefix_len);
                folded.push_str(name);
                f(
                    parent,
                    entry.name(),
                    &folded,
                    entry.directory,
                    prefix_chars + usize::from(entry.lowercase_chars),
                );
            }
        }
    }

    pub fn status(&self) -> Status {
        let Ok(state) = self.state.read() else {
            return Status {
                errors: 1,
                ..Status::default()
            };
        };
        Status {
            count: state.count,
            scanning: state.scanning,
            errors: state.errors,
            revision: state.revision,
        }
    }

    pub fn is_directory(&self, path: &str) -> Option<bool> {
        let (parent, name) = split_path(path);
        let state = self.state.read().ok()?;
        let &slot = state.folders.get(parent)?;
        let items = &state.slots[slot].1;
        let i = items.binary_search_by(|item| item.name().cmp(name)).ok()?;
        Some(items[i].directory)
    }
}

// Keep the resolved parent even for excluded directories that do not exist yet.
fn canonical(path: PathBuf) -> PathBuf {
    for ancestor in path.ancestors() {
        if let Ok(mut absolute) = ancestor.canonicalize() {
            if ancestor != path
                && let Ok(suffix) = path.strip_prefix(ancestor)
            {
                absolute.push(suffix);
            }
            return absolute;
        }
    }
    path
}

impl Drop for FileIndex {
    fn drop(&mut self) {
        let _ = self.stop.send(None);
    }
}

const IGNORE_FILES: [&str; 3] = [".gitignore", ".ignore", ".git/info/exclude"];

fn relevant(event: &mut Event, roots: &[PathBuf], blocked: &Exclusions) -> bool {
    if event.need_rescan() {
        event.paths = roots.to_vec();
        return true;
    }
    let names_changed = matches!(
        event.kind,
        EventKind::Create(_) | EventKind::Remove(_) | EventKind::Modify(ModifyKind::Name(_))
    );
    event.paths.retain_mut(|path| {
        if let Some(file) = IGNORE_FILES.iter().find(|file| path.ends_with(file)) {
            for _ in Path::new(file).components() {
                path.pop();
            }
            true
        } else {
            names_changed
        }
    });
    // A parent move or a rescan must also refresh explicitly selected subtrees.
    for root in roots {
        if event.paths.iter().any(|p| root != p && root.starts_with(p)) {
            event.paths.push(root.clone());
        }
    }
    event.paths.retain(|path| {
        !path
            .ancestors()
            .take_while(|&p| !roots.iter().any(|r| r == p))
            .any(|p| excluded(p) || blocked.contains(p, p != path))
    });
    !event.paths.is_empty()
}

fn is_app_bundle(name: &str) -> bool {
    name.rsplit_once('.')
        .is_some_and(|(_, ext)| ext.eq_ignore_ascii_case("app"))
}

fn excluded(path: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
        return true;
    };
    name.starts_with('.')
        || matches!(
            name,
            "node_modules" | "target" | "__pycache__" | "DerivedData" | "build" | "dist" | "Caches"
        )
        || is_app_bundle(name)
        || name.ends_with(".photoslibrary")
        || (name == "Library" && path.parent() == std::env::home_dir().as_deref())
        || (name == "mod" && path.ends_with("go/pkg/mod"))
}

fn scan(state: &Arc<RwLock<State>>, root: &Path, blocked: &Arc<Exclusions>) {
    if let Some(path) = root.to_str() {
        State::edit(state).ensure_folder(prefix(path));
    }
    let mut batch = Vec::with_capacity(512);
    let flush = |batch: &mut Vec<(String, bool)>| {
        let mut state = State::edit(state);
        for (path, dir) in batch.drain(..) {
            state.insert(&path, dir);
        }
    };
    walk(state, root, blocked, None, |path, dir| {
        batch.push((path, dir));
        if batch.len() == batch.capacity() {
            flush(&mut batch);
        }
    });
    flush(&mut batch);
}

fn walk(
    state: &Arc<RwLock<State>>,
    root: &Path,
    blocked: &Arc<Exclusions>,
    depth: Option<usize>,
    mut add: impl FnMut(String, bool),
) {
    if root.is_symlink() {
        return;
    }
    let blocked = blocked.clone();
    let walker = WalkBuilder::new(root)
        .max_depth(depth)
        .sort_by_file_name(|a, b| a.cmp(b))
        .require_git(false)
        .filter_entry(move |e| {
            !excluded(e.path())
                && !blocked.contains(e.path(), e.file_type().is_some_and(|t| t.is_dir()))
        })
        .build();
    for entry in walker {
        if Arc::strong_count(state) == 1 {
            return;
        }
        let entry = match entry {
            Ok(entry) => entry,
            Err(mut error) => {
                while let ignore::Error::WithDepth { err, .. } = error {
                    error = *err;
                }
                let retry = match error {
                    ignore::Error::WithPath { path, .. } if path.is_dir() => path,
                    ignore::Error::WithPath { path, .. } => {
                        path.parent().unwrap_or(root).to_owned()
                    }
                    _ => root.to_owned(),
                };
                let mut state = State::edit(state);
                state.errors += 1;
                state.incomplete.insert(retry);
                continue;
            }
        };
        let Some(kind) = entry.file_type() else {
            continue;
        };
        if entry.depth() == 0 || !(kind.is_file() || kind.is_dir()) {
            continue;
        }
        let dir = kind.is_dir();
        if let Ok(path) = entry.into_path().into_os_string().into_string() {
            add(path, dir);
        }
    }
}

fn refresh(
    state: &Arc<RwLock<State>>,
    roots: &[PathBuf],
    blocked: &Arc<Exclusions>,
    changed: BTreeSet<PathBuf>,
) {
    let mut matchers = WalkBuilder::from_iter(roots)
        .require_git(false)
        .build_matchers();
    let mut previous: Option<PathBuf> = None;
    for path in changed {
        if Arc::strong_count(state) == 1 {
            return;
        }
        if previous.as_ref().is_some_and(|p| path.starts_with(p)) && !roots.contains(&path) {
            continue;
        }
        if let Some(matcher) = matchers
            .iter_mut()
            .rev()
            .find(|m| path.starts_with(m.root()))
        {
            update(state, matcher, &path, blocked);
        }
        previous = Some(path);
    }
}

fn update(
    state: &Arc<RwLock<State>>,
    matcher: &mut IncrementalIgnore,
    path: &Path,
    blocked: &Arc<Exclusions>,
) {
    let root = matcher.root();
    let Ok(relative) = path.strip_prefix(root) else {
        return;
    };
    let Some(key) = path.to_str() else { return };
    State::edit(state).remove(key, path == root);
    let Ok(meta) = path.symlink_metadata() else {
        return;
    };
    let dir = meta.is_dir();
    if !(meta.is_file() || dir)
        || blocked.contains(path, dir)
        || matcher.matched(relative, dir).is_ignore()
    {
        return;
    }
    if path != matcher.root() {
        State::edit(state).insert(key, dir);
    }
    if dir {
        scan(state, path, blocked);
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_panicking_writer_cannot_break_search_or_status() {
        let index = FileIndex {
            state: Arc::default(),
            stop: mpsc::channel().0,
        };
        let _ = std::panic::catch_unwind(|| {
            let mut state = index.state.write().unwrap();
            state.insert("/partial", false);
            panic!("simulated index failure");
        });
        assert_eq!(index.status().errors, 1);
        assert_eq!(index.is_directory("/partial"), None);
        index.visit("", TICKET.load(Ordering::Relaxed), |_, _, _, _, _| panic!());
        State::failed(&index.state);
        assert!(!index.state.is_poisoned());
        assert!(!index.status().scanning);
        assert_eq!(index.status().count, 0);
        assert_eq!(index.status().errors, 1);
    }

    use super::*;
    use std::{fs, os::unix::fs::symlink};

    #[test]
    fn compact_entries_keep_utf8_boundaries_and_reject_oversized_names() {
        assert!(size_of::<Entry>() <= 24);
        let name = "İ資料".repeat(8191);
        let item = Entry::new(&name, false).unwrap();
        assert_eq!(item.name(), name);
        assert_eq!(item.lowercase(), name.to_lowercase());
        assert_eq!(item.lowercase_chars, u8::MAX);
        assert_eq!(Entry::new("İ字", false).unwrap().lowercase_chars, 3);
        assert!(Entry::new(&"a".repeat(65536), false).is_none());
    }

    #[test]
    fn skip_file_visit_only_when_all_app_hits_beat_the_best_folder() {
        let mut state = State::default();
        state.insert("/ab", true);
        let index = FileIndex {
            state: Arc::new(RwLock::new(state)),
            stop: mpsc::channel().0,
        };
        let mut catalog = crate::Catalog::default();
        catalog.apps.push(crate::App {
            title: "App".into(),
            path: "/App.app".into(),
            aliases: vec!["ab".into()],
        });
        catalog.usage.insert("/ab".into(), 100);
        let ticket = TICKET.load(Ordering::Relaxed);
        let hits = crate::search(&catalog, Some(&index), "ab", 0, 1, ticket);
        assert_eq!(hits[0].kind, "app");
        assert!(index.state.read().unwrap().order.get().is_none());

        // A large fuzzy gap can put an app below an exact match with a usage bonus.
        catalog.apps[0].aliases = vec![format!("a{}b", "x".repeat(1580))];
        let hits = crate::search(&catalog, Some(&index), "ab", 0, 1, ticket);
        assert_eq!(hits[0].kind, "folder");
        assert!(index.state.read().unwrap().order.get().is_some());
    }

    #[test]
    fn recent_bonus_survives_cutoff_across_siblings_and_nested_paths() {
        let mut state = State::default();
        for path in [
            "/project/a",
            "/project/a.txt",
            "/project/a/a.txt",
            "/project/a0.txt",
            "/project/ab",
            "/project/x/a.txt",
            "/项目/a.txt",
        ] {
            state.insert(path, path == "/project/a");
        }
        let index = FileIndex {
            state: Arc::new(RwLock::new(state)),
            stop: mpsc::channel().0,
        };
        let mut catalog = crate::Catalog::default();
        for (i, path) in [
            "/gone",
            "/project/a.txt",
            "/project/a/a.txt",
            "/project/a0.txt",
            "/project/ab",
            "/project/x/a.txt",
            "/项目/a.txt",
        ]
        .iter()
        .enumerate()
        {
            catalog.usage.insert((*path).into(), (i as i32 + 1) * 10);
        }
        for query in ["a.txt", "a txt", "/a.txt", "txt"] {
            let rows = crate::search(&catalog, Some(&index), query, 2, 1, 0);
            assert_eq!(rows[0].path, "/项目/a.txt");
        }
        assert_eq!(
            crate::search(&catalog, Some(&index), "a", 2, 1, 0)[0].path,
            "/project/a"
        );
    }

    #[test]
    fn recent_mask_collision_cannot_displace_a_later_literal_match() {
        let mut state = State::default();
        for path in ["/xab", "/yba", "/zzab"] {
            state.insert(path, false);
        }
        let index = FileIndex {
            state: Arc::new(RwLock::new(state)),
            stop: mpsc::channel().0,
        };
        let mut catalog = crate::Catalog::default();
        catalog.usage.insert("/yba".into(), 100);
        catalog.usage.insert("/zzab".into(), 80);
        let hits = crate::search(&catalog, Some(&index), "ab", 2, 1, 0);
        assert_eq!(hits[0].path, "/zzab");
    }

    #[test]
    fn canonical_path_matches_return_the_original_spelling() {
        let mut state = State::default();
        let paths = ["/ガイド/café.txt", "/カ\u{3099}イト\u{3099}/cafe\u{301}.md"];
        for path in paths {
            state.insert(path, false);
        }
        let index = FileIndex {
            state: Arc::new(RwLock::new(state)),
            stop: mpsc::channel().0,
        };
        for term in [
            "CAFÉ",
            "cafe\u{301}",
            "ガイド/café",
            "カ\u{3099}イト\u{3099}/cafe\u{301}",
        ] {
            let hits = crate::search(
                &crate::Catalog::default(),
                Some(&index),
                &crate::folded(term),
                2,
                10,
                0,
            );
            assert_eq!(hits.len(), 2);
            for path in paths {
                assert!(hits.iter().any(|hit| hit.path == path));
            }
        }
    }

    #[test]
    fn folded_paths_and_recent_files_keep_original_names_and_order() {
        let mut state = State::default();
        for path in [
            "/İ/目录",
            "/İ/目录/A.TXT",
            "/İ/目录/b.txt",
            "/Next/数据.pdf",
        ] {
            state.insert(path, path == "/İ/目录");
        }
        let index = FileIndex {
            state: Arc::new(RwLock::new(state)),
            stop: mpsc::channel().0,
        };
        let mut catalog = crate::Catalog::default();
        for path in ["/missing", "/İ/目录/b.txt", "/İ/目录/A.TXT", "/İ/目录"] {
            catalog.usage.insert(path.into(), 40);
        }
        let paths = |query: &str, limit| {
            crate::search(&catalog, Some(&index), query, 2, limit, 0)
                .into_iter()
                .map(|hit| hit.path)
                .collect::<Vec<_>>()
        };
        assert_eq!(paths("i\u{307}/目录/a", 10), ["/İ/目录/A.TXT"]);
        assert_eq!(paths("目录/\t b.txt", 10), ["/İ/目录/b.txt"]);
        assert_eq!(paths("next/数据", 10), ["/Next/数据.pdf"]);
        assert_eq!(paths("/数据", 10), ["/Next/数据.pdf"]);
        assert_eq!(paths("/目 /a.", 10), ["/İ/目录/A.TXT"]);
        assert_eq!(paths("/目录/ 录/b", 10), ["/İ/目录/b.txt"]);
        assert!(paths("/据", 10).is_empty());
        assert!(paths("/目 b.pdf", 10).is_empty());
        assert!(paths("目录/b.pdf", 10).is_empty());
        assert!(paths("目录 txt", 10).is_empty());
        assert!(paths("!", 10).is_empty());
        assert_eq!(paths("", 2), ["/İ/目录", "/İ/目录/A.TXT"]);
        assert_eq!(paths("", 10).len(), 3);
    }

    #[test]
    fn directory_groups_keep_path_order_across_edits_and_usage_ties() {
        let index = FileIndex {
            state: Arc::new(RwLock::new(State::default())),
            stop: mpsc::channel().0,
        };
        let paths = || {
            let mut paths = Vec::new();
            index.visit("", 0, |parent, name, _, _, _| {
                paths.push(format!("{parent}{name}"))
            });
            assert_eq!(index.status().count, paths.len());
            paths
        };
        let expected = [
            "/a", "/a.txt", "/a/b", "/a/b+", "/a/b/c", "/a/b0", "/a0", "/字",
        ];
        for path in expected.into_iter().rev() {
            index
                .state
                .write()
                .unwrap()
                .insert(path, matches!(path, "/a" | "/a/b"));
        }
        assert_eq!(paths(), expected);
        let mut catalog = crate::Catalog::default();
        catalog.usage.insert("/a/b0".into(), 100);
        assert_eq!(
            crate::search(&catalog, Some(&index), "b", 2, 1, 0)[0].path,
            "/a/b"
        );
        catalog.usage.insert("/a.txt".into(), 100);
        assert_eq!(
            crate::search(&catalog, Some(&index), "a", 2, 1, 0)[0].path,
            "/a"
        );
        index.state.write().unwrap().remove("/a/b", false);
        assert_eq!(paths(), ["/a", "/a.txt", "/a/b+", "/a/b0", "/a0", "/字"]);
        assert_eq!(
            crate::search(&catalog, Some(&index), "b", 2, 1, 0)[0].path,
            "/a/b0"
        );
        index.state.write().unwrap().insert("/a/b+", false);
        index.state.write().unwrap().insert("/a/İ", false);
        assert_eq!(
            paths(),
            ["/a", "/a.txt", "/a/b+", "/a/b0", "/a/İ", "/a0", "/字"]
        );
        index.state.write().unwrap().remove("/a", false);
        assert_eq!(paths(), ["/a.txt", "/a0", "/字"]);
        index.state.write().unwrap().remove("/", true);
        assert!(paths().is_empty());
    }

    fn wait_for(index: &FileIndex, wanted: &[(&str, bool)]) {
        let start = Instant::now();
        loop {
            let mut actual = Vec::new();
            index.visit("", 0, |_, _, name, dir, _| {
                actual.push((name.to_owned(), dir));
            });
            let got: Vec<_> = actual.iter().map(|(n, d)| (n.as_str(), *d)).collect();
            if got == wanted && !index.status().scanning {
                break;
            }
            assert!(
                start.elapsed() < Duration::from_secs(5),
                "{got:?} != {wanted:?}, {:?}",
                index.status()
            );
            thread::sleep(Duration::from_millis(20));
        }
    }

    #[test]
    fn explicit_library_events_use_the_nearest_scope() {
        let library = std::env::home_dir().unwrap().join("Library");
        let cloud = library.join("Mobile Documents");
        let roots = [PathBuf::from("/"), cloud.clone()];
        let blocked = Exclusions::new(vec![cloud.join("Private")], vec![]).unwrap();
        let mut event = Event::new(EventKind::Create(notify::event::CreateKind::File))
            .add_path(library.join("ignored"))
            .add_path(cloud.join("Private/secret"))
            .add_path(cloud.join("visible"));
        assert!(relevant(&mut event, &roots, &blocked));
        assert_eq!(event.paths, [cloud.join("visible")]);
    }

    #[test]
    fn explicitly_selected_build_directory_only_opens_that_scope() {
        let dir = std::env::temp_dir().join(format!("lumen-exception-{}", std::process::id()));
        let chosen = dir.join("build");
        let ignored = dir.join("dist");
        for path in [&chosen, &ignored] {
            fs::create_dir_all(path.join("target")).unwrap();
            fs::write(path.join("target/artifact"), []).unwrap();
            fs::write(path.join("readme"), []).unwrap();
        }
        let index = FileIndex::start(
            vec![dir.clone(), chosen.clone()],
            Exclusions::new(vec![], vec![]).unwrap(),
            None,
            false,
        );
        wait_for(&index, &[("readme", false)]);
        fs::write(chosen.join("later"), []).unwrap();
        wait_for(&index, &[("later", false), ("readme", false)]);
        drop(index);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn explicit_scope_below_an_ignored_parent_survives_rescans() {
        let dir = std::env::temp_dir().join(format!("lumen-nested-{}", std::process::id()));
        let base = dir.join("build");
        let nested = base.join("Mobile Documents");
        let private = nested.join("Private");
        fs::create_dir_all(private.join("Nested")).unwrap();
        for folder in [nested.join(".hidden"), nested.join("Skip.app")] {
            fs::create_dir(&folder).unwrap();
            fs::write(folder.join("secret"), []).unwrap();
        }
        fs::write(private.join("Nested/secret"), []).unwrap();
        fs::write(base.join("ignored"), []).unwrap();
        fs::write(nested.join("first"), []).unwrap();
        let index = FileIndex::start(
            vec![dir.clone(), nested.clone(), private.join("Nested")],
            Exclusions::new(vec![private.clone()], vec![]).unwrap(),
            None,
            false,
        );
        wait_for(&index, &[("first", false)]);
        fs::create_dir(nested.join("folder")).unwrap();
        fs::write(nested.join("folder/new"), []).unwrap();
        fs::write(private.join("Nested/extra"), []).unwrap();
        wait_for(
            &index,
            &[("first", false), ("folder", true), ("new", false)],
        );
        fs::write(dir.join(".ignore"), "*.tmp\n").unwrap();
        fs::write(dir.join("visible"), []).unwrap();
        let expected = [
            ("first", false),
            ("folder", true),
            ("new", false),
            ("visible", false),
        ];
        wait_for(&index, &expected);
        fs::rename(&base, dir.join("dist")).unwrap();
        wait_for(&index, &[("visible", false)]);
        fs::rename(dir.join("dist"), &base).unwrap();
        wait_for(&index, &expected);
        drop(index);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn switching_scopes_replaces_watches_and_respects_exclusions() {
        let dir = std::env::temp_dir().join(format!("lumen-scopes-{}", std::process::id()));
        let hidden = dir.join("A");
        let sibling = dir.join("AB");
        let future = dir.join("Future");
        fs::create_dir(&dir).unwrap();
        fs::create_dir(&hidden).unwrap();
        fs::create_dir(&sibling).unwrap();
        fs::write(hidden.join("private"), []).unwrap();
        let configure = |roots: &[&Path], excluded: &[&Path]| {
            let json = serde_json::json!({ "roots": roots, "excluded": excluded });
            let arg = std::ffi::CString::new(json.to_string()).unwrap();
            let directory = std::ffi::CString::new(dir.to_str().unwrap()).unwrap();
            unsafe { crate::lumen_start(arg.as_ptr(), directory.as_ptr(), false) }
        };
        let current = || crate::FILES.read().unwrap().clone().unwrap();
        assert!(configure(&[&hidden], &[]));
        wait_for(&current(), &[("private", false)]);
        let previous = Arc::downgrade(&current().state);
        assert!(!configure(&[&dir], &[Path::new("relative")]));
        assert_eq!(crate::lumen_status().count, 1);
        assert!(configure(
            &[&hidden, &dir, &dir, &sibling],
            &[&hidden, &future]
        ));
        let index = current();
        wait_for(&index, &[("ab", true)]);
        fs::create_dir(&future).unwrap();
        for folder in [&hidden, &sibling, &future] {
            fs::write(folder.join("new"), []).unwrap();
        }
        wait_for(&index, &[("ab", true), ("new", false)]);
        fs::rename(&sibling, hidden.join("moved")).unwrap();
        wait_for(&index, &[]);
        assert!(previous.upgrade().is_none());
        fs::write(dir.join(".ignore"), []).unwrap();
        fs::write(dir.join("visible"), []).unwrap();
        wait_for(&index, &[("visible", false)]);
        drop(index);
        assert!(configure(&[&hidden], &[&dir]));
        wait_for(&current(), &[]);
        assert!(configure(&[], &[]));
        assert!(!crate::lumen_status().scanning);
        assert!(crate::FILES.read().unwrap().is_none());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn inherited_ignore_changes_refresh_selected_children_only() {
        let dir = std::env::temp_dir().join(format!("lumen-parents-{}", std::process::id()));
        let project = dir.join("project");
        let rule = project.join(".gitignore");
        let a = project.join("a");
        let b = project.join("b");
        let other = dir.join("other");
        for folder in [&a, &b, &other] {
            fs::create_dir_all(folder).unwrap();
            fs::write(folder.join("old.tmp"), []).unwrap();
        }
        fs::create_dir_all(project.join(".git/info")).unwrap();
        fs::write(project.join("outside"), []).unwrap();
        let index = FileIndex::start(
            vec![a, b, other],
            Exclusions::new(vec![], vec![]).unwrap(),
            None,
            false,
        );
        let visible = [("old.tmp", false); 3];
        wait_for(&index, &visible);
        fs::write(&rule, "*.tmp\n").unwrap();
        wait_for(&index, &visible[..1]);
        let replacement = project.join("new");
        fs::write(&replacement, "/b/*.tmp\n").unwrap();
        fs::rename(replacement, &rule).unwrap();
        wait_for(&index, &visible[..2]);
        fs::remove_file(&rule).unwrap();
        wait_for(&index, &visible);
        assert_eq!(index.status().errors, 0);
        drop(index);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn local_ignore_files_reload_and_stay_relative() {
        let dir = std::env::temp_dir().join(format!("lumen-rules-{}", std::process::id()));
        let project = dir.join("project");
        fs::create_dir_all(project.join(".git/info")).unwrap();
        fs::write(dir.join("keep"), []).unwrap();
        fs::write(project.join("private"), []).unwrap();
        fs::write(project.join("keep"), []).unwrap();
        fs::write(project.join(".gitignore"), "/keep\n").unwrap();
        fs::write(project.join(".git/info/internal"), []).unwrap();
        let index = FileIndex::start(
            vec![dir.clone(), project.join(".git/info")],
            Exclusions::new(vec![], vec![]).unwrap(),
            None,
            false,
        );
        let visible = [("keep", false), ("project", true)];
        wait_for(
            &index,
            &[("keep", false), ("project", true), ("private", false)],
        );
        fs::write(project.join(".git/info/exclude"), "private\n").unwrap();
        wait_for(&index, &visible);
        fs::remove_file(project.join(".gitignore")).unwrap();
        wait_for(
            &index,
            &[("keep", false), ("project", true), ("keep", false)],
        );
        fs::write(project.join(".gitignore"), "keep\n*.secret\n").unwrap();
        wait_for(&index, &visible);
        fs::write(project.join("late.secret"), []).unwrap();
        fs::write(project.join("public"), []).unwrap();
        wait_for(
            &index,
            &[("keep", false), ("project", true), ("public", false)],
        );
        drop(index);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn exclusion_patterns_match_names_and_directory_paths() {
        assert!(Exclusions::new(vec![], vec!["broken[".into()]).is_none());
        let rules = Exclusions::new(
            vec![],
            vec![
                "**/.raycast*/worktrees/**".into(),
                "**/.local/share/opencode/worktree/**".into(),
                "**/Library/Application Support/**".into(),
                "**/Mobile Documents/**/Application Support/**".into(),
                "**/[Cc]aches/**".into(),
            ],
        )
        .unwrap();
        for path in [
            "/Users/me/.raycast/worktrees",
            "/Users/me/.raycast-beta/worktrees",
            "/Users/me/.local/share/opencode/worktree",
            "/Users/me/Library/Application Support",
            "/Mobile Documents/Project/Data/Application Support",
            "/data/caches",
            "/Caches",
        ] {
            assert!(rules.contains(Path::new(path), true), "{path}");
            assert!(!rules.contains(Path::new(path), false));
        }
        assert!(!rules.contains(Path::new("/data/Application Support"), true));
    }

    #[test]
    fn names_follow_ignore_rules_and_directory_moves() {
        let dir = std::env::temp_dir().join(format!("lumen-test-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        for folder in [
            "Notes",
            "node_modules",
            ".hidden",
            "Skip.app",
            "Mixed.App",
            "Ignored",
        ] {
            fs::create_dir(dir.join(folder)).unwrap();
            fs::write(dir.join(folder).join("文件.MD"), []).unwrap();
        }
        fs::write(dir.join(".gitignore"), "Ignored/\n*.log\n").unwrap();
        fs::write(dir.join(".ignore"), "*.tmp\n").unwrap();
        fs::write(dir.join("Notes/x.tmp"), []).unwrap();
        symlink(dir.join("Notes"), dir.join("Alias")).unwrap();
        let index = FileIndex::start(
            vec![dir.clone()],
            Exclusions::new(vec![], vec!["*.temp".into(), "**/temp/**".into()]).unwrap(),
            None,
            false,
        );
        wait_for(&index, &[("notes", true), ("文件.md", false)]);
        assert_eq!(index.status().count, 2);
        assert_eq!(index.status().errors, 0);
        assert_eq!(
            index.is_directory(dir.join("Notes").canonicalize().unwrap().to_str().unwrap()),
            Some(true)
        );
        let mut visited = 0;
        index.visit("", 1, |_, _, _, _, _| visited += 1);
        assert_eq!(visited, 0);
        let revision = index.status().revision;
        fs::rename(dir.join("Notes"), dir.join("New")).unwrap();
        wait_for(&index, &[("new", true), ("文件.md", false)]);
        assert!(index.status().revision > revision);
        fs::write(dir.join("New/a.log"), []).unwrap();
        fs::write(dir.join("New/b.temp"), []).unwrap();
        fs::create_dir(dir.join("New/temp")).unwrap();
        fs::write(dir.join("New/temp/hidden"), []).unwrap();
        fs::write(dir.join("New/B.txt"), []).unwrap();
        wait_for(
            &index,
            &[("new", true), ("b.txt", false), ("文件.md", false)],
        );
        fs::remove_dir_all(dir.join("New")).unwrap();
        wait_for(&index, &[]);
        drop(index);
        fs::remove_dir_all(dir).unwrap();
    }
}
