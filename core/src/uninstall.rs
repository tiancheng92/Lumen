use serde::{Deserialize, Serialize};
use std::collections::{BTreeSet, HashSet};
use std::ffi::{CString, c_char};
use std::fs::{self, Metadata};
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};

#[derive(Deserialize)]
struct Request {
    app: PathBuf,
    library: PathBuf,
    ids: Vec<String>,
    #[serde(default)]
    names: Vec<String>,
    measure: Option<bool>,
}

#[derive(Serialize)]
struct Candidate {
    path: PathBuf,
    size: Option<u64>,
    kind: &'static str,
    device: u64,
    inode: u64,
}

fn valid_id(id: &str) -> bool {
    let lower = id.to_ascii_lowercase();
    id.len() <= 255
        && id.contains('.')
        && !lower.starts_with("com.apple.")
        && lower != "com.apple"
        && lower != "local.lumen.launcher"
        && id.split('.').all(|label| {
            !label.is_empty()
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 255
        && !name.starts_with('.')
        && name.trim() == name
        && !name.contains(['/', '\\', ':'])
        && !name.contains(char::is_control)
}

// lstat all ancestors before resolving spelling. Darwin realpath returns the on-disk
// case even on case-insensitive APFS. Check device boundaries only below each root's
// parent: /Applications and /Users may themselves be firmlinks.
fn root(path: &Path) -> Option<Metadata> {
    if !path.is_absolute()
        || path.to_str()?.contains(char::is_control)
        || path.components().any(|c| c == Component::ParentDir)
    {
        return None;
    }
    let mut parent = PathBuf::from("/");
    for component in path.parent()?.components() {
        parent.push(component);
        if !fs::symlink_metadata(&parent).ok()?.is_dir() {
            return None;
        }
    }
    exact(path, fs::symlink_metadata(parent).ok()?.dev(), false)
}

fn exact(path: &Path, device: u64, file: bool) -> Option<Metadata> {
    let meta = fs::symlink_metadata(path).ok()?;
    let allowed = if file {
        meta.is_file() && meta.nlink() == 1
    } else {
        meta.is_dir()
    };
    (allowed
        && meta.dev() == device
        && fs::canonicalize(path).ok()?.as_os_str() == path.as_os_str())
    .then_some(meta)
}

// Logical regular-file bytes. Do not descend into links or other volumes. A partial
// result is unknown, not zero. Keep a set only for files that can occur more than once.
fn size(path: &Path, meta: &Metadata) -> Option<u64> {
    if meta.is_file() {
        return Some(meta.len());
    }
    let mut total = 0u64;
    let mut links = HashSet::new();
    let mut pending = vec![(path.to_owned(), meta.ino())];
    while let Some((dir, inode)) = pending.pop() {
        let current = fs::symlink_metadata(&dir).ok()?;
        if !current.is_dir() || current.dev() != meta.dev() || current.ino() != inode {
            return None;
        }
        for entry in fs::read_dir(&dir).ok()? {
            let entry = entry.ok()?;
            let child = entry.metadata().ok()?;
            if child.dev() != meta.dev() {
                return None;
            }
            if child.is_dir() {
                pending.push((entry.path(), child.ino()));
            } else if child.is_file() && (child.nlink() == 1 || links.insert(child.ino())) {
                total = total.checked_add(child.len())?;
            }
        }
    }
    Some(total)
}

fn scan(request: Request) -> Option<Vec<Candidate>> {
    let Request {
        app,
        library,
        ids,
        names,
        measure,
    } = request;
    if !app.extension()?.eq_ignore_ascii_case("app") || library.file_name()? != "Library" {
        return None;
    }
    let mut result = Vec::new();
    let mut push = |path: PathBuf, meta: Metadata, kind| {
        result.push(Candidate {
            size: if measure.unwrap_or(true) {
                size(&path, &meta)
            } else {
                None
            },
            device: meta.dev(),
            inode: meta.ino(),
            path,
            kind,
        });
    };
    let app_meta = root(&app)?;
    push(app, app_meta, "app");
    let Some(base) = root(&library) else {
        return Some(result);
    };
    let ids: BTreeSet<_> = ids.into_iter().filter(|id| valid_id(id)).collect();
    let names: BTreeSet<_> = names
        .into_iter()
        .filter(|name| valid_name(name) && !ids.contains(name))
        .collect();
    for (folder, suffix) in [
        ("Application Support", ""),
        ("Caches", ""),
        ("Logs", ""),
        ("Containers", ""),
        ("Application Scripts", ""),
        ("WebKit", ""),
        ("Saved Application State", ".savedState"),
        ("Preferences", ".plist"),
        ("HTTPStorages", ""),
        ("HTTPStorages", ".binarycookies"),
    ] {
        let parent = library.join(folder);
        if exact(&parent, base.dev(), false).is_none() {
            continue;
        }
        let file = matches!(suffix, ".plist" | ".binarycookies");
        for id in &ids {
            let path = parent.join(format!("{id}{suffix}"));
            if let Some(meta) = exact(&path, base.dev(), file) {
                push(path, meta, "id");
            }
        }
        if matches!(folder, "Application Support" | "Caches" | "Logs") {
            for name in &names {
                let path = parent.join(name);
                if let Some(meta) = exact(&path, base.dev(), false) {
                    push(path, meta, "name");
                }
            }
        }
    }
    Some(result)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_uninstall_scan(request: *const c_char) -> *mut c_char {
    if request.is_null() {
        return std::ptr::null_mut();
    }
    super::decode(request)
        .and_then(scan)
        .and_then(|rows| serde_json::to_vec(&rows).ok())
        .and_then(|json| CString::new(json).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};
    use std::ffi::CStr;
    use std::os::unix::fs::{PermissionsExt, symlink};
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Fixture(PathBuf);

    impl Fixture {
        fn new() -> Self {
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            let nonce = NEXT.fetch_add(1, Ordering::Relaxed);
            let base = std::env::temp_dir()
                .canonicalize()
                .unwrap()
                .join(format!("lumen-uninstall-{}-{nonce}", std::process::id()));
            fs::create_dir(&base).unwrap();
            let tree = Self(base);
            tree.dir("Apps/Example.app");
            tree.dir("Library");
            tree
        }

        fn dir(&self, relative: &str) -> PathBuf {
            let path = self.0.join(relative);
            fs::create_dir_all(&path).unwrap();
            path
        }

        fn request(&self) -> Value {
            json!({
                "app": self.0.join("Apps/Example.app"),
                "library": self.0.join("Library"),
                "ids": ["org.demo.app", "org.demo.app", "org.demo.app.ext"],
                "names": ["Demo Tool", "Demo Tool", "org.demo.app"]
            })
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).unwrap();
        }
    }

    fn run(request: &Value) -> Option<Vec<Value>> {
        let input = CString::new(request.to_string()).unwrap();
        let raw = unsafe { lumen_uninstall_scan(input.as_ptr()) };
        if raw.is_null() {
            return None;
        }
        let rows = serde_json::from_slice(unsafe { CStr::from_ptr(raw) }.to_bytes()).unwrap();
        unsafe { crate::lumen_free(raw) };
        Some(rows)
    }

    #[test]
    fn exact_candidates_sizes_and_revalidation() {
        let tree = Fixture::new();
        let contents = tree.dir("Apps/Example.app/Contents");
        fs::write(contents.join("one"), [1; 19]).unwrap();
        fs::hard_link(contents.join("one"), contents.join("two")).unwrap();
        let outside = tree.dir("Other");
        fs::write(outside.join("large"), [1; 256]).unwrap();
        symlink(&outside, contents.join("alias")).unwrap();
        symlink(&contents, contents.join("cycle")).unwrap();
        for relative in [
            "Application Support/org.demo.app",
            "Caches/Demo Tool",
            "Logs/Demo Tool",
            "WebKit/org.demo.app.ext",
            "Containers/org.demo.app",
            "Application Scripts/org.demo.app",
            "Saved Application State/org.demo.app.savedState",
            "HTTPStorages/org.demo.app",
        ] {
            tree.dir(&format!("Library/{relative}"));
        }
        let prefs = tree.dir("Library/Preferences").join("org.demo.app.plist");
        fs::write(&prefs, [1; 33]).unwrap();
        fs::write(
            tree.0
                .join("Library/HTTPStorages/org.demo.app.binarycookies"),
            [1; 2],
        )
        .unwrap();
        let mut request = tree.request();
        let mut rows = run(&request).unwrap();
        assert_eq!(rows.len(), 11);
        assert_eq!(rows[0]["kind"], "app");
        assert_eq!(rows[0]["size"], 19);
        assert_eq!(rows.iter().filter(|r| r["kind"] == "name").count(), 2);
        assert_eq!(rows.iter().filter(|r| r["kind"] == "id").count(), 8);
        assert!(
            rows.iter()
                .any(|r| r["path"] == json!(prefs) && r["size"] == 33)
        );
        for row in &mut rows {
            let meta = fs::symlink_metadata(row["path"].as_str().unwrap()).unwrap();
            assert_eq!(row["device"], meta.dev());
            assert_eq!(row["inode"], meta.ino());
            row["size"] = Value::Null;
        }
        request["measure"] = json!(false);
        assert_eq!(run(&request).unwrap(), rows);
    }

    #[test]
    fn rejects_non_app_traversal_and_symlink_ancestors() {
        let tree = Fixture::new();
        let apps = tree.0.join("Apps");
        symlink(&apps, tree.0.join("alias")).unwrap();
        symlink(apps.join("Example.app"), apps.join("Alias.app")).unwrap();
        fs::write(apps.join("File.app"), []).unwrap();
        for name in [
            "Apps",
            "Apps/Missing.app",
            "Apps/File.app",
            "Apps/Alias.app",
            "alias/Example.app",
            "Apps/example.app",
            "apps/Example.app",
            "Apps/../Apps/Example.app",
        ] {
            let mut request = tree.request();
            request["app"] = json!(tree.0.join(name));
            assert!(run(&request).is_none(), "{name}");
        }
        assert!(unsafe { lumen_uninstall_scan(std::ptr::null()) }.is_null());
        assert!(run(&json!({})).is_none());
    }

    #[test]
    fn ignores_unsafe_unrelated_and_wrong_type_matches() {
        let tree = Fixture::new();
        let other = tree.dir("Other/org.demo.app");
        symlink(other.parent().unwrap(), tree.0.join("Library/Caches")).unwrap();
        let containers = tree.dir("Library/Containers");
        symlink(&other, containers.join("org.demo.app")).unwrap();
        let prefs = tree.dir("Library/Preferences");
        fs::write(prefs.join("org.demo.app.plist"), [0; 12]).unwrap();
        fs::hard_link(prefs.join("org.demo.app.plist"), other.join("copy")).unwrap();
        fs::write(containers.join("org.demo.app.ext"), []).unwrap();
        for relative in [
            "Group Containers/org.demo.app",
            "LaunchAgents/org.demo.app",
            "Logs/org.demo.app.debug",
            "Logs/Org.demo.app",
            "Logs/org.demo",
            "Logs/Demo tool",
            "WebKit/Demo Tool",
            "Preferences/org.demo.app.ext.plist",
            "Logs/.hidden",
            "Logs/org..wrong",
            "Logs/com.apple.foo",
            "Logs/inner/org.demo.app",
            "Logs/invalid:id",
        ] {
            tree.dir(&format!("Library/{relative}"));
        }
        let mut request = tree.request();
        request["names"] = json!(["..", "Demo Tool", ".hidden", "inner/org.demo.app", other]);
        request["ids"] = json!([
            "org.demo.app",
            "org.demo.app.ext",
            "org..wrong",
            "com.apple.foo",
            "invalid:id",
            "../../Other/org.demo.app"
        ]);
        assert_eq!(run(&request).unwrap().len(), 1);
        assert!(
            exact(
                &containers,
                fs::metadata(&containers).unwrap().dev() + 1,
                false
            )
            .is_none()
        );
    }

    #[test]
    fn revalidation_detects_replacement_and_skips_linked_library() {
        let tree = Fixture::new();
        let previous = tree.dir("Library/Containers/org.demo.app");
        let mut request = tree.request();
        let before = run(&request).unwrap();
        fs::rename(&previous, tree.0.join("renamed")).unwrap();
        fs::create_dir(&previous).unwrap();
        request["measure"] = json!(false);
        let after = run(&request).unwrap();
        assert_eq!(before[1]["path"], after[1]["path"]);
        assert_ne!(before[1]["inode"], after[1]["inode"]);
        assert!(after[1]["size"].is_null());

        let library = tree.0.join("Library");
        let moved = tree.0.join("moved");
        fs::rename(&library, &moved).unwrap();
        symlink(&moved, &library).unwrap();
        assert_eq!(run(&request).unwrap().len(), 1);
    }

    #[test]
    fn unreadable_subtree_keeps_candidate_without_partial_size() {
        let tree = Fixture::new();
        let blocked = tree.dir("Library/Containers/org.demo.app/Data");
        fs::write(blocked.parent().unwrap().join("small"), [0; 4]).unwrap();
        fs::set_permissions(&blocked, fs::Permissions::from_mode(0o000)).unwrap();
        let denied = fs::read_dir(&blocked).is_err();
        let rows = run(&tree.request()).unwrap();
        fs::set_permissions(&blocked, fs::Permissions::from_mode(0o700)).unwrap();
        assert_eq!(rows.len(), 2);
        if denied {
            assert_eq!(rows[1]["size"], Value::Null);
        }
    }
}
