import Metal
import QuartzCore
import os

struct AuroraRenderer: Sendable {
    private struct Pipelines: Sendable {
        let queue: MTLCommandQueue
        let layout: MTLComputePipelineState
        let paint: MTLRenderPipelineState
        let blit: MTLRenderPipelineState
        let sampler: MTLSamplerState

        init?() async throws {
            guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.apple4) || device.supportsFamily(.mac2),
                  let queue = device.makeCommandQueue() else { return nil }
            let library = try await device.makeLibrary(source: source, options: nil)
            try Task.checkCancellation()
            guard let columns = library.makeFunction(name: "columns"),
                  let vertex = library.makeFunction(name: "skyVertex"),
                  let sky = library.makeFunction(name: "skyFragment"),
                  let blitVertex = library.makeFunction(name: "blitVertex"),
                  let blitFragment = library.makeFunction(name: "blitFragment") else { return nil }
            self.queue = queue
            layout = try await device.makeComputePipelineState(function: columns)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = sky
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            paint = try await device.makeRenderPipelineState(descriptor: descriptor)
            let blitDescriptor = MTLRenderPipelineDescriptor()
            blitDescriptor.vertexFunction = blitVertex
            blitDescriptor.fragmentFunction = blitFragment
            blitDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            blit = try await device.makeRenderPipelineState(descriptor: blitDescriptor)
            let samplerDescriptor = MTLSamplerDescriptor()
            samplerDescriptor.minFilter = .linear
            samplerDescriptor.magFilter = .linear
            samplerDescriptor.sAddressMode = .clampToEdge
            samplerDescriptor.tAddressMode = .clampToEdge
            guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }
            self.sampler = sampler
        }
    }

    private static let compiler = WallpaperRuntime.Installer()
    @MainActor private static var shared: Pipelines?
    private let pipelines: Pipelines
    var device: MTLDevice { pipelines.queue.device }

    @MainActor init?() async throws {
        if Self.shared == nil {
            try await Self.compiler.run {
                guard await Self.shared == nil else { return }
                let compiled = try await Pipelines()
                try Task.checkCancellation()
                await MainActor.run { Self.shared = compiled }
            }
        }
        try Task.checkCancellation()
        guard let compiled = Self.shared else { return nil }
        pipelines = compiled
    }

    // Share immutable star-grid buffers across displays with matching canvas dimensions.
    private final class StarGrid: Sendable {
        nonisolated(unsafe) let heads: MTLBuffer
        nonisolated(unsafe) let stars: MTLBuffer

        init?(device: MTLDevice, width: Int, height: Int) {
            let stride = (width + 7) / 8
            // Each of the 260 stars can touch at most four grid cells.
            var cells = [UInt16](repeating: 0, count: stride * ((height + 7) / 8))
            var points = [SIMD4<Float>.zero]
            let stars = (0..<260).flatMap { _ -> [Float] in
                let r = Float.random(in: 0..<1)
                return [.random(in: 0..<1), .random(in: 0..<0.78), r * r]
            }
            for i in 0..<260 {
                let x = stars[i * 3] * Float(width), y = stars[i * 3 + 1] * Float(height)
                let r = stars[i * 3 + 2], size = 1 + r * 1.6
                for row in (Int(y)/8)...(min(height-1, Int(y+size))/8) {
                    for column in (Int(x)/8)...(min(width-1, Int(x+size))/8) {
                        let index = row * stride + column
                        points.append(SIMD4(x, y, r, Float(cells[index])))
                        cells[index] = UInt16(points.count - 1)
                    }
                }
            }
            guard let heads = device.makeBuffer(bytes: cells, length: cells.count * 2),
                  let starList = device.makeBuffer(bytes: points, length: points.count * MemoryLayout<SIMD4<Float>>.stride)
            else { return nil }
            self.heads = heads
            self.stars = starList
        }
    }

    @MainActor private static let starGrids = NSMapTable<NSString, StarGrid>.strongToWeakObjects()

    // Each screen retains its own column scratch buffer and shares the read-only star grid.
    struct Canvas {
        let drawing = NSLock()
        let inFlight = OSAllocatedUnfairLock(initialState: 0)
        let columns: MTLBuffer
        private let grid: StarGrid
        var heads: MTLBuffer { grid.heads }
        var stars: MTLBuffer { grid.stars }

        @MainActor init?(device: MTLDevice, width: Int, height: Int) {
            guard width > 0, height > 0 else { return nil }
            let key = "\(device.registryID)-\(width)x\(height)" as NSString
            let grid: StarGrid
            if let existing = AuroraRenderer.starGrids.object(forKey: key) {
                grid = existing
            } else {
                guard let created = StarGrid(device: device, width: width, height: height) else { return nil }
                AuroraRenderer.starGrids.setObject(created, forKey: key)
                grid = created
            }
            guard let columns = device.makeBuffer(length: width * 5 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModePrivate)
            else { return nil }
            self.columns = columns
            self.grid = grid
        }
    }

    func makeSharedTarget(width: Int, height: Int) -> MTLTexture? {
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        return device.makeTexture(descriptor: descriptor)
    }

    func encode(to drawable: CAMetalDrawable, canvas: Canvas, time: Float, pointer: SIMD2<Float>, pulse: Float,
                bands: [Float], spectrum: Bool, interval: CFTimeInterval = 0,
                buffer existing: MTLCommandBuffer? = nil) -> MTLCommandBuffer? {
        let texture = drawable.texture
        guard let buffer = encodeSky(to: texture, canvas: canvas, time: time, pointer: pointer, pulse: pulse,
                                     bands: bands, spectrum: spectrum, buffer: existing) else { return nil }
        if interval > 0 { buffer.present(drawable, afterMinimumDuration: interval) }
        else { buffer.present(drawable) }
        return buffer
    }

    func encodeShared(to targets: [(drawable: CAMetalDrawable, interval: CFTimeInterval)],
                      sharedTarget: MTLTexture, canvas: Canvas, time: Float, pointer: SIMD2<Float>, pulse: Float,
                      bands: [Float], spectrum: Bool, buffer existing: MTLCommandBuffer? = nil) -> MTLCommandBuffer? {
        guard !targets.isEmpty,
              let buffer = encodeSky(to: sharedTarget, canvas: canvas, time: time, pointer: pointer, pulse: pulse,
                                     bands: bands, spectrum: spectrum, buffer: existing) else { return nil }
        for target in targets {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target.drawable.texture
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard let render = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            render.setRenderPipelineState(pipelines.blit)
            render.setFragmentTexture(sharedTarget, index: 0)
            render.setFragmentSamplerState(pipelines.sampler, index: 0)
            render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            render.endEncoding()
            if target.interval > 0 { buffer.present(target.drawable, afterMinimumDuration: target.interval) }
            else { buffer.present(target.drawable) }
        }
        return buffer
    }

    private func encodeSky(to texture: MTLTexture, canvas: Canvas, time: Float, pointer: SIMD2<Float>, pulse: Float,
                           bands: [Float], spectrum: Bool, buffer existing: MTLCommandBuffer? = nil) -> MTLCommandBuffer? {
        guard bands.count == 64, texture.width * 80 <= canvas.columns.length,
              ((texture.width+7)/8) * ((texture.height+7)/8) * 2 <= canvas.heads.length,
              let buffer = existing ?? pipelines.queue.makeCommandBuffer(),
              let compute = buffer.makeComputeCommandEncoder() else { return nil }
        var frame = SIMD8<Float>(Float(texture.width), Float(texture.height), time, pulse, pointer.x, pointer.y, spectrum ? 1 : 0, 0)
        compute.setBytes(&frame, length: MemoryLayout.size(ofValue: frame), index: 0)
        compute.setBytes(bands, length: 64 * MemoryLayout<Float>.stride, index: 1)
        compute.setBuffer(canvas.columns, offset: 0, index: 2)
        compute.setComputePipelineState(pipelines.layout)
        compute.dispatchThreads(MTLSizeMake(texture.width, 1, 1), threadsPerThreadgroup: MTLSizeMake(64, 1, 1))
        compute.endEncoding()
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let render = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        render.setRenderPipelineState(pipelines.paint)
        render.setFragmentBytes(&frame, length: MemoryLayout.size(ofValue: frame), index: 0)
        render.setFragmentBytes(bands, length: 64 * MemoryLayout<Float>.stride, index: 1)
        render.setFragmentBuffer(canvas.columns, offset: 0, index: 2)
        render.setFragmentBuffer(canvas.heads, offset: 0, index: 3)
        render.setFragmentBuffer(canvas.stars, offset: 0, index: 4)
        render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        render.endEncoding()
        return buffer
    }

    private static let source = #"""
    #include <metal_stdlib>
    using namespace metal;
    struct Frame { float2 size; float time, pulse; float2 pointer; float spectrum; };
    struct Column { float4 edge, slope, alpha; float3 y, invHeight; };
    float ridge(float x, float k, float px) {
        float s = x * 12 + k * 5 + (px - .5) * (k + 1) * .12;
        return .78 + k * .075 + .055 * sin(s) + .024 * sin(s * 2.22)
               + .011 * cos(s * 5.4) + .004 * sin(27 * s);
    }
    kernel void columns(uint x [[thread_position_in_grid]], constant Frame &f [[buffer(0)]],
                        constant float *bands [[buffer(1)]], device Column *cols [[buffer(2)]]) {
        float u = float(x & ~1u) / f.size.x, t = f.time;
        float a = bands[min(63u, uint(abs(2 * u - 1) * 64))];
        float cell = (float(x) + .5) * 420 / f.size.x;
        Column c;
        for (uint k=0; k<3; ++k) {
            float s = u * 6 + t * .42 + float(k) * 1.2 + f.pointer.x;
            float ripple = .062 * cos(s * 2.1 + t) + .024 * sin(s * 4 + f.pointer.y * 3 + t);
            c.y[k] = .57 + .052 * float(k) + .087 * sin(s) + ripple - .022 * a + .1 * (f.pointer.y - .5);
            c.invHeight[k] = 1 / (.42 + .11 * sin(s * 3) + .025 * sin(s * 46) + .15 * a);
            float ray = .76 + .12 * sin(s * 30 + t) + .1 * cos(s * 81 + t);
            c.alpha[k] = ray * (.39 + .22 * sin(s * 2 - t) + f.pulse * .32);
            float l = ridge(floor(cell)/420,k,f.pointer.x) * f.size.y;
            float r = ridge((floor(cell)+1)/420,k,f.pointer.x) * f.size.y;
            c.edge[k] = mix(l,r,fract(cell));
            c.slope[k] = 1 / (1 + abs(r-l) * 420 / f.size.x);
        }
        float3 start = c.edge.xyz - .5 / c.slope.xyz;
        c.edge.w = floor(min(start.x, min(start.y, start.z)));
        c.slope.w = c.edge.x + .5 / c.slope.x;
        float d = ((float(x)+.5)/f.size.x - .62) / .70;
        c.alpha.w = d*d;
        cols[x] = c;
    }
    half coverage(float2 p, float4 box) {
        float2 d = saturate(min(p-box.xy, box.zw-p) + .5);
        return half(d.x*d.y);
    }
    inline half ribbonWeight(half z) {
        z = saturate(z);
        return z < .7h ? (z < .48h ? z * (.13h/.48h) : .13h + (z-.48h) * (.32h/.22h)) :
               z < .79h ? .45h + (z-.7h) * (.46h/.09h) :
               z < .81h ? .91h - (z-.79h) * (.49h/.02h) :
               z < .87h ? .42h - (z-.81h) * (.34h/.06h) : (1.h-z) * (.08h/.13h);
    }
    struct BlitOut { float4 pos [[position]]; float2 uv; };
    vertex BlitOut blitVertex(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        float2 uv[3]  = { float2(0.0, 1.0),   float2(2.0, 1.0),  float2(0.0, -1.0) };
        return { float4(pos[vid], 0.0, 1.0), uv[vid] };
    }
    fragment half4 blitFragment(BlitOut in [[stage_in]],
                                texture2d<half> src [[texture(0)]],
                                sampler s [[sampler(0)]]) {
        return src.sample(s, in.uv);
    }
    vertex float4 skyVertex(uint vid [[vertex_id]]) {
        return float4(vid == 1 ? 3.0 : -1.0, vid == 2 ? 3.0 : -1.0, 0.0, 1.0);
    }
    fragment half4 skyFragment(float4 fragPos [[position]], constant Frame &f [[buffer(0)]],
                               constant float *bands [[buffer(1)]], device const Column *cols [[buffer(2)]],
                               device const ushort *heads [[buffer(3)]], device const float4 *stars [[buffer(4)]]) {
        uint2 xy = uint2(fragPos.xy);
        float2 p = fragPos.xy, uv = p / f.size;
        Column c = cols[xy.x];
        half3 color = half3(17,43,67);
        if (p.y < c.slope.w) {
            float dy = (uv.y - .8) / .80;
            float r = sqrt(c.alpha.w + dy*dy);
            half3 bg = mix(half3(66,118,132), half3(30,56,85), half(saturate(r / .38)));
            bg = mix(bg, half3(8,22,48), half(saturate((r - .38) / .38)));
            bg = mix(bg, half3(5,13,29), half(saturate((r - .76) / .24)));
            half glow = 0;
            uint head = heads[(xy.y/8)*((uint(f.size.x)+7)/8) + xy.x/8];
            while (head != 0) {
                float4 s = stars[head];
                half cov = coverage(p, float4(s.xy,s.xy+1+s.z*1.6));
                if (cov > 0.h) {
                    half a = half((.3+s.z*.46)*(.77+.23*sin(s.x/f.size.x*128 + f.time*3)));
                    glow += a * cov;
                }
                head = uint(s.w);
            }
            half3 z = half3(.8 + (uv.y - c.y) * c.invHeight);
            half3 a = half3(c.alpha.xyz) * half3(ribbonWeight(z.x), ribbonWeight(z.y), ribbonWeight(z.z));
            color = bg * saturate(1.h - glow - a.x - a.y - a.z) + half3(222,250,255) * glow
                  + half3(30,226,169) * a.x + half3(43,153,247) * a.y + half3(139,72,247) * a.z;
        }
        if (p.y >= c.edge.w) {
            half3 m = half3(saturate(.5 + (p.y - c.edge.xyz) * c.slope.xyz));
            color = mix(color,half3(17,43,67),m.x);
            color = mix(color,half3(11,27,50),m.y);
            color = mix(color,half3(5,15,33),m.z);
        }
        if (f.spectrum && uv.y > .85 && uv.y < .93) {
            float bar = (p.x - .5*f.size.x) / (.006*f.size.y) + 32;
            int j = clamp(int(round(bar - 1.f/6)),0,63);
            float2 pos = float2(.5*f.size.x + (j-32)*.006*f.size.y, .922*f.size.y);
            float4 box = float4(pos.x,pos.y-(.002+bands[j]*.058)*f.size.y,pos.x+.002*f.size.y,pos.y);
            color = mix(color,half3(164,255,241),coverage(p,box));
        }
        return half4(color / 255.h, 1.h);
    }
    """#
}
