//! Scene runtime and resource format shared by the renderer and build tools.

pub const MPAK_MAGIC: &[u8; 8] = b"MPAK0001";
pub const LZFSE: u32 = 0x801;
mod frame;
mod metal;
mod package;
mod texture;
