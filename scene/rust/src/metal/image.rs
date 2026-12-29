use super::*;
use crate::texture::{Mip, layout, row_layout};
use std::sync::LazyLock;

#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub(super) struct Description {
    pub width: u32,
    pub height: u32,
    pub format: u32,
    pub levels: u32,
    wrap_s: u32,
    wrap_t: u32,
    min_filter: u32,
    mag_filter: u32,
}

#[repr(C)]
struct Level {
    width: i32,
    height: i32,
    bytes: Bytes,
}

pub(super) struct Image {
    pub key: Vec<u8>,
    pub desc: Description,
    pub format: MTLPixelFormat,
    pub pixels: Option<Arc<Pixels>>,
    pub sampler: Arc<SharedSampler>,
    pub samples: u32,
    pub multisample: Option<Texture>,
    pub depth: Option<Texture>,
}

pub(super) struct Pixels(pub Texture);
// Only fully uploaded, read-only textures are published to the inter-display cache.
// Metal retains resources during submission, including after a display disconnects.
unsafe impl Send for Pixels {}
unsafe impl Sync for Pixels {}

pub(super) struct SharedSampler(pub Object<dyn MTLSamplerState>);
unsafe impl Send for SharedSampler {}
unsafe impl Sync for SharedSampler {}

struct SharedSourceSlot {
    desc: Description,
    format: MTLPixelFormat,
    pixels: Weak<Pixels>,
}

pub(super) type Key = (u64, Description, Vec<[u8; 32]>);
type SamplerKey = (u64, u32, u32, u32, u32, u32);
type SourceKey = (u64, Vec<u8>);

static IMAGES: LazyLock<Mutex<HashMap<Key, Weak<Pixels>>>> = LazyLock::new(Default::default);
static SAMPLERS: LazyLock<Mutex<HashMap<SamplerKey, Weak<SharedSampler>>>> =
    LazyLock::new(Default::default);
static SHARED_BY_SOURCE: LazyLock<Mutex<HashMap<SourceKey, Vec<SharedSourceSlot>>>> =
    LazyLock::new(Default::default);

unsafe extern "C" {
    fn CC_SHA256(bytes: *const u8, len: u32, digest: *mut u8) -> *mut u8;
}

pub(super) fn sha256(bytes: &[u8]) -> Option<[u8; 32]> {
    let len = u32::try_from(bytes.len()).ok()?;
    let mut hash = [0u8; 32];
    unsafe {
        CC_SHA256(bytes.as_ptr(), len, hash.as_mut_ptr());
    }
    Some(hash)
}

fn digest(level: &Level) -> Option<[u8; 32]> {
    sha256(level.bytes.get()?)
}

fn sampler_state(device: &Device, desc: Description) -> Option<Arc<SharedSampler>> {
    let key = (
        device.registryID(),
        desc.wrap_s,
        desc.wrap_t,
        desc.min_filter,
        desc.mag_filter,
        desc.levels,
    );
    if let Some(live) = SAMPLERS.lock().ok()?.get(&key).and_then(Weak::upgrade) {
        return Some(live);
    }
    let sampler = MTLSamplerDescriptor::new();
    let wrap = |n| {
        if n == 0 {
            MTLSamplerAddressMode::ClampToEdge
        } else {
            MTLSamplerAddressMode::Repeat
        }
    };
    let filter = |n| {
        if n == 0 {
            MTLSamplerMinMagFilter::Linear
        } else {
            MTLSamplerMinMagFilter::Nearest
        }
    };
    sampler.setSAddressMode(wrap(desc.wrap_s));
    sampler.setTAddressMode(wrap(desc.wrap_t));
    sampler.setMinFilter(filter(desc.min_filter));
    sampler.setMagFilter(filter(desc.mag_filter));
    sampler.setMipFilter(MTLSamplerMipFilter::Linear);
    sampler.setLodMaxClamp(desc.levels as f32);
    let created = Arc::new(SharedSampler(device.newSamplerStateWithDescriptor(&sampler)?));
    let mut cache = SAMPLERS.lock().ok()?;
    if let Some(live) = cache.get(&key).and_then(Weak::upgrade) {
        return Some(live);
    }
    cache.retain(|_, weak| weak.strong_count() != 0);
    cache.insert(key, Arc::downgrade(&created));
    Some(created)
}

pub(super) const ORIGIN: MTLOrigin = MTLOrigin { x: 0, y: 0, z: 0 };

fn format(code: u32) -> Option<MTLPixelFormat> {
    use MTLPixelFormat as F;
    Some(match code {
        0 => F::BC1_RGBA,
        1 => F::BC2_RGBA,
        2 => F::BC3_RGBA,
        3 => F::BC7_RGBAUnorm,
        5 => F::RGBA8Unorm,
        6 => F::RG8Unorm,
        7 => F::R8Unorm,
        8 => F::RGBA16Float,
        _ => return None,
    })
}

impl Description {
    pub fn size(self) -> MTLSize {
        MTLSize {
            width: self.width as usize,
            height: self.height as usize,
            depth: 1,
        }
    }

    pub(super) fn texture(
        self,
        device: &Device,
        format: MTLPixelFormat,
        samples: u32,
        storage: MTLStorageMode,
    ) -> Option<Texture> {
        let desc = MTLTextureDescriptor::new();
        desc.setPixelFormat(format);
        let attachment = samples > 1 || format == MTLPixelFormat::Depth32Float;
        if samples > 1 {
            desc.setTextureType(MTLTextureType::Type2DMultisample);
        }
        unsafe {
            desc.setWidth(self.width as usize);
            desc.setHeight(self.height as usize);
            desc.setSampleCount(samples as usize);
            desc.setMipmapLevelCount(if attachment { 1 } else { self.levels as usize });
        }
        desc.setStorageMode(storage);
        desc.setUsage(if storage == MTLStorageMode::Shared {
            MTLTextureUsage::ShaderRead
        } else if attachment {
            MTLTextureUsage::RenderTarget
        } else {
            MTLTextureUsage::RenderTarget | MTLTextureUsage::ShaderRead
        });
        device.newTextureWithDescriptor(&desc)
    }

    fn upload(self, ctx: &mut Context, levels: &[Level]) -> Option<Arc<Pixels>> {
        let device = &*ctx.device;
        let mut chain = levels
            .iter()
            .map(|level| Mip {
                width: level.width,
                height: level.height,
                bytes: level.bytes.len as isize,
                offset: 0,
            })
            .collect::<Vec<_>>();
        layout(self.width, self.height, self.format, &mut chain)?;
        // Font faces alias live R8 pixels and must remain private to one graph.
        let key = (
            device.registryID(),
            self,
            levels.iter().map(digest).collect::<Option<Vec<_>>>()?,
        );
        if self.format != 7 {
            if let Some(live) = ctx.graph.pending_by_key.get(&key) {
                return Some(live.clone());
            }
            if let Some(live) = IMAGES.lock().ok()?.get(&key).and_then(Weak::upgrade) {
                return Some(live);
            }
        }
        let texture = self.texture(device, format(self.format)?, 1, MTLStorageMode::Shared)?;
        for (i, level) in levels.iter().enumerate() {
            let width = level.width as usize;
            let (row, _) = row_layout(level.width as u32, self.format)?;
            let size = MTLSize {
                width,
                height: level.height as usize,
                depth: 1,
            };
            let data = NonNull::new(level.bytes.ptr.cast_mut().cast())?;
            unsafe {
                texture.replaceRegion_mipmapLevel_withBytes_bytesPerRow(
                    MTLRegion {
                        origin: ORIGIN,
                        size,
                    },
                    i,
                    data,
                    row,
                )
            };
        }
        let pixels = Arc::new(Pixels(texture));
        if self.format == 7 {
            return Some(pixels);
        }
        // Batch lossless GPU layout conversions into one blit command buffer during prepare,
        // publishing into the inter-display cache only after that batch completes.
        if self.format >= 5 && device.supportsFamily(MTLGPUFamily::Apple5) {
            ctx.graph.uploads.get_or_insert_with(|| {
                device
                    .newCommandQueue()
                    .unwrap_or_else(|| ctx.queue.clone())
            });
            ctx.graph.pending_by_key.insert(key.clone(), pixels.clone());
            ctx.graph.pending_optimize.push((key, pixels.clone()));
            return Some(pixels);
        }
        let mut images = IMAGES.lock().ok()?;
        if let Some(live) = images.get(&key).and_then(Weak::upgrade) {
            return Some(live);
        }
        images.retain(|_, weak| weak.strong_count() != 0);
        images.insert(key, Arc::downgrade(&pixels));
        Some(pixels)
    }
}

pub(super) fn flush_uploads(graph: &mut Graph, device: &Device, fallback_queue: &Object<dyn MTLCommandQueue>) -> Option<()> {
    let pending = std::mem::take(&mut graph.pending_optimize);
    graph.pending_by_key.clear();
    let queue = graph.uploads.take();
    if !pending.is_empty() {
        let queue = queue.as_ref().unwrap_or(fallback_queue);
        let command = queue.commandBuffer()?;
        let blit = command.blitCommandEncoder()?;
        for (_, pixels) in &pending {
            blit.optimizeContentsForGPUAccess(&pixels.0);
        }
        blit.endEncoding();
        command.commit();
        command.waitUntilCompleted();
        if command.status() != MTLCommandBufferStatus::Completed {
            return None;
        }
        let mut images = IMAGES.lock().ok()?;
        images.retain(|_, weak| weak.strong_count() != 0);
        for (key, pixels) in pending {
            if !images.get(&key).is_some_and(|w| w.strong_count() != 0) {
                images.insert(key, Arc::downgrade(&pixels));
            }
        }
    }
    let sources = std::mem::take(&mut graph.pending_sources);
    if !sources.is_empty() {
        let device_id = device.registryID();
        let mut by_source = SHARED_BY_SOURCE.lock().ok()?;
        by_source.retain(|_, slots| slots.iter().all(|s| s.pixels.strong_count() != 0));
        for (source_key, ids) in sources {
            let mut entries = Vec::with_capacity(ids.len());
            let mut valid = !ids.is_empty();
            for id in ids {
                let Some(image) = graph.images.get(id) else {
                    valid = false;
                    break;
                };
                let Some(pixels) = &image.pixels else {
                    valid = false;
                    break;
                };
                if image.desc.format == 7 {
                    valid = false;
                    break;
                }
                entries.push(SharedSourceSlot {
                    desc: image.desc,
                    format: image.format,
                    pixels: Arc::downgrade(pixels),
                });
            }
            if valid {
                by_source.insert((device_id, source_key), entries);
            }
        }
    }
    Some(())
}

impl Image {
    pub fn allocate_color(&mut self, device: &Device) -> Option<()> {
        if self.pixels.is_none() {
            self.pixels = Some(Arc::new(Pixels(self.desc.texture(
                device,
                self.format,
                1,
                MTLStorageMode::Private,
            )?)));
        }
        Some(())
    }

    pub fn texture(&self) -> Option<&Texture> {
        Some(&self.pixels.as_ref()?.0)
    }
}

#[unsafe(no_mangle)]
extern "C" fn lumen_metal_reuse(ctx: &mut Context, key: &Bytes) -> u32 {
    let Some((name, mut image)) = key.get().and_then(|k| ctx.retained.remove_entry(k)) else {
        return u32::MAX;
    };
    let Ok(id) = u32::try_from(ctx.graph.images.len()) else {
        return u32::MAX;
    };
    image.key = name;
    ctx.graph.images.push(image);
    id
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_metal_reuse_shared(
    ctx: &mut Context,
    source_key: &Bytes,
    out_ids: *mut u32,
    cap: usize,
) -> usize {
    if out_ids.is_null() || cap == 0 {
        return 0;
    }
    autoreleasepool(|_| {
        let key = source_key.get()?;
        if key.is_empty() {
            return None;
        }
        let lookup = (ctx.device.registryID(), key.to_vec());
        let slots = {
            let cache = SHARED_BY_SOURCE.lock().ok()?;
            let entries = cache.get(&lookup)?;
            if entries.is_empty() || entries.len() > cap {
                return None;
            }
            let mut upgraded = Vec::with_capacity(entries.len());
            for entry in entries {
                upgraded.push((entry.desc, entry.format, entry.pixels.upgrade()?));
            }
            upgraded
        };
        let base = ctx.graph.images.len();
        let end = base.checked_add(slots.len())?;
        u32::try_from(end).ok()?;
        let mut built = Vec::with_capacity(slots.len());
        for (desc, format, pixels) in slots {
            built.push(Image {
                key: Vec::new(),
                desc,
                pixels: Some(pixels),
                format,
                sampler: sampler_state(&ctx.device, desc)?,
                samples: 0,
                depth: None,
                multisample: None,
            });
        }
        let count = built.len();
        let out = unsafe { std::slice::from_raw_parts_mut(out_ids, count) };
        for (i, image) in built.into_iter().enumerate() {
            out[i] = (base + i) as u32;
            ctx.graph.images.push(image);
        }
        Some(count)
    })
    .unwrap_or(0)
}

#[unsafe(no_mangle)]
extern "C" fn lumen_metal_register_source(
    ctx: &mut Context,
    source_key: &Bytes,
    ids: &Span<u32>,
) -> bool {
    let Some(key) = source_key.get() else {
        return false;
    };
    let Some(ids) = ids.get() else {
        return false;
    };
    if key.is_empty() || ids.is_empty() {
        return false;
    }
    let mut indices = Vec::with_capacity(ids.len());
    for &id in ids {
        let Some(image) = ctx.graph.images.get(id as usize) else {
            return false;
        };
        if image.pixels.is_none() || image.desc.format == 7 {
            return false;
        }
        indices.push(id as usize);
    }
    ctx.graph.pending_sources.push((key.to_vec(), indices));
    true
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_metal_texture(
    ctx: &mut Context,
    desc: &Description,
    levels: *const Level,
    key: *const Bytes,
) -> u32 {
    autoreleasepool(|_| {
        let mut format = format(desc.format)?;
        let max = desc.width.max(desc.height);
        if desc.width == 0
            || desc.height == 0
            || max > 16384
            || desc.levels == 0
            || desc.levels > max.ilog2() + 1
            || (desc.format < 4 && !ctx.device.supportsBCTextureCompression())
        {
            return None;
        }
        let id = u32::try_from(ctx.graph.images.len()).ok()?;
        let pixels = if levels.is_null() {
            if !matches!(desc.format, 5 | 8) {
                return None;
            }
            if id == 0 && (desc.format != 5 || desc.levels != 1) {
                return None;
            }
            // Screen copies for post-processing must match the drawable's channel order.
            if desc.format == 5 && ctx.layer.is_some() {
                format = MTLPixelFormat::BGRA8Unorm;
            }
            None
        } else {
            let mips = Span {
                ptr: levels,
                len: desc.levels as usize,
            };
            Some(desc.upload(ctx, mips.get()?)?)
        };
        let sampler = sampler_state(&ctx.device, *desc)?;
        let key = match unsafe { key.as_ref() } {
            Some(key) if !levels.is_null() && desc.format != 7 => key.get()?.to_vec(),
            _ => Vec::new(),
        };
        ctx.graph.images.push(Image {
            key,
            desc: *desc,
            pixels,
            format,
            sampler,
            samples: 0,
            depth: None,
            multisample: None,
        });
        Some(id)
    })
    .unwrap_or(u32::MAX)
}

#[unsafe(no_mangle)]
extern "C" fn lumen_metal_atlas(
    ctx: &mut Context,
    id: u32,
    pixels: &Bytes,
    row: u32,
    x: u32,
    y: u32,
    width: u32,
    height: u32,
) -> bool {
    if !ctx.wait() {
        return false;
    }
    let Some(image) = ctx.graph.images.get(id as usize) else {
        return false;
    };
    let Some(texture) = image.texture() else {
        return false;
    };
    let Some(bytes) = pixels.get() else {
        return false;
    };
    if image.desc.format != 7
        || row != image.desc.width
        || width == 0
        || height == 0
        || x.saturating_add(width) > row
        || y.saturating_add(height) > image.desc.height
        || bytes.len() < (row * image.desc.height) as usize
    {
        return false;
    }
    let offset = (y * row + x) as usize;
    let region = MTLRegion {
        origin: MTLOrigin {
            x: x as usize,
            y: y as usize,
            z: 0,
        },
        size: MTLSize {
            width: width as usize,
            height: height as usize,
            depth: 1,
        },
    };
    unsafe {
        texture.replaceRegion_mipmapLevel_withBytes_bytesPerRow(
            region,
            0,
            NonNull::from(&bytes[offset]).cast(),
            row as usize,
        );
    }
    true
}

#[cfg(test)]
mod tests {
    use super::super::{
        pipeline::lumen_metal_pass,
        render::{lumen_metal_prepare, lumen_metal_render},
    };
    use super::*;

    fn span<T>(slice: &[T]) -> Span<T> {
        Span {
            ptr: slice.as_ptr(),
            len: slice.len(),
        }
    }

    const TARGET: Description = Description {
        width: 64,
        height: 32,
        format: 5,
        levels: 1,
        wrap_s: 0,
        wrap_t: 0,
        min_filter: 0,
        mag_filter: 0,
    };

    #[test]
    fn desktop_post_processing_can_copy_the_drawable_format() {
        let mut samples = 1;
        let raw = unsafe { lumen_metal_create(ptr::null_mut(), &mut samples) };
        if raw.is_null() {
            return;
        }
        let mut ctx = unsafe { Box::from_raw(raw) };
        ctx.layer = Some(CAMetalLayer::new());
        for id in 0..2 {
            assert_eq!(
                unsafe { lumen_metal_texture(&mut ctx, &TARGET, ptr::null(), ptr::null()) },
                id
            );
        }
        assert_eq!(ctx.graph.images[0].format, MTLPixelFormat::BGRA8Unorm);
        assert!(super::super::pipeline::lumen_metal_copy(&mut ctx, 0, 1));
    }

    #[test]
    fn only_a_fresh_final_target_can_replace_the_screen_copy() {
        let mut samples = 1;
        let raw = unsafe { lumen_metal_create(ptr::null_mut(), &mut samples) };
        if raw.is_null() {
            return;
        }
        let mut ctx = unsafe { Box::from_raw(raw) };
        let clear = |target| Op::Render {
            target,
            draws: 0..0,
            load: LoadOp::Clear,
            transparent: target == 0,
            depth: false,
            clear_depth: false,
        };
        for reused in [true, false] {
            lumen_metal_reset(&mut ctx, false);
            for id in 0..2 {
                assert_eq!(
                    unsafe { lumen_metal_texture(&mut ctx, &TARGET, ptr::null(), ptr::null()) },
                    id
                );
            }
            ctx.graph.ops.push(clear(0));
            if reused {
                ctx.graph.ops.push(Op::Copy { src: 0, dst: 1 });
            }
            ctx.graph.ops.push(clear(1));
            assert!(super::super::pipeline::lumen_metal_copy(&mut ctx, 1, 0));
            assert!(lumen_metal_prepare(&mut ctx));
            assert_eq!(ctx.graph.direct, (!reused).then_some(1));
            assert_eq!(ctx.graph.ops.len(), if reused { 4 } else { 2 });
            let mut out = Output::default();
            assert!(unsafe {
                lumen_metal_render(&mut ctx, ptr::null(), 0, &[0., 1., 0.], true, 0., &mut out)
            });
            let pixel = unsafe { std::slice::from_raw_parts(out.pixels, 4) };
            assert_eq!(pixel, [0, 255, 0, 255]);
        }
    }

    #[test]
    fn preserve_msaa_and_depth_only_if_a_pass_loads_them() {
        let mut samples = 4;
        let raw = unsafe { lumen_metal_create(ptr::null_mut(), &mut samples) };
        if raw.is_null() {
            return;
        }
        let mut ctx = unsafe { Box::from_raw(raw) };
        if samples < 2 || !ctx.device.supportsFamily(MTLGPUFamily::Apple1) {
            return;
        }
        for (load_color, load_depth) in [(false, false), (true, false), (false, true), (true, true)]
        {
            lumen_metal_reset(&mut ctx, false);
            assert_eq!(
                unsafe { lumen_metal_texture(&mut ctx, &TARGET, ptr::null(), ptr::null()) },
                0
            );
            ctx.graph.images[0].samples = samples;
            for first in [true, false] {
                ctx.graph.ops.push(Op::Render {
                    target: 0,
                    draws: 0..0,
                    load: if first || !load_color {
                        LoadOp::Clear
                    } else {
                        LoadOp::Load
                    },
                    transparent: first,
                    depth: true,
                    clear_depth: first || !load_depth,
                });
            }
            assert!(lumen_metal_prepare(&mut ctx));
            let target = &ctx.graph.images[0];
            for (buffer, load) in [
                (&target.multisample, load_color),
                (&target.depth, load_depth),
            ] {
                assert_eq!(
                    buffer.as_ref().unwrap().storageMode() == MTLStorageMode::Private,
                    load
                );
            }
            let mut out = Output::default();
            assert!(unsafe {
                lumen_metal_render(&mut ctx, ptr::null(), 0, &[1., 0., 0.], true, 0., &mut out)
            });
            let pixel = unsafe { std::slice::from_raw_parts(out.pixels, 4) };
            assert_eq!(
                pixel,
                if load_color {
                    &[0; 4]
                } else {
                    &[255, 0, 0, 255]
                }
            );
        }
    }

    #[test]
    fn metal_reads_back_textured_triangle_in_rgba_order() {
        let mut samples = 1;
        let raw = unsafe { lumen_metal_create(ptr::null_mut(), &mut samples) };
        if raw.is_null() {
            return;
        } // Headless CI or non-unified GPU.
        let mut ctx = unsafe { Box::from_raw(raw) };
        assert_eq!(
            unsafe { lumen_metal_texture(&mut ctx, &TARGET, ptr::null(), ptr::null()) },
            0
        );
        let image = Description {
            width: 1,
            height: 1,
            ..TARGET
        };
        let level = Level {
            width: 1,
            height: 1,
            bytes: span(&[17, 53, 201, 255]),
        };
        let key = span(b"scene/texture");
        assert_eq!(
            unsafe { lumen_metal_texture(&mut ctx, &image, &level, &key) },
            1
        );
        assert_eq!(
            unsafe { lumen_metal_texture(&mut ctx, &image, &level, ptr::null()) },
            2
        );
        assert!(Arc::ptr_eq(
            ctx.graph.images[1].pixels.as_ref().unwrap(),
            ctx.graph.images[2].pixels.as_ref().unwrap()
        ));
        assert_eq!(
            ctx.graph.uploads.is_some(),
            ctx.device.supportsFamily(MTLGPUFamily::Apple5)
        );
        let vertices = [-1.0f32, -1., 3., -1., -1., 3.].map(f32::to_ne_bytes);
        let stream = Stream {
            stride: 8,
            instanced: 0,
            immutable: 1,
            capacity: 24,
            bytes: span(vertices.as_flattened()),
        };
        let sample = Sample {
            binding: 1,
            vertex: 0,
            fragment: 1,
            slot: 0,
            images: span(&[1]),
        };
        let field = Attribute {
            location: 0,
            stream: 0,
            offset: 0,
            format: 2,
        };
        let mut pass = Pass {
            vertex: span(br#"#include <metal_stdlib>
                using namespace metal;
                struct In {float2 p [[attribute(0)]];};
                vertex float4 main0(In i [[stage_in]]) {return float4(i.p,0,1);}"#),
            fragment: span(br#"#include <metal_stdlib>
                using namespace metal;
                fragment float4 main0(texture2d<float,access::read> t [[texture(1)]],
                                      constant float4& tint [[buffer(0)]]) {return t.read(uint2(0)) * tint;}"#),
            streams: span(std::slice::from_ref(&stream)), attributes: span(std::slice::from_ref(&field)), samples: span(std::slice::from_ref(&sample)),
            uniform_size: 16, index_capacity: 0, indices: span(&[]),
            target: 0, load: 1, transparent: 0, sample_count: 1, blend: 0, alpha_write: 1,
            alpha_one: 0, cull: 0, depth: 0, clear_depth: 0, depth_test: 0, depth_write: 0,
            static_indices: 0,
        };
        let mut uniforms = ptr::null_mut();
        pass.attributes = span(&[]);
        assert!(!lumen_metal_pass(&mut ctx, &pass, &mut uniforms));
        assert!(uniforms.is_null());
        let overflow = Attribute { offset: 4, ..field };
        pass.attributes = span(std::slice::from_ref(&overflow));
        assert!(!lumen_metal_pass(&mut ctx, &pass, &mut uniforms));
        pass.attributes = span(std::slice::from_ref(&field));
        assert!(lumen_metal_pass(&mut ctx, &pass, &mut uniforms));
        assert!(!uniforms.is_null());
        let tint = uniforms.cast::<[f32; 4]>();
        unsafe { tint.write([1.; 4]) };
        assert!(lumen_metal_prepare(&mut ctx));
        assert!(ctx.graph.uploads.is_none());
        let frame = Frame {
            streams: span(&[]),
            indices: span(&[]),
            ranges: span(&[]),
            count: 3,
            instances: 1,
            active: [0; 13],
        };
        let mut out = Output::default();
        assert!(unsafe { lumen_metal_render(&mut ctx, &frame, 1, &[0.; 3], true, 0., &mut out) });
        assert_eq!((out.width, out.height), (64, 32));
        assert!(!out.pixels.is_null());
        let pixels = unsafe { std::slice::from_raw_parts(out.pixels.cast::<[u8; 4]>(), 64 * 32) };
        assert!(pixels.iter().all(|p| *p == [17, 53, 201, 255]));
        assert!(lumen_metal_wait(&mut ctx));
        unsafe { tint.write([1., 0., 1., 1.]) };
        assert!(unsafe { lumen_metal_render(&mut ctx, &frame, 1, &[0.; 3], true, 0., &mut out) });
        let pixels = unsafe { std::slice::from_raw_parts(out.pixels.cast::<[u8; 4]>(), 64 * 32) };
        assert!(pixels.iter().all(|p| *p == [17, 0, 201, 255]));
        let oversized = Frame { count: 4, ..frame };
        assert!(!unsafe {
            lumen_metal_render(&mut ctx, &oversized, 1, &[0.; 3], true, 0., &mut out)
        });
        let pixels = ctx.graph.images[1].pixels.clone().unwrap();
        lumen_metal_reset(&mut ctx, true);
        assert_eq!(ctx.retained.len(), 1);
        assert_eq!(lumen_metal_reuse(&mut ctx, &key), 0);
        assert!(Arc::ptr_eq(
            &pixels,
            ctx.graph.images[0].pixels.as_ref().unwrap()
        ));
        lumen_metal_reset(&mut ctx, false);
        assert_eq!(lumen_metal_reuse(&mut ctx, &key), u32::MAX);
    }

    #[test]
    fn multi_display_shares_textures_pipelines_samplers_and_static_buffers() {
        let mut samples = 1;
        let raw_a = unsafe { lumen_metal_create(ptr::null_mut(), &mut samples) };
        if raw_a.is_null() {
            return;
        }
        let raw_b = unsafe { lumen_metal_create(ptr::null_mut(), &mut samples) };
        assert!(!raw_b.is_null());
        let mut a = unsafe { Box::from_raw(raw_a) };
        let mut b = unsafe { Box::from_raw(raw_b) };
        assert_eq!(
            unsafe { lumen_metal_texture(&mut a, &TARGET, ptr::null(), ptr::null()) },
            0
        );
        assert_eq!(
            unsafe { lumen_metal_texture(&mut b, &TARGET, ptr::null(), ptr::null()) },
            0
        );
        let tile = Description {
            width: 1,
            height: 1,
            ..TARGET
        };
        let level_0 = Level {
            width: 1,
            height: 1,
            bytes: span(&[10, 20, 30, 255]),
        };
        let level_1 = Level {
            width: 1,
            height: 1,
            bytes: span(&[40, 50, 60, 255]),
        };
        let id0 = unsafe { lumen_metal_texture(&mut a, &tile, &level_0, ptr::null()) };
        let id1 = unsafe { lumen_metal_texture(&mut a, &tile, &level_1, ptr::null()) };
        assert_eq!((id0, id1), (1, 2));
        let source_key = span(b"pkg:999:/assets/materials/sprite.tex");
        let slot_ids = [id0, id1];
        assert!(lumen_metal_register_source(
            &mut a,
            &source_key,
            &span(&slot_ids)
        ));
        // Before display A prepares (and finishes GPU layout optimization), display B must not see it.
        let mut reused = [0u32; 4];
        assert_eq!(
            unsafe { lumen_metal_reuse_shared(&mut b, &source_key, reused.as_mut_ptr(), 4) },
            0
        );
        let vertices = [-1.0f32, -1., 3., -1., -1., 3.].map(f32::to_ne_bytes);
        let indices = [0u32, 1, 2].map(u32::to_ne_bytes);
        let stream = Stream {
            stride: 8,
            instanced: 0,
            immutable: 1,
            capacity: 24,
            bytes: span(vertices.as_flattened()),
        };
        let field = Attribute {
            location: 0,
            stream: 0,
            offset: 0,
            format: 2,
        };
        let sample_a = Sample {
            binding: 0,
            vertex: 0,
            fragment: 1,
            slot: 0,
            images: span(&slot_ids),
        };
        let vert = br#"#include <metal_stdlib>
            using namespace metal;
            struct In {float2 p [[attribute(0)]];};
            vertex float4 main0(In i [[stage_in]]) {return float4(i.p,0,1);}"#;
        let frag = br#"#include <metal_stdlib>
            using namespace metal;
            fragment float4 main0(texture2d<float,access::read> t [[texture(0)]]) {return t.read(uint2(0));}"#;
        let pass_a = Pass {
            vertex: span(vert),
            fragment: span(frag),
            streams: span(std::slice::from_ref(&stream)),
            attributes: span(std::slice::from_ref(&field)),
            samples: span(std::slice::from_ref(&sample_a)),
            uniform_size: 0,
            index_capacity: 12,
            indices: span(indices.as_flattened()),
            target: 0,
            load: 1,
            transparent: 0,
            sample_count: 1,
            blend: 0,
            alpha_write: 1,
            alpha_one: 0,
            cull: 0,
            depth: 0,
            clear_depth: 0,
            depth_test: 0,
            depth_write: 0,
            static_indices: 1,
        };
        let mut uniforms = ptr::null_mut();
        assert!(lumen_metal_pass(&mut a, &pass_a, &mut uniforms));
        assert!(lumen_metal_prepare(&mut a));
        // Now display B reuses both sprite slots without decoding, plus pipeline, sampler, and static buffers.
        assert_eq!(
            unsafe { lumen_metal_reuse_shared(&mut b, &source_key, reused.as_mut_ptr(), 4) },
            2
        );
        assert!(Arc::ptr_eq(
            a.graph.images[1].pixels.as_ref().unwrap(),
            b.graph.images[reused[0] as usize].pixels.as_ref().unwrap()
        ));
        assert!(Arc::ptr_eq(
            a.graph.images[2].pixels.as_ref().unwrap(),
            b.graph.images[reused[1] as usize].pixels.as_ref().unwrap()
        ));
        assert!(Arc::ptr_eq(
            &a.graph.images[1].sampler,
            &b.graph.images[reused[0] as usize].sampler
        ));
        let sample_b = Sample {
            images: span(&reused[..2]),
            ..sample_a
        };
        let pass_b = Pass {
            samples: span(std::slice::from_ref(&sample_b)),
            ..pass_a
        };
        assert!(lumen_metal_pass(&mut b, &pass_b, &mut uniforms));
        assert!(lumen_metal_prepare(&mut b));
        assert!(Arc::ptr_eq(&a.graph.draws[0].pipeline, &b.graph.draws[0].pipeline));
        assert!(ptr::eq(
            Retained::as_ptr(a.graph.draws[0].vertices[0].as_buffer()),
            Retained::as_ptr(b.graph.draws[0].vertices[0].as_buffer())
        ));
        assert!(ptr::eq(
            Retained::as_ptr(a.graph.draws[0].indices.as_ref().unwrap().as_buffer()),
            Retained::as_ptr(b.graph.draws[0].indices.as_ref().unwrap().as_buffer())
        ));
    }

    #[test]
    fn uniform_slab_packs_passes_and_dont_care_keeps_msaa_memoryless() {
        let mut samples = 4;
        let raw = unsafe { lumen_metal_create(ptr::null_mut(), &mut samples) };
        if raw.is_null() {
            return;
        }
        let mut ctx = unsafe { Box::from_raw(raw) };
        assert_eq!(
            unsafe { lumen_metal_texture(&mut ctx, &TARGET, ptr::null(), ptr::null()) },
            0
        );
        let vertices = [-1.0f32, -1., 3., -1., -1., 3.].map(f32::to_ne_bytes);
        let stream = Stream {
            stride: 8,
            instanced: 0,
            immutable: 1,
            capacity: 24,
            bytes: span(vertices.as_flattened()),
        };
        let field = Attribute {
            location: 0,
            stream: 0,
            offset: 0,
            format: 2,
        };
        let vert = br#"#include <metal_stdlib>
            using namespace metal;
            struct In {float2 p [[attribute(0)]];};
            vertex float4 main0(In i [[stage_in]]) {return float4(i.p,0,1);}"#;
        let frag = br#"#include <metal_stdlib>
            using namespace metal;
            fragment float4 main0(constant float4& color [[buffer(0)]]) {return color;}"#;
        let pass = |load| Pass {
            vertex: span(vert),
            fragment: span(frag),
            streams: span(std::slice::from_ref(&stream)),
            attributes: span(std::slice::from_ref(&field)),
            samples: span(&[]),
            uniform_size: 16,
            index_capacity: 0,
            indices: span(&[]),
            target: 0,
            load,
            transparent: 0,
            sample_count: samples,
            blend: 0,
            alpha_write: 1,
            alpha_one: 0,
            cull: 0,
            depth: 0,
            clear_depth: 0,
            depth_test: 0,
            depth_write: 0,
            static_indices: 0,
        };
        let mut u0 = ptr::null_mut();
        let mut u1 = ptr::null_mut();
        assert!(lumen_metal_pass(&mut ctx, &pass(2), &mut u0));
        assert!(lumen_metal_pass(&mut ctx, &pass(2), &mut u1));
        assert_eq!(ctx.graph.uniform_slabs.len(), 1);
        assert_eq!(unsafe { u1.offset_from(u0) }, 256);
        unsafe {
            u0.cast::<[f32; 4]>().write([1., 0., 0., 1.]);
            u1.cast::<[f32; 4]>().write([0., 0., 1., 1.]);
        }
        assert!(lumen_metal_prepare(&mut ctx));
        if samples > 1 && ctx.device.supportsFamily(MTLGPUFamily::Apple1) {
            assert_eq!(
                ctx.graph.images[0].multisample.as_ref().unwrap().storageMode(),
                MTLStorageMode::Memoryless
            );
        }
        let frames = [
            Frame {
                streams: span(&[]),
                indices: span(&[]),
                ranges: span(&[]),
                count: 3,
                instances: 1,
                active: [0; 13],
            },
            Frame {
                streams: span(&[]),
                indices: span(&[]),
                ranges: span(&[]),
                count: 3,
                instances: 1,
                active: [0; 13],
            },
        ];
        let mut out = Output::default();
        assert!(unsafe {
            lumen_metal_render(&mut ctx, frames.as_ptr(), frames.len(), &[0.; 3], true, 0., &mut out)
        });
        let pixels = unsafe { std::slice::from_raw_parts(out.pixels.cast::<[u8; 4]>(), 64 * 32) };
        assert!(pixels.iter().all(|p| *p == [0, 0, 255, 255]));
    }

    #[test]
    fn mirror_layer_registration_and_cache_trim_work() {
        let mut samples = 1;
        let raw = unsafe { lumen_metal_create(ptr::null_mut(), &mut samples) };
        if raw.is_null() {
            return;
        }
        let mut ctx = unsafe { Box::from_raw(raw) };
        let mirror = CAMetalLayer::new();
        mirror.setDevice(Some(&ctx.device));
        mirror.setPixelFormat(MTLPixelFormat::BGRA8Unorm);
        assert!(unsafe {
            lumen_metal_add_mirror(&ctx, 42, Retained::as_ptr(&mirror).cast_mut(), false, None, ptr::null_mut())
        });
        assert!(lumen_metal_set_mirror_paused(&ctx, 42, true));
        lumen_metal_set_leader_paused(&ctx, true);
        assert!(lumen_metal_remove_mirror(&ctx, 42));
        assert!(!lumen_metal_remove_mirror(&ctx, 42));
        lumen_metal_trim_caches();
        ctx.wait();
    }

    #[test]
    fn dead_offscreen_and_empty_load_passes_are_skipped_cleanly() {
        let mut samples = 1;
        let raw = unsafe { lumen_metal_create(ptr::null_mut(), &mut samples) };
        if raw.is_null() {
            return;
        }
        let mut ctx = unsafe { Box::from_raw(raw) };
        let rt = Description {
            width: 32,
            height: 32,
            format: 5,
            levels: 1,
            wrap_s: 0,
            wrap_t: 0,
            min_filter: 0,
            mag_filter: 0,
        };
        assert_eq!(
            unsafe { lumen_metal_texture(&mut ctx, &rt, ptr::null(), ptr::null()) },
            0
        );
        assert_eq!(
            unsafe { lumen_metal_texture(&mut ctx, &rt, ptr::null(), ptr::null()) },
            1
        );

        let vert = b"#include <metal_stdlib>
using namespace metal;
struct In { float2 pos [[attribute(0)]]; };
vertex float4 main0(In v [[stage_in]]) { return float4(v.pos, 0, 1); }";
        let frag_solid = b"#include <metal_stdlib>
using namespace metal;
fragment float4 main0() { return float4(0, 1, 0, 1); }";
        let frag_sample = b"#include <metal_stdlib>
using namespace metal;
fragment float4 main0(texture2d<half> t [[texture(0)]], sampler s [[sampler(0)]]) {
    return float4(t.sample(s, float2(0.5, 0.5)));
}";
        let vertices: [[f32; 2]; 3] = [[-1., -1.], [3., -1.], [-1., 3.]];
        let vbytes = unsafe { std::slice::from_raw_parts(vertices.as_ptr().cast::<u8>(), 24) };
        let stream = Stream {
            stride: 8,
            instanced: 0,
            immutable: 1,
            capacity: 24,
            bytes: span(vbytes),
        };
        let field = Attribute {
            location: 0,
            stream: 0,
            offset: 0,
            format: 2,
        };
        let offscreen_id = [1u32];
        let sample = Sample {
            binding: 0,
            vertex: 0,
            fragment: 1,
            slot: 0,
            images: span(&offscreen_id),
        };
        let make_pass = |target, load, frag: &[u8], samples_slice: &[Sample]| Pass {
            vertex: span(vert),
            fragment: span(frag),
            streams: span(std::slice::from_ref(&stream)),
            attributes: span(std::slice::from_ref(&field)),
            samples: span(samples_slice),
            uniform_size: 0,
            index_capacity: 0,
            indices: span(&[]),
            target,
            load,
            transparent: 0,
            sample_count: 1,
            blend: 0,
            alpha_write: 1,
            alpha_one: 0,
            cull: 0,
            depth: 0,
            clear_depth: 0,
            depth_test: 0,
            depth_write: 0,
            static_indices: 0,
        };
        let mut storage = ptr::null_mut();
        // Op 0: clear + draw offscreen target 1 (transient effect for layer A)
        assert!(lumen_metal_pass(&mut ctx, &make_pass(1, 1, frag_solid, &[]), &mut storage));
        // Op 1: clear target 0 + draw composite layer A sampling target 1
        assert!(lumen_metal_pass(&mut ctx, &make_pass(0, 1, frag_sample, std::slice::from_ref(&sample)), &mut storage));
        // Op 2: clear + draw offscreen target 1 (aliased transient effect for layer B)
        assert!(lumen_metal_pass(&mut ctx, &make_pass(1, 1, frag_solid, &[]), &mut storage));
        // Op 3: load target 0 + draw composite layer B sampling target 1
        assert!(lumen_metal_pass(&mut ctx, &make_pass(0, 0, frag_sample, std::slice::from_ref(&sample)), &mut storage));
        assert!(lumen_metal_prepare(&mut ctx));
        assert_eq!(ctx.graph.ops.len(), 5);

        let make_frame = |instances| Frame {
            streams: span(&[]),
            indices: span(&[]),
            ranges: span(&[]),
            count: 3,
            instances,
            active: [0; 13],
        };
        // Both composites culled: redundant prepended Clear (Op 0), offscreen A/B (Op 1, 3),
        // and empty Load pass (Op 4) are all skipped; Clear on target 0 (Op 2) still clears to red.
        let both_culled = [make_frame(1), make_frame(0), make_frame(1), make_frame(0)];
        assert_eq!(
            ctx.graph.compute_active_ops(&both_culled),
            vec![false, false, true, false, false]
        );
        let mut out = Output::default();
        assert!(unsafe {
            lumen_metal_render(
                &mut ctx,
                both_culled.as_ptr(),
                both_culled.len(),
                &[1., 0., 0.],
                true,
                0.,
                &mut out,
            )
        });
        let pixels = unsafe { std::slice::from_raw_parts(out.pixels.cast::<[u8; 4]>(), 32 * 32) };
        assert!(pixels.iter().all(|p| *p == [255, 0, 0, 255]));

        // Layer A live, layer B culled: Op 1 & Op 2 run; Op 0, Op 3 & empty Load Op 4 are skipped.
        let only_a = [make_frame(1), make_frame(1), make_frame(1), make_frame(0)];
        assert_eq!(
            ctx.graph.compute_active_ops(&only_a),
            vec![false, true, true, false, false]
        );
        assert!(unsafe {
            lumen_metal_render(
                &mut ctx,
                only_a.as_ptr(),
                only_a.len(),
                &[1., 0., 0.],
                true,
                0.,
                &mut out,
            )
        });
        let pixels = unsafe { std::slice::from_raw_parts(out.pixels.cast::<[u8; 4]>(), 32 * 32) };
        assert!(pixels.iter().all(|p| *p == [0, 255, 0, 255]));

        // Layer A culled, layer B live (reusing aliased target 1): Op 1 is skipped because Op 3 clears target 1.
        let only_b = [make_frame(1), make_frame(0), make_frame(1), make_frame(1)];
        assert_eq!(
            ctx.graph.compute_active_ops(&only_b),
            vec![false, false, true, true, true]
        );
        assert!(unsafe {
            lumen_metal_render(
                &mut ctx,
                only_b.as_ptr(),
                only_b.len(),
                &[1., 0., 0.],
                true,
                0.,
                &mut out,
            )
        });
        let pixels = unsafe { std::slice::from_raw_parts(out.pixels.cast::<[u8; 4]>(), 32 * 32) };
        assert!(pixels.iter().all(|p| *p == [0, 255, 0, 255]));
    }
}
