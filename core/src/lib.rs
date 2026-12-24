mod arithmetic;
mod files;
mod json;
mod scroll;
mod uninstall;
mod units;
mod watermark;

use files::FileIndex;
use memchr::memmem::Finder;
use serde::{Deserialize, Serialize};
use std::cmp::Reverse;
use std::collections::{BTreeMap, BinaryHeap, HashMap, HashSet};
use std::ffi::{CStr, CString, c_char};
use std::path::{Component, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, PoisonError, RwLock};

// These two locks only swap complete immutable handles. A failed swap leaves a valid handle.
static FILES: RwLock<Option<Arc<FileIndex>>> = RwLock::new(None);
static CATALOG: LazyLock<RwLock<Arc<Catalog>>> = LazyLock::new(Default::default);
static TICKET: AtomicU64 = AtomicU64::new(0);

#[derive(Deserialize)]
struct Scopes {
    roots: Vec<PathBuf>,
    excluded: Vec<PathBuf>,
    #[serde(default)]
    patterns: Vec<String>,
}

#[derive(Deserialize)]
struct App {
    title: String,
    path: String,
    aliases: Vec<String>,
}

#[derive(Default, Deserialize)]
struct Catalog {
    apps: Vec<App>,
    usage: BTreeMap<String, i32>,
    #[serde(default)]
    favorites: Vec<String>,
}

#[derive(Serialize, Eq, PartialEq, Ord, PartialOrd)]
struct Hit {
    score: i32,
    title: String,
    path: String,
    kind: &'static str,
}

#[repr(C)]
#[derive(Debug, Default)]
struct Status {
    count: usize,
    errors: usize,
    revision: usize,
    scanning: bool,
}

// Swift lends each non-null, NUL-terminated buffer for the duration of the call.
unsafe fn input<'a>(raw: *const c_char) -> Option<&'a str> {
    if raw.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(raw) }.to_str().ok()
}

unsafe fn decode<T: serde::de::DeserializeOwned>(json: *const c_char) -> Option<T> {
    serde_json::from_str(unsafe { input(json) }?).ok()
}

fn output(value: impl Into<Vec<u8>>) -> *mut c_char {
    CString::new(value).map_or(std::ptr::null_mut(), CString::into_raw)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_start(
    json: *const c_char,
    directory: *const c_char,
    rebuild: bool,
) -> bool {
    let Some(Scopes {
        roots,
        excluded,
        patterns,
    }) = (unsafe { decode(json) })
    else {
        return false;
    };
    let Some(directory) = (unsafe { input(directory) }) else {
        return false;
    };
    let directory = PathBuf::from(directory);
    if roots
        .iter()
        .chain(&excluded)
        .chain([&directory])
        .any(|path| {
            !path.is_absolute()
                || path.as_os_str().as_encoded_bytes().contains(&0)
                || path.components().any(|c| c == Component::ParentDir)
        })
    {
        return false;
    }
    let Some(blocked) = files::Exclusions::new(excluded, patterns) else {
        return false;
    };
    let cache = directory.join(".file-index");
    let mut active = FILES.write().unwrap_or_else(PoisonError::into_inner);
    *active = if roots.is_empty() {
        let _ = std::fs::remove_file(cache);
        None
    } else {
        Some(Arc::new(FileIndex::start(
            roots,
            blocked,
            Some(cache),
            rebuild,
        )))
    };
    true
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_catalog(json: *const c_char) -> bool {
    let Some(mut catalog) = (unsafe { decode::<Catalog>(json) }) else {
        return false;
    };
    for app in &mut catalog.apps {
        app.aliases.push(app.title.clone());
        for name in &mut app.aliases {
            *name = name.to_lowercase();
        }
    }
    *CATALOG.write().unwrap_or_else(PoisonError::into_inner) = Arc::new(catalog);
    true
}

#[unsafe(no_mangle)]
extern "C" fn lumen_status() -> Status {
    FILES
        .read()
        .unwrap_or_else(PoisonError::into_inner)
        .as_deref()
        .map_or_else(Status::default, FileIndex::status)
}

#[unsafe(no_mangle)]
extern "C" fn lumen_request(ticket: u64) {
    TICKET.store(ticket, Ordering::Relaxed);
}

fn app_score(name: &str, query: &str) -> Option<i32> {
    let length = name.chars().count().min(60) as i32;
    if name == query {
        return Some(1000);
    }
    if name.starts_with(query) {
        return Some(840 - length);
    }
    if name.contains(query) {
        return Some(700 - length);
    }
    let mut chars = name.chars();
    let mut gaps = 0;
    for ch in query.chars().filter(|ch| !ch.is_whitespace()) {
        gaps += chars.position(|c| c == ch)? as i32;
    }
    Some(480 - 6 * gaps - length)
}

fn file_matcher(query: &str) -> impl Fn(&str) -> bool + '_ {
    let mut terms = query.split_whitespace();
    let first = Finder::new(terms.next().unwrap_or_default());
    move |name| {
        first.find(name.as_bytes()).is_some() && terms.clone().all(|term| name.contains(term))
    }
}

fn search(
    catalog: &Catalog,
    files: Option<&FileIndex>,
    query: &str,
    scope: u8,
    limit: usize,
    ticket: u64,
) -> Vec<Hit> {
    const MAX_USAGE: i32 = 100;
    let usage = |path: &str| {
        catalog
            .usage
            .get(path)
            .copied()
            .unwrap_or(0)
            .clamp(0, MAX_USAGE)
    };
    let mut hits = BinaryHeap::<Reverse<Hit>>::with_capacity(limit);
    let insert =
        |hits: &mut BinaryHeap<Reverse<Hit>>, score: i32, title: &str, path: &str, kind| {
            let score = score + usage(path);
            if hits.len() == limit {
                if hits.peek().is_none_or(|worst| score <= worst.0.score) {
                    return;
                }
                hits.pop();
            }
            hits.push(Reverse(Hit {
                score,
                title: title.into(),
                path: path.into(),
                kind,
            }));
        };
    let mut rows = Vec::new();
    if scope != 2 {
        if query.is_empty() {
            rows.reserve(catalog.apps.len());
        }
        for (position, app) in catalog.apps.iter().enumerate() {
            if query.is_empty() {
                // Browsing must include every app, even when recent files fill the result limit.
                rows.push(Hit {
                    score: 30 - position.min(30) as i32 + usage(&app.path),
                    title: app.title.clone(),
                    path: app.path.clone(),
                    kind: "app",
                });
            } else if let Some(score) = app
                .aliases
                .iter()
                .filter_map(|name| app_score(name, query))
                .max()
            {
                insert(&mut hits, score, &app.title, &app.path, "app");
            }
        }
    }
    if scope != 1
        && let Some(files) = files
    {
        let mut recent = 0;
        if query.is_empty() {
            // Preserve the path order of equally ranked recent files at the result limit.
            for path in catalog.usage.keys() {
                if let Some(directory) = files.is_directory(path) {
                    recent += 1;
                    insert(
                        &mut hits,
                        0,
                        path.rsplit('/').next().unwrap_or(path),
                        path,
                        if directory { "folder" } else { "file" },
                    );
                }
            }
        }
        if !query.is_empty() || (scope == 2 && recent < limit) {
            let matches = file_matcher(query);
            let mut recent_paths = catalog.usage.keys().map(String::as_str).peekable();
            let mut path = String::new();
            files.visit(query, ticket, |parent, title, name, directory, chars| {
                let mut check_terms = false;
                let score = if query.is_empty() {
                    if !directory {
                        return;
                    }
                    -((memchr::memchr_iter(b'/', parent.as_bytes()).count() * 100 + name.len())
                        as i32)
                } else {
                    let score = match name.strip_prefix(query) {
                        Some("") => 900,
                        Some(rest) if rest.starts_with('.') => 760,
                        Some(_) => 625,
                        None => {
                            check_terms = true;
                            420
                        }
                    };
                    score - chars.min(90) as i32 - ((parent.len() + title.len()) / 5).min(80) as i32
                };
                if hits.len() == limit
                    && let Some(worst) = hits.peek()
                    && score <= worst.0.score
                {
                    if query.is_empty() || score + MAX_USAGE <= worst.0.score {
                        return;
                    }
                    // Both streams follow full path order. Check bonus eligibility without
                    // joining and hashing every match of a common prefix.
                    loop {
                        let Some(&next) = recent_paths.peek() else {
                            return;
                        };
                        let order = match next.strip_prefix(parent) {
                            Some(name) => name.cmp(title),
                            None => next.cmp(parent),
                        };
                        if order.is_gt() {
                            return;
                        }
                        recent_paths.next();
                        if order.is_eq() {
                            break;
                        }
                    }
                }
                // Only scan for substrings when a match could still enter the result list.
                if check_terms && !matches(name) {
                    return;
                }
                path.clear();
                path.push_str(parent);
                path.push_str(title);
                if !query.is_empty() || !catalog.usage.contains_key(&path) {
                    insert(
                        &mut hits,
                        score,
                        title,
                        &path,
                        if directory { "folder" } else { "file" },
                    );
                }
            });
        }
    }
    let ranked = hits.into_sorted_vec().into_iter().map(|Reverse(hit)| hit);
    if rows.is_empty() {
        return ranked.collect();
    }
    rows.extend(ranked);
    if catalog.favorites.is_empty() {
        rows.sort_by_key(|hit| Reverse(hit.score));
    } else {
        // Only the unfiltered app list reaches here. Reorder existing hits, never
        // synthesize a result for a favorite whose application is no longer installed.
        let mut order = HashMap::new();
        for (rank, path) in catalog.favorites.iter().enumerate() {
            order.entry(path).or_insert(rank);
        }
        rows.sort_by_cached_key(|hit| {
            let rank = match hit.kind {
                "app" => order.get(&hit.path).copied(),
                _ => None,
            };
            (rank.unwrap_or(usize::MAX), Reverse(hit.score))
        });
        rows.dedup_by(|a, b| a.kind == "app" && b.kind == "app" && a.path == b.path);
    }
    rows
}

// This in-memory filter can only reject records. Confirm every candidate against the original text.
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct ClipMask([u64; 4]);

impl ClipMask {
    fn add(&mut self, bytes: &[u8]) {
        for triple in bytes.windows(3) {
            let word = u32::from_le_bytes([triple[0], triple[1], triple[2], 0]);
            let bit = (word.wrapping_mul(0x9e3779b1) >> 24) as usize;
            self.0[bit / 64] |= 1 << (bit % 64);
        }
    }
}

struct ClipQuery {
    terms: Vec<Box<str>>,
    required: ClipMask,
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_clip_mask(bytes: *const u8, length: usize) -> ClipMask {
    // Long records saturate the filter. Skip hashing them and always do the full check.
    if bytes.is_null() || length > 4096 {
        return ClipMask([u64::MAX; 4]);
    }
    let mut mask = ClipMask::default();
    mask.add(unsafe { std::slice::from_raw_parts(bytes, length) });
    mask
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_clip_candidate(mask: ClipMask, query: *const ClipQuery) -> bool {
    let Some(query) = (unsafe { query.as_ref() }) else {
        return false;
    };
    mask.0
        .iter()
        .zip(query.required.0)
        .all(|(have, need)| have & need == need)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_clip_query(raw: *const c_char) -> *mut ClipQuery {
    let Some(query) = (unsafe { input(raw) }) else {
        return std::ptr::null_mut();
    };
    // Swift lends the input only for this call. Keep one copy of each word for the entire scan.
    let mut seen = HashSet::new();
    let mut terms: Vec<Box<str>> = query
        .split_whitespace()
        .filter(|word| seen.insert(*word))
        .map(Box::from)
        .collect();
    terms.sort_unstable_by_key(|word| Reverse(word.len()));
    let mut required = ClipMask::default();
    for term in &terms {
        required.add(term.as_bytes());
    }
    Box::into_raw(Box::new(ClipQuery { terms, required }))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_clip_query_free(query: *mut ClipQuery) {
    if !query.is_null() {
        drop(unsafe { Box::from_raw(query) });
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_clip_matches(
    bytes: *const u8,
    length: usize,
    query: *const ClipQuery,
) -> bool {
    if bytes.is_null() || length > isize::MAX as usize || query.is_null() {
        return false;
    }
    // The caller lends one lowercased UTF-8 search record for this call.
    let data = unsafe { std::slice::from_raw_parts(bytes, length) };
    let Ok(text) = std::str::from_utf8(data) else {
        return false;
    };
    let ClipQuery { terms, .. } = unsafe { &*query };
    terms.iter().all(|word| text.contains(word.as_ref()))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_calculate(raw: *const c_char) -> *mut c_char {
    use serde_json::json;
    use units::Conversion;

    let Some(input) = (unsafe { input(raw) }) else {
        return std::ptr::null_mut();
    };
    let input = input.trim();
    if input.len() > 512 || !input.contains(char::is_numeric) {
        return std::ptr::null_mut();
    }
    let result = if let Some(answer) = arithmetic::evaluate(input) {
        match answer {
            Ok(value) => json!({"arithmetic": {"value": value}}),
            Err(message) => json!({"failure": {"message": message}}),
        }
    } else {
        match units::convert(input) {
            Some(Conversion::Unit {
                amount,
                from,
                value,
                unit,
            }) => {
                json!({"unit": {"amount": amount, "from": from, "value": value, "unit": unit}})
            }
            Some(Conversion::Currency { amount, from, to }) => {
                json!({"currency": {"amount": amount, "from": from, "to": to}})
            }
            None => return std::ptr::null_mut(),
        }
    };
    output(result.to_string())
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_search(
    raw: *const c_char,
    scope: u8,
    limit: usize,
    ticket: u64,
) -> *mut c_char {
    if TICKET.load(Ordering::Relaxed) != ticket {
        return std::ptr::null_mut();
    }
    let Some(raw) = (unsafe { input(raw) }) else {
        return std::ptr::null_mut();
    };
    let query = raw.trim().to_lowercase();
    let catalog = Arc::clone(&CATALOG.read().unwrap_or_else(PoisonError::into_inner));
    let files = FILES.read().unwrap_or_else(PoisonError::into_inner).clone();
    let results = search(
        &catalog,
        files.as_deref(),
        &query,
        scope,
        limit.clamp(1, 100),
        ticket,
    );
    if TICKET.load(Ordering::Relaxed) != ticket {
        return std::ptr::null_mut();
    }
    if let Some(previous) = files
        && FILES
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .as_ref()
            .is_none_or(|current| !Arc::ptr_eq(&previous, current))
    {
        return std::ptr::null_mut();
    }
    serde_json::to_vec(&results).map_or(std::ptr::null_mut(), output)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_free(result: *mut c_char) {
    if !result.is_null() {
        drop(unsafe { CString::from_raw(result) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_rejects_bad_strings_without_replacing_the_index() {
        let bad = c"\xff".as_ptr();
        let scope = c"{\"roots\":[],\"excluded\":[]}".as_ptr();
        for value in [std::ptr::null(), bad] {
            unsafe {
                assert!(!lumen_start(value, c"/".as_ptr(), false));
                assert!(!lumen_start(scope, value, false));
                assert!(!lumen_catalog(value));
                assert!(lumen_search(value, 0, 5, TICKET.load(Ordering::Relaxed)).is_null());
                assert!(lumen_calculate(value).is_null());
                assert!(lumen_clip_query(value).is_null());
            }
        }
        assert!(output(b"bad\0string".to_vec()).is_null());
    }

    #[test]
    fn clipboard_terms_can_span_source_and_contents() {
        let text = "safari 链接 hello\0世界";
        unsafe {
            let query = lumen_clip_query(CString::new("safari　世界 hello 世界").unwrap().as_ptr());
            assert!(!query.is_null());
            assert_eq!((*query).terms.len(), 3);
            assert!(lumen_clip_matches(text.as_ptr(), text.len(), query));
            assert!(!lumen_clip_matches(text.as_ptr(), 3, query));
            assert!(!lumen_clip_matches([0xff].as_ptr(), 1, query));
            lumen_clip_query_free(query);
            let absent = lumen_clip_query(c"safari 笔记".as_ptr());
            assert!(!lumen_clip_matches(text.as_ptr(), text.len(), absent));
            lumen_clip_query_free(absent);
            assert!(lumen_clip_query(c"\xff".as_ptr()).is_null());
        }
    }

    #[test]
    fn negative_filter_never_discards_literal_matches() {
        let text = "ab safari 中文链接 hello\0世界 😃";
        unsafe {
            let mask = lumen_clip_mask(text.as_ptr(), text.len());
            for term in [
                "a",
                "ab",
                "世界 safari",
                "链接　文",
                "😃",
                "hello",
                "中文链",
            ] {
                let query = lumen_clip_query(CString::new(term).unwrap().as_ptr());
                assert!(lumen_clip_candidate(mask, query));
                assert!(lumen_clip_matches(text.as_ptr(), text.len(), query));
                lumen_clip_query_free(query);
            }
            let query = lumen_clip_query(c"unrelated".as_ptr());
            assert!(!lumen_clip_candidate(mask, query));
            assert!(lumen_clip_candidate(
                lumen_clip_mask(std::ptr::null(), usize::MAX),
                query
            ));
            assert!(!lumen_clip_candidate(mask, std::ptr::null()));
            lumen_clip_query_free(query);
        }
    }

    #[test]
    fn application_ranking() {
        assert!(app_score("code", "code") > app_score("codex", "code"));
        assert!(app_score("codex", "code") > app_score("xcode", "code"));
        assert!(app_score("google chrome", "gc").is_some());
        assert!(app_score("messages", "msg").is_some());
        assert!(app_score("微信", "微").is_some());
        assert_eq!(app_score("mail", "lm"), None);
    }

    #[test]
    fn filenames_match_all_terms_literally() {
        assert!(file_matcher("预算 pdf")("预算 [2].pdf"));
        assert!(file_matcher("[2]")("预算 [2].pdf"));
        assert!(!file_matcher("report pdf")("report.txt"));
    }

    #[test]
    fn browsing_includes_the_whole_app_catalog() {
        let catalog = Catalog {
            apps: (0..135)
                .map(|n| App {
                    title: format!("App {n}"),
                    path: format!("/{n}.app"),
                    aliases: vec![format!("app {n}")],
                })
                .collect(),
            usage: BTreeMap::from([("/134.app".into(), 80)]),
            favorites: vec![],
        };
        for scope in [0, 1] {
            let rows = search(&catalog, None, "", scope, 40, 0);
            assert_eq!(rows.len(), 135);
            assert_eq!(rows[0].path, "/134.app");
            assert_eq!(rows.last().unwrap().path, "/133.app");
            assert_eq!(search(&catalog, None, "app", scope, 40, 0).len(), 40);
        }
        assert!(search(&catalog, None, "", 2, 40, 0).is_empty());
    }

    #[test]
    fn favorites_only_reorder_apps_when_browsing() {
        let mut catalog: Catalog = serde_json::from_str(
            r#"{"apps":[
                {"title":"A","path":"/A.app","aliases":["app-a"]},
                {"title":"B","path":"/B.app","aliases":["app-b"]},
                {"title":"C","path":"/C.app","aliases":["app-c"]},
                {"title":"D","path":"/D.app","aliases":["app-d"]}
            ],"usage":{"/B.app":100,"/C.app":75}}"#,
        )
        .unwrap();
        assert!(catalog.favorites.is_empty());
        let paths = |catalog: &Catalog, query, scope| {
            search(catalog, None, query, scope, 2, 0)
                .into_iter()
                .map(|hit| hit.path)
                .collect::<Vec<_>>()
        };
        let typed = paths(&catalog, "app", 0);
        catalog.favorites = ["/D.app", "/gone.app", "/C.app", "/D.app"]
            .map(String::from)
            .to_vec();
        for scope in [0, 1] {
            assert_eq!(
                paths(&catalog, "", scope),
                ["/D.app", "/C.app", "/B.app", "/A.app"]
            );
            assert_eq!(paths(&catalog, "app", scope), typed);
        }
        assert!(paths(&catalog, "", 2).is_empty());
    }

    #[test]
    fn scope_limit_and_usage() {
        let catalog = Catalog {
            apps: ["ab", "abc", "abcd"]
                .into_iter()
                .map(|s| App {
                    path: s.into(),
                    title: s.into(),
                    aliases: vec![s.into()],
                })
                .collect(),
            usage: BTreeMap::from([("abcd".into(), 80)]),
            favorites: vec![],
        };
        let hits = search(&catalog, None, "ab", 0, 2, 0);
        assert_eq!(
            hits.iter().map(|h| h.title.as_str()).collect::<Vec<_>>(),
            ["ab", "abcd"]
        );
        assert!(search(&catalog, None, "a", 2, 2, 0).is_empty());
    }
}
