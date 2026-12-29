//! Render a prepared scene graph directly on the display's Metal device.
use objc2::{
    rc::{Retained, autoreleasepool},
    runtime::ProtocolObject,
};
use objc2_foundation::NSString;
use objc2_metal::*;
use objc2_quartz_core::{CAMetalDrawable, CAMetalLayer};
use std::{
    collections::HashMap,
    ffi::c_void,
    ptr::{self, NonNull},
    sync::{
        Arc, Mutex, Weak,
        atomic::{AtomicBool, Ordering},
    },
};

mod image;
mod pipeline;
mod render;
use image::*;
use pipeline::*;

type Object<T> = Retained<ProtocolObject<T>>;
type Device = ProtocolObject<dyn MTLDevice>;
type Buffer = Object<dyn MTLBuffer>;
type Texture = Object<dyn MTLTexture>;
type Pipeline = Object<dyn MTLRenderPipelineState>;
type Command = ProtocolObject<dyn MTLCommandBuffer>;
type Bytes = Span<u8>;

// All spans are borrowed from the render thread for the duration of the FFI call.
#[repr(C)]
struct Span<T> {
    ptr: *const T,
    len: usize,
}

impl<T> Span<T> {
    fn get(&self) -> Option<&[T]> {
        if self.len == 0 {
            return Some(&[]);
        }
        if self.ptr.is_null()
            || !self.ptr.is_aligned()
            || self.len.checked_mul(size_of::<T>())? > isize::MAX as usize
        {
            return None;
        }
        Some(unsafe { std::slice::from_raw_parts(self.ptr, self.len) })
    }
}

#[repr(C)]
struct Pass {
    vertex: Bytes,
    fragment: Bytes,
    streams: Span<Stream>,
    attributes: Span<Attribute>,
    samples: Span<Sample>,
    uniform_size: usize,
    index_capacity: usize,
    indices: Bytes,
    target: u32,
    load: u32,
    transparent: u32,
    sample_count: u32,
    blend: u32,
    alpha_write: u32,
    alpha_one: u32,
    cull: u32,
    depth: u32,
    clear_depth: u32,
    depth_test: u32,
    depth_write: u32,
    static_indices: u32,
}

#[repr(C)]
struct Stream {
    stride: u32,
    instanced: u32,
    immutable: u32,
    capacity: usize,
    bytes: Bytes,
}

#[repr(C)]
#[derive(Clone, Copy, Hash, Eq, PartialEq)]
struct Attribute {
    location: u32,
    stream: u32,
    offset: u32,
    format: u32,
}

#[repr(C)]
struct Sample {
    binding: u32,
    vertex: u32,
    fragment: u32,
    slot: u32,
    images: Span<u32>,
}

#[repr(C)]
struct Frame {
    streams: Span<Bytes>,
    indices: Bytes,
    ranges: Span<[u32; 2]>,
    count: usize,
    instances: usize,
    active: [u32; 13],
}

#[repr(C)]
#[derive(Default)]
struct Output {
    texture: *const c_void,
    queue: *const c_void,
    pixels: *const u8,
    width: u32,
    height: u32,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum LoadOp {
    Load,
    Clear,
    DontCare,
}

enum Op {
    Render {
        target: usize,
        draws: std::ops::Range<usize>,
        load: LoadOp,
        transparent: bool,
        depth: bool,
        clear_depth: bool,
    },
    Copy {
        src: usize,
        dst: usize,
    },
}

struct UniformSlab {
    buffer: Buffer,
    used: usize,
}

#[derive(Default)]
struct Graph {
    uploads: Option<Object<dyn MTLCommandQueue>>,
    pending_optimize: Vec<(image::Key, Arc<Pixels>)>,
    pending_by_key: HashMap<image::Key, Arc<Pixels>>,
    pending_sources: Vec<(Vec<u8>, Vec<usize>)>,
    uniform_slabs: Vec<UniformSlab>,
    images: Vec<Image>,
    draws: Vec<Draw>,
    ops: Vec<Op>,
    cross_frame_live: Vec<bool>,
    present: Option<Arc<SharedPipeline>>,
    readback: Option<Buffer>,
    direct: Option<usize>,
}

struct MirrorTarget {
    id: u32,
    layer: Retained<CAMetalLayer>,
    paused: bool,
    wake: Option<extern "C" fn(*mut c_void)>,
    wake_ctx: *mut c_void,
}

// MirrorTarget is synchronized by Context.mirrors; CAMetalLayer is retained and
// wake_ctx is only dereferenced while holding Context.mirrors before removal.
unsafe impl Send for MirrorTarget {}

struct Context {
    device: Object<dyn MTLDevice>,
    layer: Option<Retained<CAMetalLayer>>,
    queue: Object<dyn MTLCommandQueue>,
    pending: Option<Object<dyn MTLCommandBuffer>>,
    graph: Graph,
    retained: HashMap<Vec<u8>, Image>,
    retained_pixels: Vec<Arc<Pixels>>,
    leader_paused: AtomicBool,
    mirrors: Mutex<Vec<MirrorTarget>>,
}

impl Context {
    fn wait(&mut self) -> bool {
        let Some(command) = self.pending.take() else {
            return true;
        };
        command.waitUntilCompleted();
        command.status() == MTLCommandBufferStatus::Completed
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_metal_create(
    layer: *mut CAMetalLayer,
    samples: &mut u32,
) -> *mut Context {
    autoreleasepool(|_| {
        let layer = unsafe { Retained::retain(layer) };
        let device = match &layer {
            Some(l) if l.pixelFormat() == MTLPixelFormat::BGRA8Unorm => l.device(),
            Some(_) => None,
            None => MTLCreateSystemDefaultDevice(),
        }?;
        // Shared CPU uploads are only used on unified-memory devices.
        if !device.hasUnifiedMemory() {
            return None;
        }
        *samples = [8, 4, 2, 1]
            .into_iter()
            .find(|&n| n <= *samples && device.supportsTextureSampleCount(n as usize))
            .unwrap_or(1);
        let queue = device.newCommandQueue()?;
        Some(Box::into_raw(Box::new(Context {
            device,
            layer,
            queue,
            pending: None,
            graph: Graph::default(),
            retained: HashMap::new(),
            retained_pixels: Vec::new(),
            leader_paused: AtomicBool::new(false),
            mirrors: Mutex::new(Vec::new()),
        })))
    })
    .unwrap_or(ptr::null_mut())
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_metal_destroy(ctx: *mut Context) {
    if !ctx.is_null() {
        let mut ctx = unsafe { Box::from_raw(ctx) };
        ctx.wait();
    }
}

#[unsafe(no_mangle)]
extern "C" fn lumen_metal_wait(ctx: &mut Context) -> bool {
    ctx.wait()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_metal_add_mirror(
    ctx: &Context,
    id: u32,
    layer: *mut CAMetalLayer,
    paused: bool,
    wake: Option<extern "C" fn(*mut c_void)>,
    wake_ctx: *mut c_void,
) -> bool {
    if layer.is_null() {
        return false;
    }
    autoreleasepool(|_| {
        let Some(layer) = (unsafe { Retained::retain(layer) }) else {
            return false;
        };
        if layer.pixelFormat() != MTLPixelFormat::BGRA8Unorm {
            return false;
        }
        let Some(layer_device) = layer.device() else {
            return false;
        };
        if layer_device.registryID() != ctx.device.registryID() {
            return false;
        }
        let Ok(mut mirrors) = ctx.mirrors.lock() else {
            return false;
        };
        mirrors.retain(|m| m.id != id);
        mirrors.push(MirrorTarget {
            id,
            layer,
            paused,
            wake,
            wake_ctx,
        });
        true
    })
}

#[unsafe(no_mangle)]
extern "C" fn lumen_metal_remove_mirror(ctx: &Context, id: u32) -> bool {
    let Ok(mut mirrors) = ctx.mirrors.lock() else {
        return false;
    };
    let before = mirrors.len();
    mirrors.retain(|m| m.id != id);
    mirrors.len() != before
}

#[unsafe(no_mangle)]
extern "C" fn lumen_metal_set_mirror_paused(ctx: &Context, id: u32, paused: bool) -> bool {
    let Ok(mut mirrors) = ctx.mirrors.lock() else {
        return false;
    };
    if let Some(mirror) = mirrors.iter_mut().find(|m| m.id == id) {
        mirror.paused = paused;
        return true;
    }
    false
}

#[unsafe(no_mangle)]
extern "C" fn lumen_metal_set_leader_paused(ctx: &Context, paused: bool) {
    ctx.leader_paused.store(paused, Ordering::Release);
}

#[unsafe(no_mangle)]
extern "C" fn lumen_metal_trim_caches() {
    pipeline::trim_function_cache();
}

#[unsafe(no_mangle)]
extern "C" fn lumen_metal_reset(ctx: &mut Context, keep_textures: bool) {
    ctx.wait();
    // Only the next graph of this scene can claim these immutable imports.
    if keep_textures {
        for mut image in ctx.graph.images.drain(..) {
            if !image.key.is_empty() {
                ctx.retained.insert(std::mem::take(&mut image.key), image);
            } else if image.desc.format != 7
                && let Some(pixels) = image.pixels
            {
                ctx.retained_pixels.push(pixels);
            }
        }
    } else {
        ctx.retained.clear();
        ctx.retained_pixels.clear();
    }
    ctx.graph = Graph::default();
}
