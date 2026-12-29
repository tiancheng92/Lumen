//! PKG entries use offsets from the end of the index. MPAK offsets are absolute.
use crate::{LZFSE, MPAK_MAGIC};
use std::collections::HashMap;
use std::ffi::{CStr, CString, OsStr, c_char};
use std::fs::{File, OpenOptions};
use std::io::{BufReader, Read};
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::ptr;
use std::sync::{
    Arc, LazyLock, Mutex, OnceLock, Weak,
    atomic::{AtomicU64, Ordering},
};

#[link(name = "compression")]
unsafe extern "C" {
    fn compression_decode_buffer(
        dst: *mut u8,
        capacity: usize,
        src: *const u8,
        size: usize,
        scratch: *mut u8,
        algorithm: u32,
    ) -> usize;
}

enum Bytes {
    Disk(File),
    Owned(Vec<u8>),
    Mapped {
        address: ptr::NonNull<u8>,
        size: usize,
    },
}

// Mappings are read-only and immutable. The last Arc releases the mapping.
unsafe impl Send for Bytes {}
unsafe impl Sync for Bytes {}

impl Bytes {
    fn map(file: &File, size: usize, preload: bool) -> Option<Self> {
        if size == 0 || size > isize::MAX as usize {
            return None;
        }
        // Only immutable launcher snapshots and signed assets are mapped, never live workshop files.
        let address = unsafe {
            libc::mmap(
                ptr::null_mut(),
                size,
                libc::PROT_READ,
                libc::MAP_PRIVATE,
                file.as_raw_fd(),
                0,
            )
        };
        if address == libc::MAP_FAILED {
            return None;
        }
        if address.is_null() {
            unsafe {
                libc::munmap(address, size);
            }
            return None;
        }
        if preload {
            unsafe {
                libc::madvise(address, size, libc::MADV_WILLNEED);
            }
            let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
            if page > 0 {
                for offset in (0..size).step_by(page as usize) {
                    unsafe {
                        ptr::read_volatile(address.cast::<u8>().add(offset));
                    }
                }
            }
        }
        Some(Self::Mapped {
            address: ptr::NonNull::new(address.cast())?,
            size,
        })
    }

    fn data(&self) -> &[u8] {
        match self {
            Self::Mapped { address, size } => unsafe {
                std::slice::from_raw_parts(address.as_ptr(), *size)
            },
            Self::Owned(data) => data,
            Self::Disk(_) => &[],
        }
    }
}

impl Drop for Bytes {
    fn drop(&mut self) {
        if let Self::Mapped { address, size } = self {
            unsafe {
                libc::munmap(address.as_ptr().cast(), *size);
            }
        }
    }
}

struct Entry {
    path: CString,
    start: usize,
    stored: usize,
    length: usize,
    compressed: bool,
    shared: Option<OnceLock<Arc<Bytes>>>,
}

struct Archive {
    id: u64,
    version: CString,
    entries: HashMap<Vec<u8>, Entry>,
    memory: Option<Arc<Bytes>>,
}

static NEXT_ARCHIVE_ID: AtomicU64 = AtomicU64::new(1);

fn rooted(path: &[u8]) -> Vec<u8> {
    let mut result = Vec::with_capacity(path.len() + 1);
    for part in path.split(|b| matches!(b, b'/' | b'\\')) {
        match part {
            b"" | b"." => (),
            b".." => result.truncate(result.iter().rposition(|&b| b == b'/').unwrap_or(0)),
            _ => {
                result.push(b'/');
                result.extend_from_slice(part);
            }
        }
    }
    result
}

fn read<const N: usize>(input: &mut impl Read) -> Option<[u8; N]> {
    let mut value = [0; N];
    input.read_exact(&mut value).ok()?;
    Some(value)
}

fn number(input: &mut impl Read) -> Option<usize> {
    Some(u32::from_le_bytes(read(input)?) as usize)
}

fn string(input: &mut impl Read, limit: usize) -> Option<Vec<u8>> {
    let size = number(input)?;
    if !(1..=limit).contains(&size) {
        return None;
    }
    let mut data = vec![0; size];
    input.read_exact(&mut data).ok()?;
    if data.contains(&0) {
        return None;
    }
    Some(data)
}

impl Archive {
    fn parse(mut input: impl Read, size: usize, mpak: bool) -> Option<Self> {
        let version = if mpak {
            if read::<8>(&mut input)? != *MPAK_MAGIC {
                return None;
            }
            CString::default()
        } else {
            let stamp = string(&mut input, 64)?;
            if stamp.len() <= 4 || !stamp.starts_with(b"PKGV") {
                return None;
            }
            CString::new(stamp).ok()?
        };
        let count = number(&mut input)?;
        if mpak && number(&mut input)? != 0 {
            return None;
        }
        let mut header = if mpak {
            16
        } else {
            8 + version.as_bytes().len()
        };
        let fields = if mpak { 24 } else { 12 };
        if count > (size.checked_sub(header)? / (fields + 1)).min(1_000_000) {
            return None;
        }
        let mut entries = HashMap::with_capacity(count.min(1024));
        let mut budget = 2 * 1024 * 1024;
        let mut first = size;
        let mut last = 0;
        for _ in 0..count {
            let name = string(&mut input, 4096)?;
            header = header.checked_add(fields + name.len())?;
            if header > size.min(128 << 20) {
                return None;
            }
            let (start, stored, length, compressed) = if mpak {
                let start = usize::try_from(u64::from_le_bytes(read(&mut input)?)).ok()?;
                let stored = number(&mut input)?;
                let length = number(&mut input)?;
                let compressed = match number(&mut input)? {
                    0 if stored == length => false,
                    1 if stored != 0 && (1..=256 << 20).contains(&length) => true,
                    _ => return None,
                };
                (start, stored, length, compressed)
            } else {
                let start = usize::try_from(i32::from_le_bytes(read(&mut input)?)).ok()?;
                let length = usize::try_from(i32::from_le_bytes(read(&mut input)?)).ok()?;
                (start, length, length, false)
            };
            if start.checked_add(stored)? > size {
                return None;
            }
            first = first.min(start);
            last = last.max(start + stored);
            let path = rooted(&name);
            if path.is_empty() {
                return None;
            }
            // Keep small shaders and materials warm across displays, never pin large textures.
            let shared = if compressed && length <= 16384 && length <= budget {
                budget -= length;
                Some(OnceLock::new())
            } else {
                None
            };
            let key = path.to_ascii_lowercase();
            entries.entry(key).or_insert(Entry {
                path: CString::new(path).ok()?,
                start,
                stored,
                length,
                compressed,
                shared,
            });
        }
        if mpak {
            if first < header {
                return None;
            }
        } else {
            if last.checked_add(header)? > size {
                return None;
            }
            for entry in entries.values_mut() {
                entry.start += header;
            }
        }
        Some(Self {
            id: NEXT_ARCHIVE_ID.fetch_add(1, Ordering::Relaxed),
            version,
            entries,
            memory: None,
        })
    }

    fn lookup(&self, path: &[u8]) -> Option<&Entry> {
        let mut key = rooted(path);
        key.make_ascii_lowercase();
        self.entries.get(&key)
    }

    fn open(&self, entry: &Entry) -> Option<View> {
        let bytes = self.memory.as_ref()?;
        if !entry.compressed {
            return Some(View::new(bytes.clone(), entry.start, entry.length));
        }
        if let Some(hit) = entry.shared.as_ref().and_then(OnceLock::get) {
            return Some(View::new(hit.clone(), 0, entry.length));
        }
        let src = &bytes.data()[entry.start..][..entry.stored];
        let mut out = vec![0; entry.length];
        let decoded = unsafe {
            compression_decode_buffer(
                out.as_mut_ptr(),
                out.len(),
                src.as_ptr(),
                src.len(),
                ptr::null_mut(),
                LZFSE,
            )
        };
        if decoded != entry.length {
            return None;
        }
        let data = Arc::new(Bytes::Owned(out));
        if let Some(slot) = &entry.shared {
            let _ = slot.set(data.clone());
        }
        Some(View::new(data, 0, entry.length))
    }
}

#[derive(PartialEq, Eq, Hash)]
struct Key {
    device: u64,
    inode: u64,
    change: (i64, i64),
    size: u64,
    mode: Mode,
}
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Mode {
    Assets,
    Snapshot,
    Private,
    Disk,
}

static ACTIVE: LazyLock<Mutex<HashMap<Key, Weak<Archive>>>> = LazyLock::new(Mutex::default);

fn load(path: &OsStr, mode: Mode) -> Option<Arc<Archive>> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() || metadata.len() > isize::MAX as u64 {
        return None;
    }
    let size = metadata.len() as usize;
    let key = Key {
        device: metadata.dev(),
        inode: metadata.ino(),
        change: (metadata.ctime(), metadata.ctime_nsec()),
        size: metadata.len(),
        mode,
    };
    if let Some(live) = ACTIVE.lock().ok()?.get(&key).and_then(Weak::upgrade) {
        return Some(live);
    }
    let memory = match mode {
        Mode::Disk => None,
        Mode::Private => {
            let mut bytes = Vec::new();
            (&file).take(metadata.len()).read_to_end(&mut bytes).ok()?;
            if bytes.len() != size {
                return None;
            }
            Some(Bytes::Owned(bytes))
        }
        Mode::Assets | Mode::Snapshot => Some(Bytes::map(&file, size, mode == Mode::Snapshot)?),
    };
    let mut result = match &memory {
        Some(bytes) => Archive::parse(bytes.data(), size, mode == Mode::Assets)?,
        None => Archive::parse(BufReader::new(&file), size, false)?,
    };
    result.memory = Some(Arc::new(memory.unwrap_or(Bytes::Disk(file))));
    let mut active = ACTIVE.lock().ok()?;
    if let Some(live) = active.get(&key).and_then(Weak::upgrade) {
        return Some(live);
    }
    active.retain(|_, item| item.strong_count() > 0);
    let result = Arc::new(result);
    active.insert(key, Arc::downgrade(&result));
    Some(result)
}

#[repr(C)]
struct View {
    owner: *const Bytes,
    offset: usize,
    size: usize,
}

impl View {
    fn new(owner: Arc<Bytes>, start: usize, size: usize) -> Self {
        Self {
            owner: Arc::into_raw(owner),
            offset: start,
            size,
        }
    }
}

// Archive pointers own one Arc. Paths returned by version and basename borrow that Arc.
#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_archive_open(
    path: *const c_char,
    assets: bool,
    preload: bool,
) -> *const Archive {
    if path.is_null() {
        return ptr::null();
    }
    let path = OsStr::from_bytes(unsafe { CStr::from_ptr(path) }.to_bytes());
    let archive = if assets {
        load(path, Mode::Assets)
    } else if preload {
        std::env::var_os("LUMEN_SCENE_PRELOAD")
            .and_then(|clone| load(&clone, Mode::Snapshot))
            .or_else(|| load(path, Mode::Private))
    } else {
        load(path, Mode::Disk)
    };
    archive.map_or(ptr::null(), Arc::into_raw)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_archive_release(handle: *const Archive) {
    if !handle.is_null() {
        drop(unsafe { Arc::from_raw(handle) });
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_archive_version(handle: *const Archive) -> *const c_char {
    unsafe { handle.as_ref() }.map_or(ptr::null(), |a| a.version.as_ptr())
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_archive_id(handle: *const Archive) -> u64 {
    unsafe { handle.as_ref() }.map_or(0, |a| a.id)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_archive_basename(
    handle: *const Archive,
    name: *const u8,
    len: usize,
) -> *const c_char {
    let Some(store) = (unsafe { handle.as_ref() }) else {
        return ptr::null();
    };
    if name.is_null() || !(1..=4096).contains(&len) {
        return ptr::null();
    }
    let target = unsafe { std::slice::from_raw_parts(name, len) };
    let mut hits = store
        .entries
        .values()
        .filter(|entry| entry.path.as_bytes().rsplit(|&b| b == b'/').next() == Some(target));
    let Some(hit) = hits.next() else {
        return ptr::null();
    };
    if hits.next().is_some() {
        return ptr::null();
    }
    hit.path.as_ptr()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_archive_entry(
    handle: *const Archive,
    path: *const u8,
    len: usize,
    out: *mut View,
) -> bool {
    let Some(store) = (unsafe { handle.as_ref() }) else {
        return false;
    };
    if path.is_null() || !(1..=16384).contains(&len) {
        return false;
    }
    let Some(entry) = store.lookup(unsafe { std::slice::from_raw_parts(path, len) }) else {
        return false;
    };
    if out.is_null() {
        return true;
    }
    let Some(view) = store.open(entry) else {
        return false;
    };
    unsafe { out.write(view) };
    true
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_view_release(owner: *const Bytes) {
    if !owner.is_null() {
        drop(unsafe { Arc::from_raw(owner) });
    }
}

// The C++ caller owns the view and supplies an uninitialised destination of at least count bytes.
#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_view_read(
    view: *const View,
    pos: usize,
    out: *mut u8,
    count: usize,
) -> usize {
    let Some(view) = (unsafe { view.as_ref() }) else {
        return 0;
    };
    let Some(bytes) = (unsafe { view.owner.as_ref() }) else {
        return 0;
    };
    let count = count.min(view.size.saturating_sub(pos));
    if out.is_null() || count == 0 {
        return 0;
    }
    let offset = view.offset + pos;
    if let Bytes::Disk(file) = bytes {
        let mut done = 0;
        while done < count {
            let n = unsafe {
                libc::pread(
                    file.as_raw_fd(),
                    out.add(done).cast(),
                    count - done,
                    (offset + done) as i64,
                )
            };
            if n < 0 && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            if n <= 0 {
                break;
            }
            done += n as usize;
        }
        return done;
    }
    unsafe {
        ptr::copy_nonoverlapping(bytes.data().as_ptr().add(offset), out, count);
    }
    count
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pkg(data: &[u8; 3]) -> Vec<u8> {
        let mut bytes = b"\x08\0\0\0PKGV0023\x01\0\0\0\x01\0\0\0a\0\0\0\0\x03\0\0\0".to_vec();
        bytes.extend(data);
        bytes
    }

    #[test]
    fn checked_ranges_and_names() {
        let bytes = pkg(b"abc");
        for n in 0..bytes.len() {
            assert!(Archive::parse(&bytes[..n], n, false).is_none());
        }
        let good = Archive::parse(&bytes[..], bytes.len(), false).unwrap();
        assert_eq!(good.lookup(b"../folder\\../A").unwrap().start, 29);
        for index in [0, 12, 16, 21, 25] {
            let mut bad = bytes.clone();
            bad[index..index + 4].fill(255);
            assert!(Archive::parse(&bad[..], bad.len(), false).is_none());
        }
        let mut mpak =
            b"MPAK0001\x01\0\0\0\0\0\0\0\x01\0\0\0a\x29\0\0\0\0\0\0\0\x01\0\0\0\x01\0\0\0\0\0\0\0X"
                .to_vec();
        assert!(Archive::parse(&mpak[..], mpak.len(), true).is_some());
        for index in [12, 21, 29, 33, 37] {
            mpak[index] ^= 127;
            assert!(Archive::parse(&mpak[..], mpak.len(), true).is_none());
            mpak[index] ^= 127;
        }
    }

    #[test]
    fn share_versions_and_keep_open_views_alive() {
        use std::fs;
        let dir = std::env::temp_dir().join(format!("lumen-pkg-test-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let path = dir.join("scene.pkg");
        for mode in [Mode::Disk, Mode::Snapshot, Mode::Private] {
            fs::write(&path, pkg(b"old")).unwrap();
            let a = load(path.as_os_str(), mode).unwrap();
            let b = load(path.as_os_str(), mode).unwrap();
            assert!(Arc::ptr_eq(&a, &b));
            fs::write(dir.join("new"), pkg(b"new")).unwrap();
            fs::rename(dir.join("new"), &path).unwrap();
            let c = load(path.as_os_str(), mode).unwrap();
            assert!(!Arc::ptr_eq(&a, &c));
            let view = a.open(a.lookup(b"A").unwrap()).unwrap();
            drop((a, b, c));
            fs::remove_file(&path).unwrap();
            let mut buf = [0; 5];
            unsafe {
                assert_eq!(lumen_view_read(&view, 0, buf.as_mut_ptr(), 5), 3);
                assert_eq!(lumen_view_read(&view, usize::MAX, buf.as_mut_ptr(), 5), 0);
                lumen_view_release(view.owner);
            }
            assert_eq!(&buf, b"old\0\0");
        }
        fs::remove_dir(dir).unwrap();
    }
}
