use super::*;
use std::sync::{LazyLock, OnceLock};

type FrameProbe = extern "C" fn(*const c_void, *const c_void);
static FRAME_PROBE: OnceLock<FrameProbe> = OnceLock::new();

#[unsafe(no_mangle)]
extern "C" fn lumen_metal_observe(probe: Option<FrameProbe>) {
    if let Some(probe) = probe {
        let _ = FRAME_PROBE.set(probe);
    }
}

const PRESENT: &str = r#"
#include <metal_stdlib>
using namespace metal;
struct Corner { float4 position [[position]]; float2 uv; };
vertex Corner vertexMain(uint i [[vertex_id]]) {
    float2 uv = float2(i == 1 ? 2.0 : 0.0, i == 2 ? 2.0 : 0.0);
    return {float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv};
}
fragment half4 fragmentMain(Corner p [[stage_in]], texture2d<half> scene [[texture(0)]]) {
    constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);
    return scene.sample(linearClamp, p.uv);
}"#;

static PRESENT_PIPELINES: LazyLock<Mutex<HashMap<u64, Weak<SharedPipeline>>>> =
    LazyLock::new(Default::default);

fn present_pipeline(device: &Device) -> Option<Arc<SharedPipeline>> {
    let key = device.registryID();
    if let Some(live) = PRESENT_PIPELINES.lock().ok()?.get(&key).and_then(Weak::upgrade) {
        return Some(live);
    }
    let desc = MTLRenderPipelineDescriptor::new();
    desc.setVertexFunction(Some(&function(device, PRESENT, "vertexMain")?.0));
    desc.setFragmentFunction(Some(&function(device, PRESENT, "fragmentMain")?.0));
    unsafe { desc.colorAttachments().objectAtIndexedSubscript(0) }
        .setPixelFormat(MTLPixelFormat::BGRA8Unorm);
    let created = Arc::new(SharedPipeline(
        device
            .newRenderPipelineStateWithDescriptor_error(&desc)
            .ok()?,
    ));
    let mut cache = PRESENT_PIPELINES.lock().ok()?;
    if let Some(live) = cache.get(&key).and_then(Weak::upgrade) {
        return Some(live);
    }
    cache.retain(|_, weak| weak.strong_count() != 0);
    cache.insert(key, Arc::downgrade(&created));
    Some(created)
}

type Encoder = ProtocolObject<dyn MTLRenderCommandEncoder>;

struct EncoderState {
    pipeline: *const c_void,
    cull: Option<MTLCullMode>,
    depth: *const c_void,
    uniform_slab: Option<usize>,
    vertex_buffers: [*const c_void; 8],
    frag_textures: [*const c_void; 16],
    frag_samplers: [*const c_void; 16],
    vert_textures: [*const c_void; 16],
    vert_samplers: [*const c_void; 16],
}

impl Default for EncoderState {
    fn default() -> Self {
        Self {
            pipeline: ptr::null(),
            cull: None,
            depth: ptr::null(),
            uniform_slab: None,
            vertex_buffers: [ptr::null(); 8],
            frag_textures: [ptr::null(); 16],
            frag_samplers: [ptr::null(); 16],
            vert_textures: [ptr::null(); 16],
            vert_samplers: [ptr::null(); 16],
        }
    }
}

impl Draw {
    fn sync_dynamic(&self, frame: &Frame) -> Option<()> {
        // Keep hidden dynamic meshes up to date, without binding or copying unused uniforms.
        let streams = frame.streams.get()?;
        if !streams.is_empty() && streams.len() != self.vertices.len() {
            return None;
        }
        for (vertex, stream) in self.vertices.iter().zip(streams) {
            if stream.len > 0 {
                write(vertex.as_mutable()?, stream)?;
            }
        }
        if let Some(indices) = &self.indices {
            if frame.indices.len > 0 {
                write_indices(indices.as_mutable()?, &frame.indices, self.vertex_limit)?;
            }
        } else if frame.count > self.vertex_limit {
            return None;
        }
        if frame.instances > self.instance_limit {
            return None;
        }
        Some(())
    }

    fn encode(
        &self,
        encoder: &Encoder,
        images: &[Image],
        uniform_slabs: &[UniformSlab],
        frame: &Frame,
        state: &mut EncoderState,
    ) -> Option<()> {
        self.sync_dynamic(frame)?;
        if frame.instances == 0 || frame.count == 0 {
            return Some(());
        }
        let pipeline_ptr = Retained::as_ptr(&self.pipeline.0).cast();
        if state.pipeline != pipeline_ptr {
            encoder.setRenderPipelineState(&self.pipeline.0);
            state.pipeline = pipeline_ptr;
        }
        if state.cull != Some(self.cull) {
            encoder.setCullMode(self.cull);
            state.cull = Some(self.cull);
        }
        if let Some(depth) = &self.depth {
            let depth_ptr = Retained::as_ptr(&depth.0).cast();
            if state.depth != depth_ptr {
                encoder.setDepthStencilState(Some(&depth.0));
                state.depth = depth_ptr;
            }
        }
        if let Some(uniforms) = &self.uniforms {
            if state.uniform_slab == Some(uniforms.slab) {
                unsafe {
                    encoder.setVertexBufferOffset_atIndex(uniforms.offset, 0);
                    encoder.setFragmentBufferOffset_atIndex(uniforms.offset, 0);
                }
            } else {
                let slab = &uniform_slabs.get(uniforms.slab)?.buffer;
                unsafe {
                    encoder.setVertexBuffer_offset_atIndex(Some(slab), uniforms.offset, 0);
                    encoder.setFragmentBuffer_offset_atIndex(Some(slab), uniforms.offset, 0);
                }
                state.uniform_slab = Some(uniforms.slab);
            }
        }
        for (i, vertex) in self.vertices.iter().enumerate() {
            let buf = vertex.as_buffer();
            let buf_ptr = Retained::as_ptr(buf).cast();
            if i < state.vertex_buffers.len() {
                if state.vertex_buffers[i] != buf_ptr {
                    unsafe { encoder.setVertexBuffer_offset_atIndex(Some(buf), 0, i + 1) };
                    state.vertex_buffers[i] = buf_ptr;
                }
            } else {
                unsafe { encoder.setVertexBuffer_offset_atIndex(Some(buf), 0, i + 1) };
            }
        }
        for binding in &self.samples {
            let active = frame.active[binding.slot] as usize;
            let image = &images[*binding
                .images
                .get(active)
                .or_else(|| binding.images.first())?];
            let texture = image.texture()?;
            let tex_ptr = Retained::as_ptr(texture).cast();
            let sam_ptr = Retained::as_ptr(&image.sampler.0).cast();
            unsafe {
                if binding.vertex {
                    if state.vert_textures[binding.index] != tex_ptr {
                        encoder.setVertexTexture_atIndex(Some(texture), binding.index);
                        state.vert_textures[binding.index] = tex_ptr;
                    }
                    if state.vert_samplers[binding.index] != sam_ptr {
                        encoder.setVertexSamplerState_atIndex(Some(&image.sampler.0), binding.index);
                        state.vert_samplers[binding.index] = sam_ptr;
                    }
                }
                if binding.fragment {
                    if state.frag_textures[binding.index] != tex_ptr {
                        encoder.setFragmentTexture_atIndex(Some(texture), binding.index);
                        state.frag_textures[binding.index] = tex_ptr;
                    }
                    if state.frag_samplers[binding.index] != sam_ptr {
                        encoder.setFragmentSamplerState_atIndex(Some(&image.sampler.0), binding.index);
                        state.frag_samplers[binding.index] = sam_ptr;
                    }
                }
            }
        }
        if let Some(indices) = &self.indices {
            let indices = indices.as_buffer();
            let draw = |first: usize, count: usize| {
                if first.checked_add(count)? > indices.length() / 4 {
                    return None;
                }
                unsafe {
                    encoder.drawIndexedPrimitives_indexCount_indexType_indexBuffer_indexBufferOffset_instanceCount(
                        MTLPrimitiveType::Triangle, count, MTLIndexType::UInt32, indices, first*4, frame.instances);
                }
                Some(())
            };
            let ranges = frame.ranges.get()?;
            if ranges.is_empty() {
                draw(0, frame.count)?;
            }
            for &[first, count] in ranges {
                draw(first as usize, count as usize)?;
            }
        } else {
            unsafe {
                encoder.drawPrimitives_vertexStart_vertexCount_instanceCount(
                    MTLPrimitiveType::TriangleStrip,
                    0,
                    frame.count,
                    frame.instances,
                )
            };
        }
        Some(())
    }
}

impl Graph {
    fn direct_target(&self) -> Option<usize> {
        // A final full-size copy can present its source if nothing else needs that texture.
        let (earlier, id) = match self.ops.as_slice() {
            [earlier @ .., Op::Render { target: 0, .. }] => (earlier, 0),
            [
                earlier @ ..,
                Op::Render {
                    target,
                    load: LoadOp::Clear,
                    ..
                },
                Op::Copy { src, dst: 0 },
            ] if target == src && self.images[*src].desc.levels == 1 => (earlier, *src),
            _ => return None,
        };
        let used = earlier.iter().any(|op| match *op {
            Op::Render { target, .. } => target == id,
            Op::Copy { src, dst } => src == id || dst == id,
        }) || self
            .draws
            .iter()
            .flat_map(|d| &d.samples)
            .any(|s| s.images.contains(&id));
        (!used).then_some(id)
    }

    fn prepare(
        &mut self,
        device: &Device,
        fallback_queue: &Object<dyn MTLCommandQueue>,
        surface: bool,
    ) -> Option<()> {
        // Complete batched GPU layout optimizations and retire the upload queue's scratch memory
        // before allocating render attachments.
        flush_uploads(self, device, fallback_queue)?;
        self.ops.last()?;
        self.direct = self.direct_target();
        if self.direct == Some(0) {
            if let Some(Op::Render { load, .. }) = self.ops.last_mut() {
                *load = LoadOp::Clear;
            }
        } else {
            if self.direct.is_some() {
                self.ops.pop();
            }
            if !matches!(
                self.ops.first(),
                Some(Op::Render {
                    target: 0,
                    load: LoadOp::Clear,
                    ..
                })
            ) {
                self.ops.insert(
                    0,
                    Op::Render {
                        target: 0,
                        draws: 0..0,
                        load: LoadOp::Clear,
                        transparent: false,
                        depth: false,
                        clear_depth: false,
                    },
                );
            }
        }
        if surface {
            self.present = Some(present_pipeline(device)?);
        }
        let tiled = device.supportsFamily(MTLGPUFamily::Apple1);
        for (id, image) in self.images.iter_mut().enumerate() {
            if image.pixels.is_some() {
                continue;
            }
            if !surface || self.direct != Some(id) {
                image.allocate_color(device)?;
            }
            // A later load (including next frame's first pass) needs persistent samples.
            let mut color_local = tiled;
            let mut depth_local = tiled;
            let mut has_depth = false;
            for op in &self.ops {
                if let Op::Render {
                    target,
                    load,
                    depth,
                    clear_depth,
                    ..
                } = op
                    && *target == id
                {
                    color_local &= *load != LoadOp::Load;
                    has_depth |= *depth;
                    depth_local &= !*depth || *clear_depth;
                }
            }
            let attachment = |format, local| {
                let mode = if local {
                    MTLStorageMode::Memoryless
                } else {
                    MTLStorageMode::Private
                };
                image.desc.texture(device, format, image.samples, mode)
            };
            if image.samples > 1 {
                image.multisample = Some(attachment(image.format, color_local)?);
            }
            if has_depth {
                image.depth = Some(attachment(MTLPixelFormat::Depth32Float, depth_local)?);
            }
        }
        // Identify render targets that are read or loaded before being fully cleared/copied so
        // cross-frame feedback and persistent targets are never pruned by per-frame dead-pass culling.
        let mut cross_frame_live = vec![false; self.images.len()];
        let mut written = vec![false; self.images.len()];
        for op in &self.ops {
            match op {
                Op::Copy { src, dst } => {
                    if !written[*src] {
                        cross_frame_live[*src] = true;
                    }
                    written[*dst] = true;
                }
                Op::Render {
                    target,
                    draws,
                    load,
                    depth,
                    clear_depth,
                    ..
                } => {
                    if (*load == LoadOp::Load || (*depth && !*clear_depth)) && !written[*target] {
                        cross_frame_live[*target] = true;
                    }
                    for draw in &self.draws[draws.clone()] {
                        for binding in &draw.samples {
                            for &img in &binding.images {
                                if !written[img] {
                                    cross_frame_live[img] = true;
                                }
                            }
                        }
                    }
                    if *load == LoadOp::Clear && (!*depth || *clear_depth) {
                        written[*target] = true;
                    }
                }
            }
        }
        self.cross_frame_live = cross_frame_live;
        Some(())
    }

    pub(super) fn compute_active_ops(&self, frames: &[Frame]) -> Vec<bool> {
        let final_output = self.direct.unwrap_or(0);
        let mut needed = self.cross_frame_live.clone();
        if let Some(slot) = needed.get_mut(final_output) {
            *slot = true;
        }
        let mut active_ops = vec![false; self.ops.len()];
        for (idx, op) in self.ops.iter().enumerate().rev() {
            match op {
                Op::Copy { src, dst } => {
                    if needed.get(*dst).copied().unwrap_or(true) {
                        active_ops[idx] = true;
                        needed[*dst] = false;
                        if let Some(slot) = needed.get_mut(*src) {
                            *slot = true;
                        }
                    }
                }
                Op::Render {
                    target,
                    draws,
                    load,
                    depth,
                    clear_depth,
                    ..
                } => {
                    let any_draw = draws
                        .clone()
                        .any(|i| frames[i].instances > 0 && frames[i].count > 0);
                    let target_needed = needed.get(*target).copied().unwrap_or(true);
                    let run = target_needed
                        && (any_draw || *load == LoadOp::Clear || (*depth && *clear_depth));
                    if run {
                        active_ops[idx] = true;
                        if *load == LoadOp::Clear && (!*depth || *clear_depth) {
                            needed[*target] = false;
                        }
                        for i in draws.clone() {
                            if frames[i].instances == 0 || frames[i].count == 0 {
                                continue;
                            }
                            for binding in &self.draws[i].samples {
                                let active = frames[i].active[binding.slot] as usize;
                                if let Some(&img) = binding
                                    .images
                                    .get(active)
                                    .or_else(|| binding.images.first())
                                    && let Some(slot) = needed.get_mut(img)
                                {
                                    *slot = true;
                                }
                            }
                        }
                    }
                }
            }
        }
        active_ops
    }

    fn encode(
        &self,
        command: &Command,
        frames: &[Frame],
        screen: &Texture,
        background: MTLClearColor,
    ) -> Option<()> {
        if frames.len() != self.draws.len() {
            return None;
        }
        let active_ops = self.compute_active_ops(frames);
        for (idx, op) in self.ops.iter().enumerate() {
            if !active_ops[idx] {
                if let Op::Render { draws, .. } = op {
                    draws
                        .clone()
                        .try_for_each(|i| self.draws[i].sync_dynamic(&frames[i]))?;
                }
                continue;
            }
            match op {
                Op::Copy { src, dst } => {
                    let a = &self.images[*src];
                    let b = &self.images[*dst];
                    let blit = command.blitCommandEncoder()?;
                    unsafe {
                        blit.copyFromTexture_sourceSlice_sourceLevel_sourceOrigin_sourceSize_toTexture_destinationSlice_destinationLevel_destinationOrigin(
                            a.texture()?, 0, 0, ORIGIN, a.desc.size(), b.texture()?, 0, 0, ORIGIN);
                    }
                    if b.desc.levels > 1 {
                        blit.generateMipmapsForTexture(b.texture()?);
                    }
                    blit.endEncoding();
                }
                Op::Render {
                    target,
                    draws,
                    load,
                    transparent,
                    depth,
                    clear_depth,
                } => {
                    let image = &self.images[*target];
                    let color_texture = if self.direct == Some(*target) {
                        screen
                    } else {
                        image.texture()?
                    };
                    let pass = MTLRenderPassDescriptor::renderPassDescriptor();
                    let color = unsafe { pass.colorAttachments().objectAtIndexedSubscript(0) };
                    if let Some(msaa) = &image.multisample {
                        color.setTexture(Some(msaa));
                        color.setResolveTexture(Some(color_texture));
                        color.setStoreAction(if msaa.storageMode() == MTLStorageMode::Memoryless {
                            MTLStoreAction::MultisampleResolve
                        } else {
                            MTLStoreAction::StoreAndMultisampleResolve
                        });
                    } else {
                        color.setTexture(Some(color_texture));
                        color.setStoreAction(MTLStoreAction::Store);
                    }
                    color.setLoadAction(match *load {
                        LoadOp::Clear => MTLLoadAction::Clear,
                        LoadOp::Load => MTLLoadAction::Load,
                        LoadOp::DontCare => MTLLoadAction::DontCare,
                    });
                    if *load == LoadOp::Clear {
                        color.setClearColor(if *transparent {
                            MTLClearColor {
                                red: 0.,
                                green: 0.,
                                blue: 0.,
                                alpha: 0.,
                            }
                        } else {
                            background
                        });
                    }
                    if *depth {
                        let attachment = pass.depthAttachment();
                        let texture = image.depth.as_deref()?;
                        attachment.setTexture(Some(texture));
                        attachment.setClearDepth(1.);
                        attachment.setLoadAction(if *clear_depth {
                            MTLLoadAction::Clear
                        } else {
                            MTLLoadAction::Load
                        });
                        attachment.setStoreAction(
                            if texture.storageMode() == MTLStorageMode::Memoryless {
                                MTLStoreAction::DontCare
                            } else {
                                MTLStoreAction::Store
                            },
                        );
                    }
                    let encoder = command.renderCommandEncoderWithDescriptor(&pass)?;
                    encoder.setFrontFacingWinding(MTLWinding::CounterClockwise);
                    let mut state = EncoderState::default();
                    let result = draws.clone().try_for_each(|i| {
                        self.draws[i].encode(
                            &encoder,
                            &self.images,
                            &self.uniform_slabs,
                            &frames[i],
                            &mut state,
                        )
                    });
                    encoder.endEncoding();
                    result?;
                }
            }
        }
        Some(())
    }
}

#[unsafe(no_mangle)]
pub(super) extern "C" fn lumen_metal_prepare(ctx: &mut Context) -> bool {
    ctx.retained.clear();
    ctx.retained_pixels.clear();
    autoreleasepool(|_| {
        ctx.graph
            .prepare(&ctx.device, &ctx.queue, ctx.layer.is_some())
            .is_some()
    })
}

impl Context {
    fn submit(
        &mut self,
        frames: &[Frame],
        background: &[f32; 3],
        capture: bool,
        presentation_time: f64,
        out: &mut Output,
    ) -> Option<()> {
        // The host must retire the last frame before writing any shared uniforms.
        if self.pending.is_some() {
            return None;
        }
        let graph = &mut self.graph;
        let size = graph.images.first()?.desc.size();
        let leader_present = self.layer.is_some() && !self.leader_paused.load(Ordering::Acquire);
        let active_mirrors: Vec<(u32, Retained<CAMetalLayer>)> = self
            .mirrors
            .lock()
            .ok()
            .map(|mirrors| {
                mirrors
                    .iter()
                    .filter(|m| !m.paused)
                    .map(|m| (m.id, m.layer.clone()))
                    .collect()
            })
            .unwrap_or_default();
        let has_mirrors = !active_mirrors.is_empty();
        if self.layer.is_some() && !leader_present && !has_mirrors && !capture {
            return Some(());
        }
        let drawable = if leader_present {
            self.layer.as_ref().and_then(|layer| layer.nextDrawable())
        } else {
            None
        };
        let surface = drawable.as_ref().map(|d| d.texture());
        if self.layer.is_some() && leader_present && surface.is_none() && !has_mirrors && !capture {
            return Some(());
        }
        let output = graph.direct.unwrap_or(0);
        let direct = graph.direct.is_some()
            && !capture
            && !has_mirrors
            && leader_present
            && surface
                .as_ref()
                .is_some_and(|s| s.width() == size.width && s.height() == size.height);
        // A desktop snapshot must not pin two full-size buffers during normal playback.
        if !capture {
            graph.readback = None;
        }
        if direct {
            graph.images[output].pixels = None;
        }
        let target = if direct {
            surface.as_ref()?
        } else {
            graph.images[output].allocate_color(&self.device)?;
            graph.images[output].texture()?
        };
        let command = self.queue.commandBuffer()?;
        graph.encode(
            &command,
            frames,
            target,
            MTLClearColor {
                red: background[0] as f64,
                green: background[1] as f64,
                blue: background[2] as f64,
                alpha: 1.,
            },
        )?;
        let row = size.width * 4;
        let length = row * size.height;
        if capture {
            if graph.readback.is_none() {
                graph.readback = Some(buffer(&self.device, length)?);
            }
            let blit = command.blitCommandEncoder()?;
            unsafe {
                blit.copyFromTexture_sourceSlice_sourceLevel_sourceOrigin_sourceSize_toBuffer_destinationOffset_destinationBytesPerRow_destinationBytesPerImage(
                    target, 0, 0, ORIGIN, size, graph.readback.as_ref()?, 0, row, length);
            }
            blit.endEncoding();
        }
        let encode_present = |dst_tex: &Texture| -> Option<()> {
            let pass = MTLRenderPassDescriptor::renderPassDescriptor();
            let color = unsafe { pass.colorAttachments().objectAtIndexedSubscript(0) };
            color.setTexture(Some(dst_tex));
            color.setLoadAction(MTLLoadAction::DontCare);
            color.setStoreAction(MTLStoreAction::Store);
            let encoder = command.renderCommandEncoderWithDescriptor(&pass)?;
            encoder.setRenderPipelineState(&graph.present.as_ref()?.0);
            unsafe {
                encoder.setFragmentTexture_atIndex(Some(target), 0);
                encoder.drawPrimitives_vertexStart_vertexCount(
                    MTLPrimitiveType::Triangle,
                    0,
                    3,
                );
            }
            encoder.endEncoding();
            Some(())
        };
        if let Some(drawable) = drawable {
            if !direct {
                encode_present(surface.as_ref()?)?;
            }
            if let Some(probe) = FRAME_PROBE.get() {
                probe(
                    Retained::as_ptr(&command).cast(),
                    Retained::as_ptr(&drawable).cast(),
                );
            }
            let drawable = ProtocolObject::from_ref(&*drawable);
            if direct && presentation_time.is_finite() && presentation_time > 0.0 {
                command.presentDrawable_atTime(drawable, presentation_time);
            } else {
                command.presentDrawable(drawable);
            }
        }
        let mut presented_mirrors = Vec::new();
        for (mirror_id, mirror_layer) in &active_mirrors {
            if let Some(mirror_drawable) = mirror_layer.nextDrawable() {
                let mirror_tex = mirror_drawable.texture();
                encode_present(&mirror_tex)?;
                if let Some(probe) = FRAME_PROBE.get() {
                    probe(
                        Retained::as_ptr(&command).cast(),
                        Retained::as_ptr(&mirror_drawable).cast(),
                    );
                }
                let drawable = ProtocolObject::from_ref(&*mirror_drawable);
                command.presentDrawable(drawable);
                presented_mirrors.push(*mirror_id);
            }
        }
        command.commit();
        if !presented_mirrors.is_empty()
            && let Ok(mirrors) = self.mirrors.lock()
        {
            for id in presented_mirrors {
                if let Some(mirror) = mirrors.iter().find(|m| m.id == id)
                    && let Some(wake) = mirror.wake
                {
                    wake(mirror.wake_ctx);
                }
            }
        }
        out.width = size.width as u32;
        out.height = size.height as u32;
        if capture || self.layer.is_none() {
            command.waitUntilCompleted();
            if command.status() != MTLCommandBufferStatus::Completed {
                return None;
            }
            out.texture = Retained::as_ptr(target).cast();
            out.queue = Retained::as_ptr(&self.queue).cast();
            if capture {
                let data = graph.readback.as_ref()?.contents().as_ptr().cast::<u8>();
                if target.pixelFormat() == MTLPixelFormat::BGRA8Unorm {
                    let pixels = unsafe {
                        std::slice::from_raw_parts_mut(data.cast::<[u8; 4]>(), length / 4)
                    };
                    for rgba in pixels {
                        rgba.swap(0, 2);
                    }
                }
                out.pixels = data;
            }
        } else {
            self.pending = Some(command);
        }
        Some(())
    }
}

#[unsafe(no_mangle)]
pub(super) unsafe extern "C" fn lumen_metal_render(
    ctx: &mut Context,
    frames: *const Frame,
    count: usize,
    background: &[f32; 3],
    capture: bool,
    presentation_time: f64,
    out: &mut Output,
) -> bool {
    autoreleasepool(|_| {
        let input = Span {
            ptr: frames,
            len: count,
        };
        input
            .get()
            .and_then(|frames| ctx.submit(frames, background, capture, presentation_time, out))
            .is_some()
    })
}
