mod arithmetic;
mod files;
mod json;
mod resources;
mod scroll;
mod uninstall;
mod units;
mod wallpaper;
mod watermark;

use files::FileIndex;
use memchr::memmem::Finder;
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::cmp::Reverse;
use std::collections::{BTreeMap, BinaryHeap, HashMap, HashSet};
use std::ffi::{CStr, CString, c_char};
use std::path::{Component, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, PoisonError, RwLock};
use unicode_normalization::{IsNormalized, UnicodeNormalization, is_nfc_quick};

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
            *name = folded(name);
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

fn folded(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }
    // Swift's existing search records lowercase by scalar, including word-final Greek sigma.
    normalize(text.chars().flat_map(char::to_lowercase).collect())
}

fn is_canonical(text: &str) -> bool {
    text.is_ascii() || is_nfc_quick(text.chars()) == IsNormalized::Yes
}

fn normalize(text: String) -> String {
    if is_canonical(&text) {
        text
    } else {
        text.nfc().collect()
    }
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

fn fuzzy_file_score(name: &str, q_chars: &[char]) -> Option<i32> {
    let q_count = q_chars.len();
    if q_count < 2 {
        return None;
    }
    let first_q = q_chars[0];
    let is_sep = |c: char| matches!(c, ' ' | '-' | '_' | '.' | '/' | '(' | '[');
    let max_gaps = (q_count * 2).max(4) as i32;

    let mut prev_char: Option<char> = None;
    let mut best: Option<i32> = None;
    for (byte_idx, ch) in name.char_indices() {
        let boundary = prev_char.is_none_or(is_sep);
        prev_char = Some(ch);
        if !(boundary && ch == first_q) {
            continue;
        }
        let mut chars = name[byte_idx + ch.len_utf8()..].chars();
        let mut gaps = 0_i32;
        let mut ok = true;
        for &q in &q_chars[1..] {
            let Some(pos) = chars.position(|c| c == q) else {
                ok = false;
                break;
            };
            gaps += pos as i32;
            if gaps > max_gaps {
                ok = false;
                break;
            }
        }
        if ok {
            let score = 280 - 10 * gaps;
            best = Some(best.map_or(score, |b| b.max(score)));
        }
    }
    best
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
    // Strict kind priority when searching: Commands (Swift) > Apps > Folders > Files.
    const APP_TIER: i32 = 20_000;
    const FOLDER_TIER: i32 = 10_000;
    const FILE_TIER: i32 = 0;
    const EXACT_FILE_MATCH: i32 = 900;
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
                insert(&mut hits, APP_TIER + score, &app.title, &app.path, "app");
            }
        }
    }
    // Even an exact folder match with maximum usage cannot displace a tie.
    let apps_win = !query.is_empty()
        && hits.len() == limit
        && hits
            .peek()
            .is_some_and(|worst| worst.0.score >= FOLDER_TIER + EXACT_FILE_MATCH + MAX_USAGE);
    if scope != 1
        && !apps_win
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
            let allow_fuzzy_file =
                !query.is_empty() && !query.contains(char::is_whitespace) && !query.contains('/');
            let q_chars: Vec<char> = if allow_fuzzy_file {
                query.chars().collect()
            } else {
                Vec::new()
            };
            let mut recent_paths = catalog.usage.keys().map(String::as_str).peekable();
            let mut path = String::new();
            files.visit(query, ticket, |parent, title, name, directory, chars| {
                let mut check_terms = false;
                let tier = if query.is_empty() {
                    0
                } else if directory {
                    FOLDER_TIER
                } else {
                    FILE_TIER
                };
                let penalty = if query.is_empty() {
                    0
                } else {
                    chars.min(90) as i32 + ((parent.len() + title.len()) / 5).min(80) as i32
                };
                let mut score = if query.is_empty() {
                    if !directory {
                        return;
                    }
                    -((memchr::memchr_iter(b'/', parent.as_bytes()).count() * 100 + name.len())
                        as i32)
                } else {
                    let base = match name.strip_prefix(query) {
                        Some("") => EXACT_FILE_MATCH,
                        Some(rest) if rest.starts_with('.') => 760,
                        Some(_) => 625,
                        None => {
                            check_terms = true;
                            420
                        }
                    };
                    tier + base - penalty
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
                // Only scan for substrings/subsequence when a match could still enter the result list.
                if check_terms && !matches(name) {
                    if allow_fuzzy_file && let Some(fuzzy) = fuzzy_file_score(name, &q_chars) {
                        score = tier + fuzzy - penalty;
                    } else {
                        return;
                    }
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

// Existing encrypted records contain lowercase UTF-8 in either canonical form.
fn clip_text(bytes: &[u8]) -> Option<Cow<'_, str>> {
    let text = std::str::from_utf8(bytes).ok()?;
    Some(if is_canonical(text) {
        Cow::Borrowed(text)
    } else {
        Cow::Owned(text.nfc().collect())
    })
}

#[repr(C)]
struct ClipText {
    bytes: *mut u8,
    length: usize,
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_clip_text(bytes: *const u8, length: usize, lowercase: bool) -> ClipText {
    let empty = ClipText {
        bytes: std::ptr::null_mut(),
        length: 0,
    };
    if bytes.is_null() || length == 0 || length > isize::MAX as usize {
        return empty;
    }
    let data = unsafe { std::slice::from_raw_parts(bytes, length) };
    let Ok(text) = std::str::from_utf8(data) else {
        return empty;
    };
    let result = if lowercase {
        folded(text)
    } else {
        normalize(text.to_owned())
    };
    let bytes = result.into_bytes().into_boxed_slice();
    ClipText {
        length: bytes.len(),
        bytes: Box::into_raw(bytes).cast(),
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_clip_text_free(text: ClipText) {
    if !text.bytes.is_null() && text.length <= isize::MAX as usize {
        let slice = std::ptr::slice_from_raw_parts_mut(text.bytes, text.length);
        drop(unsafe { Box::from_raw(slice) });
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_clip_mask(bytes: *const u8, length: usize) -> ClipMask {
    // Long records saturate the filter. Skip hashing them and always do the full check.
    if bytes.is_null() || length > 4096 {
        return ClipMask([u64::MAX; 4]);
    }
    let Some(text) = clip_text(unsafe { std::slice::from_raw_parts(bytes, length) }) else {
        return ClipMask([u64::MAX; 4]);
    };
    let mut mask = ClipMask::default();
    mask.add(text.as_bytes());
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
    let query = folded(query);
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
    let Some(text) = clip_text(data) else {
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
    if input.is_empty() || input.len() > 512 {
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
    let query = folded(raw.trim());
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
    fn normalized_clip_bytes_are_length_delimited_and_owned() {
        unsafe {
            for input in ["A\0e\u{301}", "A\0é"] {
                for (lower, expected) in [(true, "a\0é"), (false, "A\0é")] {
                    let result = lumen_clip_text(input.as_ptr(), input.len(), lower);
                    assert_eq!(
                        std::slice::from_raw_parts(result.bytes, result.length),
                        expected.as_bytes()
                    );
                    lumen_clip_text_free(result);
                }
            }
            for bad in [
                lumen_clip_text(std::ptr::null(), 3, false),
                lumen_clip_text([255].as_ptr(), 1, true),
                lumen_clip_text([1].as_ptr(), usize::MAX, false),
            ] {
                assert!(bad.bytes.is_null() && bad.length == 0);
                lumen_clip_text_free(bad);
            }
        }
    }

    #[test]
    fn canonical_clipboard_candidates_match_in_either_direction() {
        for (nfc, nfd) in [
            ("café", "cafe\u{301}"),
            ("ガイド", "カ\u{3099}イト\u{3099}"),
            ("한글", "한글"),
        ] {
            for (name, term) in [(nfc, nfd), (nfd, nfc)] {
                let query = CString::new(term).unwrap();
                unsafe {
                    let query = lumen_clip_query(query.as_ptr());
                    let mask = lumen_clip_mask(name.as_ptr(), name.len());
                    assert!(lumen_clip_candidate(mask, query));
                    assert!(lumen_clip_matches(name.as_ptr(), name.len(), query));
                    lumen_clip_query_free(query);
                }
            }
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

    #[test]
    fn search_priority_orders_apps_folders_then_files_and_supports_fuzzy_files() {
        let tmp = std::env::temp_dir().join(format!("lumen-priority-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let folder = tmp.join("alpha-project");
        std::fs::create_dir_all(&folder).unwrap();
        let exact_file = tmp.join("alpha.txt");
        let fuzzy_file = tmp.join("screen_annotate_notes.md");
        std::fs::write(&exact_file, b"").unwrap();
        std::fs::write(&fuzzy_file, b"").unwrap();

        let blocked = files::Exclusions::new(vec![], vec![]).unwrap();
        let index = FileIndex::start(vec![tmp.clone()], blocked, None, true);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while index.status().scanning && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert!(!index.status().scanning);

        // Even when the file has an exact stem match + max usage, and the app only substring-matches,
        // strict priority puts App > Folder > File.
        let catalog = Catalog {
            apps: vec![App {
                title: "MyAlphaApp".into(),
                path: "/Applications/MyAlphaApp.app".into(),
                aliases: vec!["myalphaapp".into()],
            }],
            usage: BTreeMap::from([(exact_file.to_string_lossy().into_owned(), 100)]),
            favorites: vec![],
        };
        let ticket = TICKET.load(Ordering::Relaxed);
        let hits = search(&catalog, Some(&index), "alpha", 0, 10, ticket);
        let kinds: Vec<&str> = hits.iter().map(|h| h.kind).collect();
        assert_eq!(kinds, ["app", "folder", "file"]);

        // Single-word fuzzy subsequence matching on file names works from 2 letters,
        // trying every separator-bounded occurrence of the first query character.
        let fuzzy = |name: &str, query: &str| {
            let chars: Vec<char> = query.chars().collect();
            fuzzy_file_score(name, &chars)
        };
        assert!(fuzzy("screen_annotate_notes.md", "scra").is_some());
        assert!(fuzzy("sys_log_screen_annotate.md", "scra").is_some());
        assert!(fuzzy("my_report_readme.md", "rdm").is_some());
        assert!(fuzzy("readme.md", "rm").is_some());
        assert!(fuzzy("readme.md", "rdm").is_some());
        let fuzzy_hits = search(&catalog, Some(&index), "scra", 2, 10, ticket);
        assert_eq!(
            fuzzy_hits.first().map(|h| h.title.as_str()),
            Some("screen_annotate_notes.md")
        );

        // lumen_calculate FFI accepts full-width, Greek Π, and keyword-op constant expressions.
        for expr in ["Π%", "pi mod e", "ｌｎ（ｅ）", "e!"] {
            let c = CString::new(expr).unwrap();
            let ptr = unsafe { lumen_calculate(c.as_ptr()) };
            assert!(!ptr.is_null(), "lumen_calculate rejected {expr}");
            unsafe { lumen_free(ptr) };
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
