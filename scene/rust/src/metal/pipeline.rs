use super::*;
use std::sync::LazyLock;

pub(super) struct SharedFunction(pub Object<dyn MTLFunction>);
unsafe impl Send for SharedFunction {}
unsafe impl Sync for SharedFunction {}

pub(super) struct SharedPipeline(pub Pipeline);
unsafe impl Send for SharedPipeline {}
unsafe impl Sync for SharedPipeline {}

pub(super) struct SharedDepthStencil(pub Object<dyn MTLDepthStencilState>);
unsafe impl Send for SharedDepthStencil {}
unsafe impl Sync for SharedDepthStencil {}

pub(super) struct SharedBuffer(pub Buffer);
unsafe impl Send for SharedBuffer {}
unsafe impl Sync for SharedBuffer {}

pub(super) enum BufferStorage {
    Mutable(Buffer),
    Shared(Arc<SharedBuffer>),
}

impl BufferStorage {
    pub fn as_buffer(&self) -> &Buffer {
        match self {
            Self::Mutable(b) => b,
            Self::Shared(b) => &b.0,
        }
    }

    pub fn as_mutable(&self) -> Option<&Buffer> {
        match self {
            Self::Mutable(b) => Some(b),
            Self::Shared(_) => None,
        }
    }
}

pub(super) struct Binding {
    pub index: usize,
    pub slot: usize,
    pub vertex: bool,
    pub fragment: bool,
    pub images: Vec<usize>,
}

pub(super) struct UniformSlice {
    pub slab: usize,
    pub offset: usize,
}

pub(super) struct Draw {
    pub pipeline: Arc<SharedPipeline>,
    pub depth: Option<Arc<SharedDepthStencil>>,
    pub cull: MTLCullMode,
    pub samples: Vec<Binding>,
    pub vertices: Vec<BufferStorage>,
    pub vertex_limit: usize,
    pub instance_limit: usize,
    pub indices: Option<BufferStorage>,
    pub uniforms: Option<UniformSlice>,
}

type FunctionKey = (u64, [u8; 32], String);
struct FunctionCache {
    clock: u64,
    entries: HashMap<FunctionKey, (u64, Arc<SharedFunction>)>,
}
const MAX_CACHED_FUNCTIONS: usize = 96;

pub(super) fn trim_function_cache() {
    if let Ok(mut cache) = FUNCTIONS.lock() {
        cache.entries.clear();
        cache.entries.shrink_to_fit();
    }
}

#[derive(Hash, Eq, PartialEq)]
struct PipelineKey {
    device: u64,
    vertex: [u8; 32],
    fragment: [u8; 32],
    streams: Vec<(u32, u32)>,
    attributes: Vec<Attribute>,
    format: usize,
    alpha_write: bool,
    blend: u32,
    alpha_one: bool,
    sample_count: u32,
    depth: bool,
}

type DepthKey = (u64, bool, bool);
type StaticBufferKey = (u64, usize, [u8; 32]);

static FUNCTIONS: LazyLock<Mutex<FunctionCache>> = LazyLock::new(|| {
    Mutex::new(FunctionCache {
        clock: 0,
        entries: HashMap::new(),
    })
});
static PIPELINES: LazyLock<Mutex<HashMap<PipelineKey, Weak<SharedPipeline>>>> =
    LazyLock::new(Default::default);
static DEPTH_STENCILS: LazyLock<Mutex<HashMap<DepthKey, Weak<SharedDepthStencil>>>> =
    LazyLock::new(Default::default);
static STATIC_BUFFERS: LazyLock<Mutex<HashMap<StaticBufferKey, Weak<SharedBuffer>>>> =
    LazyLock::new(Default::default);

pub(super) fn buffer(device: &Device, length: usize) -> Option<Buffer> {
    if length == 0 || length > device.maxBufferLength() {
        return None;
    }
    device.newBufferWithLength_options(length, MTLResourceOptions::StorageModeShared)
}

pub(super) fn write(buffer: &Buffer, data: &Bytes) -> Option<()> {
    if data.len == 0 {
        return Some(());
    }
    if data.len > buffer.length() {
        return None;
    }
    let bytes = data.get()?;
    // The previous command must finish before a shared buffer is reused.
    unsafe {
        ptr::copy_nonoverlapping(
            bytes.as_ptr(),
            buffer.contents().as_ptr().cast(),
            bytes.len(),
        )
    };
    Some(())
}

pub(super) fn write_indices(buffer: &Buffer, data: &Bytes, vertices: usize) -> Option<()> {
    let (indices, tail) = data.get()?.as_chunks::<4>();
    if !tail.is_empty()
        || indices
            .iter()
            .any(|&i| u32::from_ne_bytes(i) as usize >= vertices)
    {
        return None;
    }
    write(buffer, data)
}

pub(super) fn function(
    device: &Device,
    source: &str,
    name: &str,
) -> Option<Arc<SharedFunction>> {
    let key = (device.registryID(), sha256(source.as_bytes())?, name.to_owned());
    if let Ok(mut cache) = FUNCTIONS.lock() {
        let next_clock = cache.clock.wrapping_add(1);
        if let Some(entry) = cache.entries.get_mut(&key) {
            entry.0 = next_clock;
            let hit = entry.1.clone();
            cache.clock = next_clock;
            return Some(hit);
        }
    }
    let options = MTLCompileOptions::new();
    options.setLanguageVersion(MTLLanguageVersion::Version3_1);
    let library = device
        .newLibraryWithSource_options_error(&NSString::from_str(source), Some(&options))
        .ok()?;
    let created = Arc::new(SharedFunction(
        library.newFunctionWithName(&NSString::from_str(name))?,
    ));
    if let Ok(mut cache) = FUNCTIONS.lock() {
        cache.clock = cache.clock.wrapping_add(1);
        let stamp = cache.clock;
        if let Some(entry) = cache.entries.get_mut(&key) {
            entry.0 = stamp;
            return Some(entry.1.clone());
        }
        if cache.entries.len() >= MAX_CACHED_FUNCTIONS
            && let Some(oldest) = cache
                .entries
                .iter()
                .min_by_key(|(_, (used, _))| *used)
                .map(|(k, _)| k.clone())
        {
            cache.entries.remove(&oldest);
        }
        cache.entries.insert(key, (stamp, created.clone()));
    }
    Some(created)
}

fn shared_buffer(device: &Device, data: &Bytes) -> Option<Arc<SharedBuffer>> {
    let bytes = data.get()?;
    let key = (device.registryID(), bytes.len(), sha256(bytes)?);
    if let Some(live) = STATIC_BUFFERS.lock().ok()?.get(&key).and_then(Weak::upgrade) {
        return Some(live);
    }
    let created = buffer(device, bytes.len())?;
    write(&created, data)?;
    let shared = Arc::new(SharedBuffer(created));
    let mut cache = STATIC_BUFFERS.lock().ok()?;
    if let Some(live) = cache.get(&key).and_then(Weak::upgrade) {
        return Some(live);
    }
    cache.retain(|_, weak| weak.strong_count() != 0);
    cache.insert(key, Arc::downgrade(&shared));
    Some(shared)
}

fn depth_stencil(device: &Device, depth_test: bool, depth_write: bool) -> Option<Arc<SharedDepthStencil>> {
    let effective_write = depth_write && depth_test;
    let key = (device.registryID(), depth_test, effective_write);
    if let Some(live) = DEPTH_STENCILS.lock().ok()?.get(&key).and_then(Weak::upgrade) {
        return Some(live);
    }
    let desc = MTLDepthStencilDescriptor::new();
    if depth_test {
        desc.setDepthCompareFunction(MTLCompareFunction::LessEqual);
    }
    desc.setDepthWriteEnabled(effective_write);
    let created = Arc::new(SharedDepthStencil(
        device.newDepthStencilStateWithDescriptor(&desc)?,
    ));
    let mut cache = DEPTH_STENCILS.lock().ok()?;
    if let Some(live) = cache.get(&key).and_then(Weak::upgrade) {
        return Some(live);
    }
    cache.retain(|_, weak| weak.strong_count() != 0);
    cache.insert(key, Arc::downgrade(&created));
    Some(created)
}

impl Pass {
    fn pipeline(&self, device: &Device, format: MTLPixelFormat) -> Option<Arc<SharedPipeline>> {
        let streams = self.streams.get()?;
        if streams.is_empty() || streams.len() > 30 {
            return None;
        }
        let attributes = self.attributes.get()?;
        let vertex_bytes = self.vertex.get()?;
        let fragment_bytes = self.fragment.get()?;
        let mut sorted_attrs = attributes.to_vec();
        sorted_attrs.sort_unstable_by_key(|a| (a.location, a.stream, a.offset, a.format));
        let key = PipelineKey {
            device: device.registryID(),
            vertex: sha256(vertex_bytes)?,
            fragment: sha256(fragment_bytes)?,
            streams: streams.iter().map(|s| (s.stride, u32::from(s.instanced != 0))).collect(),
            attributes: sorted_attrs,
            format: format.0,
            alpha_write: self.alpha_write != 0,
            blend: self.blend,
            alpha_one: self.alpha_one != 0,
            sample_count: self.sample_count,
            depth: self.depth != 0,
        };
        if let Some(live) = PIPELINES.lock().ok()?.get(&key).and_then(Weak::upgrade) {
            return Some(live);
        }
        let descriptor = MTLRenderPipelineDescriptor::new();
        let shader = |bytes: &[u8]| function(device, std::str::from_utf8(bytes).ok()?, "main0");
        let vertex = shader(vertex_bytes)?;
        descriptor.setVertexFunction(Some(&vertex.0));
        descriptor.setFragmentFunction(Some(&shader(fragment_bytes)?.0));
        let vertices = MTLVertexDescriptor::new();
        for (i, stream) in streams.iter().enumerate() {
            if !(4..=2048).contains(&stream.stride) || stream.stride % 4 != 0 {
                return None;
            }
            // Buffer 0 holds the std140 uniform block in both shader stages.
            let layout = unsafe { vertices.layouts().objectAtIndexedSubscript(i + 1) };
            unsafe { layout.setStride(stream.stride as usize) };
            if stream.instanced != 0 {
                layout.setStepFunction(MTLVertexStepFunction::PerInstance);
            }
        }
        let mut seen = 0u32;
        for attribute in attributes {
            let stream = streams.get(attribute.stream as usize)?;
            let bit = 1u32.checked_shl(attribute.location)?;
            let (format, width) = match attribute.format {
                1 => (MTLVertexFormat::Float, 4),
                2 => (MTLVertexFormat::Float2, 8),
                3 => (MTLVertexFormat::Float3, 12),
                4 => (MTLVertexFormat::Float4, 16),
                5 => (MTLVertexFormat::Int, 4),
                6 => (MTLVertexFormat::Int2, 8),
                7 => (MTLVertexFormat::Int3, 12),
                8 => (MTLVertexFormat::Int4, 16),
                9 => (MTLVertexFormat::UInt, 4),
                10 => (MTLVertexFormat::UInt2, 8),
                11 => (MTLVertexFormat::UInt3, 12),
                12 => (MTLVertexFormat::UInt4, 16),
                _ => return None,
            };
            if attribute.location >= 31
                || seen & bit != 0
                || attribute.offset % 4 != 0
                || attribute.offset.checked_add(width)? > stream.stride
            {
                return None;
            }
            seen |= bit;
            let field = unsafe {
                vertices
                    .attributes()
                    .objectAtIndexedSubscript(attribute.location as usize)
            };
            field.setFormat(format);
            unsafe {
                field.setBufferIndex(attribute.stream as usize + 1);
                field.setOffset(attribute.offset as usize);
            }
        }
        // Some materials declare optional attributes that the compiled variant never reads.
        if let Some(inputs) = vertex.0.stageInputAttributes() {
            for i in 0..inputs.count() {
                let input = inputs.objectAtIndex(i);
                if input.isActive()
                    && (input.attributeIndex() >= 31 || seen & (1 << input.attributeIndex()) == 0)
                {
                    return None;
                }
            }
        }
        descriptor.setVertexDescriptor(Some(&vertices));
        let color = unsafe { descriptor.colorAttachments().objectAtIndexedSubscript(0) };
        color.setPixelFormat(format);
        if self.alpha_write == 0 {
            color.setWriteMask(MTLColorWriteMask::All - MTLColorWriteMask::Alpha);
        }
        if self.blend == 1 || self.blend == 2 {
            let dst = if self.blend == 1 {
                MTLBlendFactor::OneMinusSourceAlpha
            } else {
                MTLBlendFactor::One
            };
            color.setBlendingEnabled(true);
            color.setSourceRGBBlendFactor(MTLBlendFactor::SourceAlpha);
            color.setDestinationRGBBlendFactor(dst);
            color.setSourceAlphaBlendFactor(if self.alpha_one != 0 {
                MTLBlendFactor::One
            } else {
                MTLBlendFactor::SourceAlpha
            });
            color.setDestinationAlphaBlendFactor(dst);
        }
        descriptor.setRasterSampleCount(self.sample_count as usize);
        descriptor.setAlphaToCoverageEnabled(self.blend == 3);
        if self.depth != 0 {
            descriptor.setDepthAttachmentPixelFormat(MTLPixelFormat::Depth32Float);
        }
        let created = Arc::new(SharedPipeline(
            device
                .newRenderPipelineStateWithDescriptor_error(&descriptor)
                .ok()?,
        ));
        let mut cache = PIPELINES.lock().ok()?;
        if let Some(live) = cache.get(&key).and_then(Weak::upgrade) {
            return Some(live);
        }
        cache.retain(|_, weak| weak.strong_count() != 0);
        cache.insert(key, Arc::downgrade(&created));
        Some(created)
    }

    fn draw(
        &self,
        device: &Device,
        images: &[Image],
        uniform_slabs: &mut Vec<UniformSlab>,
    ) -> Option<(Draw, *mut u8)> {
        let target = images.get(self.target as usize)?;
        let pipeline = self.pipeline(device, target.format)?;
        let depth = if self.depth != 0 {
            Some(depth_stencil(device, self.depth_test != 0, self.depth_write != 0)?)
        } else {
            None
        };
        let mut samples = Vec::new();
        for sample in self.samples.get()? {
            let ids = sample.images.get()?;
            if sample.slot >= 13
                || sample.binding >= 16
                || ids.is_empty()
                || ids
                    .iter()
                    .any(|&id| id == self.target || id as usize >= images.len())
            {
                return None;
            }
            samples.push(Binding {
                index: sample.binding as usize,
                slot: sample.slot as usize,
                vertex: sample.vertex != 0,
                fragment: sample.fragment != 0,
                images: ids.iter().map(|&id| id as usize).collect(),
            });
        }
        let mut vertices = Vec::new();
        let mut vertex_limit = usize::MAX;
        let mut instance_limit = usize::MAX;
        for stream in self.streams.get()? {
            let capacity = stream.capacity / stream.stride as usize;
            if stream.instanced == 0 {
                vertex_limit = vertex_limit.min(capacity);
            } else {
                instance_limit = instance_limit.min(capacity);
            }
            let storage = if stream.immutable != 0
                && stream.bytes.len > 0
                && stream.bytes.len == stream.capacity
            {
                BufferStorage::Shared(shared_buffer(device, &stream.bytes)?)
            } else {
                let vertex = buffer(device, stream.capacity)?;
                write(&vertex, &stream.bytes)?;
                BufferStorage::Mutable(vertex)
            };
            vertices.push(storage);
        }
        let indices = if self.index_capacity > 0 {
            let (chunks, tail) = self.indices.get()?.as_chunks::<4>();
            if !tail.is_empty()
                || chunks
                    .iter()
                    .any(|&i| u32::from_ne_bytes(i) as usize >= vertex_limit)
            {
                return None;
            }
            let storage = if self.static_indices != 0
                && self.indices.len > 0
                && self.indices.len == self.index_capacity
            {
                BufferStorage::Shared(shared_buffer(device, &self.indices)?)
            } else {
                let index = buffer(device, self.index_capacity)?;
                write(&index, &self.indices)?;
                BufferStorage::Mutable(index)
            };
            Some(storage)
        } else {
            None
        };
        let (uniforms, uniform_ptr) = if self.uniform_size > 0 {
            // Pack per-draw constant blocks into shared 64 KiB slabs (256 B aligned)
            // so scenes do not pin a separate 16 KiB Apple Silicon VM page per pass.
            let aligned = self.uniform_size.checked_add(255)? & !255;
            if aligned == 0 || aligned > device.maxBufferLength() {
                return None;
            }
            let (slab_index, offset) = if let Some((idx, slab)) = uniform_slabs
                .iter_mut()
                .enumerate()
                .find(|(_, s)| s.buffer.length().saturating_sub(s.used) >= aligned)
            {
                let offset = slab.used;
                slab.used += aligned;
                (idx, offset)
            } else {
                const DEFAULT_SLAB: usize = 64 * 1024;
                let capacity = aligned.max(DEFAULT_SLAB);
                let created = buffer(device, capacity)?;
                let idx = uniform_slabs.len();
                uniform_slabs.push(UniformSlab {
                    buffer: created,
                    used: aligned,
                });
                (idx, 0)
            };
            let base = uniform_slabs[slab_index].buffer.contents().as_ptr().cast::<u8>();
            let slice_ptr = unsafe { base.add(offset) };
            unsafe { ptr::write_bytes(slice_ptr, 0, self.uniform_size) };
            (
                Some(UniformSlice {
                    slab: slab_index,
                    offset,
                }),
                slice_ptr,
            )
        } else {
            (None, ptr::null_mut())
        };
        let cull = match self.cull {
            0 => MTLCullMode::None,
            1 => MTLCullMode::Front,
            2 => MTLCullMode::Back,
            _ => return None,
        };
        Some((
            Draw {
                pipeline,
                depth,
                cull,
                samples,
                vertices,
                vertex_limit,
                instance_limit,
                indices,
                uniforms,
            },
            uniform_ptr,
        ))
    }
}

impl Graph {
    fn add_pass(&mut self, device: &Device, pass: &Pass) -> Option<*mut u8> {
        if !matches!(pass.sample_count, 1 | 2 | 4 | 8)
            || !device.supportsTextureSampleCount(pass.sample_count as usize)
        {
            return None;
        }
        let load = match pass.load {
            0 => LoadOp::Load,
            1 => LoadOp::Clear,
            2 => LoadOp::DontCare,
            _ => return None,
        };
        let target = pass.target as usize;
        let image = self.images.get_mut(target)?;
        if image.pixels.is_some() || (image.samples != 0 && image.samples != pass.sample_count) {
            return None;
        }
        image.samples = pass.sample_count;
        let (draw, uniform_ptr) = pass.draw(device, &self.images, &mut self.uniform_slabs)?;
        let start = self.draws.len();
        self.draws.push(draw);
        let depth = pass.depth != 0;
        let clear_depth = depth && pass.clear_depth != 0;
        if let Some(Op::Render {
            target: last,
            draws,
            depth: prev_depth,
            ..
        }) = self.ops.last_mut()
            && *last == target
            && *prev_depth == depth
            && load == LoadOp::Load
            && !clear_depth
        {
            draws.end += 1;
        } else {
            self.ops.push(Op::Render {
                target,
                draws: start..start + 1,
                load,
                transparent: pass.transparent != 0,
                depth,
                clear_depth,
            });
        }
        Some(uniform_ptr)
    }
}

#[unsafe(no_mangle)]
pub(super) extern "C" fn lumen_metal_pass(
    ctx: &mut Context,
    pass: &Pass,
    uniforms: &mut *mut u8,
) -> bool {
    *uniforms = ptr::null_mut();
    autoreleasepool(|_| {
        let Some(ptr) = ctx.graph.add_pass(&ctx.device, pass) else {
            return false;
        };
        *uniforms = ptr;
        true
    })
}

#[unsafe(no_mangle)]
pub(super) extern "C" fn lumen_metal_copy(ctx: &mut Context, src: u32, dst: u32) -> bool {
    let graph = &mut ctx.graph;
    let (src, dst) = (src as usize, dst as usize);
    let (Some(a), Some(b)) = (graph.images.get(src), graph.images.get(dst)) else {
        return false;
    };
    if src == dst || b.pixels.is_some() || a.format != b.format || a.desc.size() != b.desc.size() {
        return false;
    }
    graph.ops.push(Op::Copy { src, dst });
    true
}
