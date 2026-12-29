//! Build the read-only scene resource archive with macOS Compression.
use lumen_scene::{LZFSE, MPAK_MAGIC};
use std::fs;
use std::io::{self, BufWriter, Write};
use std::path::{Path, PathBuf};

#[link(name = "compression")]
unsafe extern "C" {
    fn compression_encode_buffer(
        dst: *mut u8,
        capacity: usize,
        src: *const u8,
        size: usize,
        scratch: *mut u8,
        algorithm: u32,
    ) -> usize;
}

fn files(dir: &Path, paths: &mut Vec<PathBuf>) -> io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        if kind.is_dir() {
            files(&entry.path(), paths)?;
        } else if !kind.is_file() {
            return Err(io::Error::other("unexpected resource type"));
        } else if entry.file_name() != ".DS_Store" {
            paths.push(entry.path());
        }
    }
    Ok(())
}

fn encode(raw: Vec<u8>) -> Vec<u8> {
    if raw.len() > 32 {
        let mut out = vec![0; raw.len() + 4096];
        // Compression returns zero if the result does not fit.
        let n = unsafe {
            compression_encode_buffer(
                out.as_mut_ptr(),
                out.len(),
                raw.as_ptr(),
                raw.len(),
                std::ptr::null_mut(),
                LZFSE,
            )
        };
        if n > 0 && n < raw.len() {
            out.truncate(n);
            return out;
        }
    }
    raw
}

fn pack(root: &Path, mut output: impl Write) -> io::Result<()> {
    let mut paths = Vec::new();
    files(root, &mut paths)?;
    if paths.is_empty() || paths.len() > u32::MAX as usize {
        return Err(io::Error::other("invalid asset count"));
    }
    paths.sort_unstable();
    let mut offset = 16u64;
    let mut entries = Vec::with_capacity(paths.len());
    for path in paths {
        let relative = path
            .strip_prefix(root)
            .unwrap()
            .to_str()
            .ok_or_else(|| io::Error::other("non-UTF8 asset path"))?;
        let name = format!("/{relative}");
        let size = fs::metadata(&path)?.len();
        if name.len() > 4096 || size > u32::MAX as u64 {
            return Err(io::Error::other("asset exceeds MPAK bounds"));
        }
        offset += 24 + name.len() as u64;
        let raw = fs::read(path)?;
        if raw.len() as u64 != size {
            return Err(io::Error::other("asset changed while packing"));
        }
        entries.push((name, size as u32, encode(raw)));
    }
    output.write_all(MPAK_MAGIC)?;
    output.write_all(&(entries.len() as u32).to_le_bytes())?;
    output.write_all(&0u32.to_le_bytes())?;
    for (name, raw, bytes) in &entries {
        let stored = bytes.len() as u32;
        output.write_all(&(name.len() as u32).to_le_bytes())?;
        output.write_all(name.as_bytes())?;
        output.write_all(&offset.to_le_bytes())?;
        output.write_all(&stored.to_le_bytes())?;
        output.write_all(&raw.to_le_bytes())?;
        output.write_all(&u32::from(stored < *raw).to_le_bytes())?;
        offset += u64::from(stored);
    }
    for (_, _, data) in entries {
        output.write_all(&data)?;
    }
    output.flush()
}

fn main() -> io::Result<()> {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let [root, dest] = args.as_slice() else {
        return Err(io::Error::other("usage: lumen-pack ASSETS OUTPUT"));
    };
    let out = fs::File::create_new(dest)?;
    pack(Path::new(root), BufWriter::new(out))
}

#[test]
fn only_compress_when_smaller() {
    assert!(encode(vec![42; 4096]).len() < 4096);
    assert_eq!(encode(vec![1, 2, 3]), [1, 2, 3]);
}
