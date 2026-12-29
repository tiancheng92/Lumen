import AppKit
import SwiftUI
import Metal
import QuartzCore
import os

private struct AuroraMotion {
    var target = SIMD2<Float>(repeating: 0.5)
    var pointer = SIMD2<Float>(repeating: 0.5)
    var pulse: Float = 0
    var bands = [Float](repeating: 0, count: 64)
    var spectrum = false
    var hasSignal = false
    var phase: Double = 0
    var rate = CAFrameRateRange.default
    var interactiveUntil: CFTimeInterval = 0

    func encode(_ renderer: AuroraRenderer, _ canvas: AuroraRenderer.Canvas, to drawable: CAMetalDrawable,
                interval: CFTimeInterval = 0, buffer: MTLCommandBuffer? = nil) -> MTLCommandBuffer? {
        renderer.encode(to: drawable, canvas: canvas, time: Float(phase), pointer: pointer, pulse: pulse,
                        bands: bands, spectrum: spectrum, interval: interval, buffer: buffer)
    }

    func encodeShared(_ renderer: AuroraRenderer, _ canvas: AuroraRenderer.Canvas,
                      to targets: [(drawable: CAMetalDrawable, interval: CFTimeInterval)],
                      sharedTarget: MTLTexture, buffer: MTLCommandBuffer? = nil) -> MTLCommandBuffer? {
        renderer.encodeShared(to: targets, sharedTarget: sharedTarget, canvas: canvas, time: Float(phase),
                              pointer: pointer, pulse: pulse, bands: bands, spectrum: spectrum, buffer: buffer)
    }

    mutating func advance(_ elapsed: CFTimeInterval?) {
        let steps = elapsed.map { Float($0 * 20) } ?? 1
        if pointer != target {
            pointer += (target - pointer) * (1 - pow(0.91, steps))
            let delta = target - pointer
            if delta.x * delta.x + delta.y * delta.y < 1e-8 { pointer = target }
        }
        if pulse > 0 {
            pulse *= pow(0.92, steps)
            if pulse < 1e-5 { pulse = 0 }
        }
        // All wave periods repeat at 500 full turns.
        if let elapsed { phase = (phase + elapsed / 4.1).truncatingRemainder(dividingBy: 1000 * .pi) }
    }
}

// ProMotion can deliver 120 callbacks per second for a 90 FPS request.
struct AuroraFramePacing {
    private var next: CFTimeInterval = 0
    let callbacks: CAFrameRateRange
    let interval: CFTimeInterval
    let drawableCount: Int

    init(rate: CAFrameRateRange, canGroup: Bool, interactive: Bool) {
        // Above 60 FPS, batching increases WindowServer's compositing cost.
        let paired = canGroup && (rate.maximum == 30 || rate.maximum == 60)
        drawableCount = paired ? 3 : 2
        let hz = rate.maximum / 2
        callbacks = paired && !interactive ? CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz) : rate
        interval = paired && !interactive ? 1 / Double(rate.maximum) : 0
    }

    mutating func frameCount(at time: CFTimeInterval, screenFPS: Float) -> Int {
        if callbacks.maximum < screenFPS && !accepts(time, maximum: callbacks.maximum) { return 0 }
        return interval > 0 ? 2 : 1
    }

    private mutating func accepts(_ timestamp: CFTimeInterval, maximum: Float) -> Bool {
        guard timestamp + 0.0005 >= next else { return false }
        let interval = 1 / Double(maximum)
        next = (timestamp - next < interval ? next : timestamp) + interval
        return true
    }
}

private final class AuroraMirrorBox: @unchecked Sendable {
    let surface: CAMetalLayer
    let drawing: NSLock
    init(_ surface: CAMetalLayer, _ drawing: NSLock) {
        self.surface = surface
        self.drawing = drawing
    }
}

// Keep drawable acquisition off AppKit's run loop. The link belongs to this thread after start().
private final class AuroraPlayback: Thread, @unchecked Sendable {
    private let renderer: AuroraRenderer
    private let canvas: AuroraRenderer.Canvas
    private let surface: CAMetalLayer
    private let motion: OSAllocatedUnfairLock<AuroraMotion>
    private let followers = OSAllocatedUnfairLock(initialState: [AuroraMirrorBox]())
    private var sharedTarget: MTLTexture?
    private var link: CADisplayLink!
    private let screenFPS: Float
    private let canGroup: Bool
    private var pacing = AuroraFramePacing(rate: .default, canGroup: false, interactive: false)
    private var previous: CFTimeInterval?
    private let lock = NSLock()
    private var loop: CFRunLoop?
    private var stopped = false

    @MainActor init(screen: NSScreen, canGroup: Bool, surface: CAMetalLayer, renderer: AuroraRenderer,
                    canvas: AuroraRenderer.Canvas, motion: OSAllocatedUnfairLock<AuroraMotion>) {
        self.surface = surface
        self.renderer = renderer
        self.canvas = canvas
        self.motion = motion
        screenFPS = Float(screen.maximumFramesPerSecond)
        self.canGroup = canGroup
        super.init()
        name = "Lumen Aurora"
        qualityOfService = .userInitiated
        link = screen.displayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = motion.withLock { $0.rate }
    }

    func setFollowers(_ targets: [(CAMetalLayer, NSLock)]) {
        let boxes = targets.map { AuroraMirrorBox($0.0, $0.1) }
        followers.withLock { $0 = boxes }
    }

    override func main() {
        defer {
            link.invalidate()
            lock.withLock { loop = nil }
        }
        lock.withLock { loop = CFRunLoopGetCurrent() }
        link.add(to: .current, forMode: .default)
        while !lock.withLock({ stopped }) {
            if !autoreleasepool(invoking: { RunLoop.current.run(mode: .default, before: .distantFuture) }) { break }
        }
    }

    func stop() {
        lock.withLock {
            stopped = true
            if let loop {
                CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
                CFRunLoopWakeUp(loop)
            }
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        // A newly resumed thread must not compete with the last tick for two drawables.
        guard canvas.drawing.try() else { return }
        defer { canvas.drawing.unlock() }
        let requested = motion.withLock {
            AuroraFramePacing(rate: $0.rate, canGroup: canGroup, interactive: $0.hasSignal || $0.interactiveUntil > now)
        }
        if requested.callbacks != pacing.callbacks || requested.interval != pacing.interval {
            pacing = requested
            link.preferredFrameRateRange = pacing.callbacks
        }
        if let previous, now <= previous + 0.0005 { return }
        let count = pacing.frameCount(at: now, screenFPS: screenFPS)
        // Both frames in a batch need a drawable before its command buffer can be committed.
        let inFlight = canvas.inFlight
        guard count > 0, inFlight.withLock({ pending in
            guard pending + count <= 2 else { return false }
            pending += count
            return true
        }) else { return }
        var buffer: MTLCommandBuffer?
        let mirrorTargets = followers.withLock { $0 }
        if mirrorTargets.isEmpty { sharedTarget = nil }
        var lockedMirrors = [AuroraMirrorBox]()
        lockedMirrors.reserveCapacity(mirrorTargets.count)
        for mirror in mirrorTargets {
            if mirror.drawing.try() { lockedMirrors.append(mirror) }
        }
        defer { for mirror in lockedMirrors { mirror.drawing.unlock() } }
        for index in 0..<count {
            // Finish presenting acquired drawables even if playback stops mid-pair.
            guard !lock.withLock({ stopped }), let drawable = surface.nextDrawable() else { break }
            let last = previous ?? link.timestamp
            let timestamp = max(last, now + Double(index) * pacing.interval)
            let frame = motion.withLock { state in
                state.advance(timestamp - last)
                return state
            }
            var extraDrawables: [(drawable: CAMetalDrawable, interval: CFTimeInterval)] = []
            if !lockedMirrors.isEmpty {
                extraDrawables.reserveCapacity(lockedMirrors.count + 1)
                extraDrawables.append((drawable, pacing.interval))
                for mirror in lockedMirrors {
                    if let d = mirror.surface.nextDrawable() {
                        extraDrawables.append((d, pacing.interval))
                    }
                }
            }
            let encoded: MTLCommandBuffer?
            if extraDrawables.count > 1 {
                let w = drawable.texture.width, h = drawable.texture.height
                if sharedTarget == nil || sharedTarget?.width != w || sharedTarget?.height != h {
                    sharedTarget = renderer.makeSharedTarget(width: w, height: h)
                }
                if let target = sharedTarget {
                    encoded = frame.encodeShared(renderer, canvas, to: extraDrawables,
                                                 sharedTarget: target, buffer: buffer)
                } else {
                    encoded = frame.encode(renderer, canvas, to: drawable, interval: pacing.interval, buffer: buffer)
                }
            } else {
                encoded = frame.encode(renderer, canvas, to: drawable, interval: pacing.interval, buffer: buffer)
            }
            guard let encoded else { break }
            previous = timestamp
            buffer = encoded
        }
        guard let buffer else { inFlight.withLock { $0 -= count }; return }
        buffer.addCompletedHandler { _ in inFlight.withLock { $0 -= count } }
        buffer.commit()
    }
}

@MainActor
final class AuroraView: NSView {
    private static let activeViews = NSHashTable<AuroraView>.weakObjects()
    private let renderer: AuroraRenderer
    private var canvas: AuroraRenderer.Canvas?
    private let surface = CAMetalLayer()
    private let caption = CALayer()
    private let screen: NSScreen
    private let preview: Bool
    private let canGroup: Bool
    private var syncAcrossDisplays: Bool
    private var pausedState = true
    private weak var mirrorLeader: AuroraView?
    private var rateChange: Task<Void, Never>?
    private var requestedLimit = WallpaperPlan.defaultFrameRateLimit
    private let motion = OSAllocatedUnfairLock(initialState: AuroraMotion())
    private var playback: AuroraPlayback?
    private var timer: Timer?
    var reducedMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var bands: [Float] { motion.withLock { $0.bands } }
    var hasSignal: Bool { motion.withLock { $0.hasSignal } }
    var isMirrorFollower: Bool { mirrorLeader != nil }
    var hasActivePlayback: Bool { playback != nil }

    private var minute = -1
    var weather = "" { didSet { if weather != oldValue { refreshCaption() } } }
    var denied = false { didSet { if denied != oldValue { refreshCaption() } } }

    init(screen: NSScreen, renderer: AuroraRenderer, previewSize: CGSize? = nil, syncAcrossDisplays: Bool = false) {
        preview = previewSize != nil
        canGroup = !preview && [60, 120].contains(screen.maximumFramesPerSecond)
        self.syncAcrossDisplays = !preview && syncAcrossDisplays
        self.screen = screen
        self.renderer = renderer
        super.init(frame: CGRect(origin: .zero, size: previewSize ?? screen.frame.size))
        surface.device = renderer.device
        surface.pixelFormat = .bgra8Unorm
        surface.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        surface.isOpaque = true
        surface.framebufferOnly = true
        setFrameRateLimit(WallpaperPlan.defaultFrameRateLimit)
        layer = surface
        wantsLayer = true
        surface.addSublayer(caption)
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit { setPaused(true) }

    static func canvasSize(_ points: CGSize, scale: CGFloat) -> CGSize {
        let ratio = min(1.5, scale, 1920 / max(points.width, points.height))
        return CGSize(width: (points.width * ratio).rounded(), height: (points.height * ratio).rounded())
    }

    static func frameRateRange(for maximumFPS: Int, limit: Int = WallpaperPlan.defaultFrameRateLimit) -> CAFrameRateRange {
        let hz = Float(min(maximumFPS > 0 ? maximumFPS : 60, max(1, limit), 120))
        return CAFrameRateRange(minimum: min(60, hz), maximum: hz, preferred: hz)
    }

    func setSyncAcrossDisplays(_ enabled: Bool) {
        let next = !preview && enabled
        guard syncAcrossDisplays != next else { return }
        syncAcrossDisplays = next
        if !pausedState { Self.rebalanceMirrors() }
    }

    func setFrameRateLimit(_ limit: Int) {
        rateChange?.cancel()
        rateChange = nil
        requestedLimit = limit
        let rate = Self.frameRateRange(for: screen.maximumFramesPerSecond, limit: preview ? min(30, limit) : limit)
        let count = AuroraFramePacing(rate: rate, canGroup: canGroup, interactive: false).drawableCount
        // Resize the layer only between submissions. Never wait behind nextDrawable on AppKit.
        if let canvas {
            guard canvas.drawing.try() else {
                rateChange = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(4)) } catch { return }
                    if !Task.isCancelled { self?.setFrameRateLimit(limit) }
                }
                return
            }
            if surface.maximumDrawableCount != count { surface.maximumDrawableCount = count }
            canvas.drawing.unlock()
        } else if surface.maximumDrawableCount != count {
            surface.maximumDrawableCount = count
        }
        motion.withLock { $0.rate = rate }
        if !pausedState && syncAcrossDisplays { Self.rebalanceMirrors() }
    }

    private func desiredDrawableCount() -> Int {
        let rate = Self.frameRateRange(for: screen.maximumFramesPerSecond, limit: preview ? min(30, requestedLimit) : requestedLimit)
        return AuroraFramePacing(rate: rate, canGroup: canGroup, interactive: false).drawableCount
    }

    private static func canMirror(follower: AuroraView, from leader: AuroraView) -> Bool {
        guard follower !== leader,
              follower.syncAcrossDisplays, leader.syncAcrossDisplays,
              !follower.preview, !leader.preview,
              !follower.pausedState, !leader.pausedState,
              !follower.reducedMotion, !leader.reducedMotion,
              follower.canvas != nil, leader.canvas != nil,
              follower.renderer.device.registryID == leader.renderer.device.registryID,
              follower.requestedLimit == leader.requestedLimit,
              follower.screen.maximumFramesPerSecond <= leader.screen.maximumFramesPerSecond else { return false }
        let lw = leader.surface.drawableSize.width, lh = leader.surface.drawableSize.height
        let fw = follower.surface.drawableSize.width, fh = follower.surface.drawableSize.height
        guard lw > 0, lh > 0, fw > 0, fh > 0, fw <= lw, fh <= lh else { return false }
        let la = lw / lh, fa = fw / fh
        return abs(la - fa) <= 0.005 * max(la, fa)
    }

    private static func rebalanceMirrors() {
        let live = activeViews.allObjects.filter { !$0.pausedState && !$0.preview }
        let candidates = live.sorted { lhs, rhs in
            let la = lhs.surface.drawableSize.width * lhs.surface.drawableSize.height
            let ra = rhs.surface.drawableSize.width * rhs.surface.drawableSize.height
            if la != ra { return la > ra }
            return lhs.screen.maximumFramesPerSecond > rhs.screen.maximumFramesPerSecond
        }
        var leaders = [AuroraView]()
        var followersByLeader = [ObjectIdentifier: [AuroraView]]()
        var leaderForFollower = [ObjectIdentifier: AuroraView]()

        for view in candidates {
            if view.syncAcrossDisplays, !view.reducedMotion, view.canvas != nil,
               let leader = leaders.first(where: { canMirror(follower: view, from: $0) }) {
                followersByLeader[ObjectIdentifier(leader), default: []].append(view)
                leaderForFollower[ObjectIdentifier(view)] = leader
            } else {
                leaders.append(view)
            }
        }

        // Stop follower playbacks first so leaders never race on follower drawables.
        for view in candidates {
            if let leader = leaderForFollower[ObjectIdentifier(view)] {
                view.playback?.setFollowers([])
                view.playback?.stop()
                view.playback = nil
                view.mirrorLeader = leader
                let needed = max(leader.desiredDrawableCount(), view.desiredDrawableCount())
                if view.surface.maximumDrawableCount != needed,
                   let canvas = view.canvas, canvas.drawing.try() {
                    view.surface.maximumDrawableCount = needed
                    canvas.drawing.unlock()
                }
                view.syncTimer()
            }
        }

        for view in candidates where leaderForFollower[ObjectIdentifier(view)] == nil {
            let wasFollower = view.mirrorLeader != nil
            if let oldLeader = view.mirrorLeader {
                let phase = oldLeader.motion.withLock { $0.phase }
                view.motion.withLock { $0.phase = phase }
            }
            view.mirrorLeader = nil
            let needed = view.desiredDrawableCount()
            if view.playback == nil, view.surface.maximumDrawableCount != needed,
               let canvas = view.canvas, canvas.drawing.try() {
                view.surface.maximumDrawableCount = needed
                canvas.drawing.unlock()
            }
            if !view.reducedMotion, let canvas = view.canvas {
                if view.playback == nil {
                    view.playback = AuroraPlayback(screen: view.screen, canGroup: view.canGroup,
                                                   surface: view.surface, renderer: view.renderer,
                                                   canvas: canvas, motion: view.motion)
                    view.playback?.start()
                }
                let attached = (followersByLeader[ObjectIdentifier(view)] ?? []).compactMap { peer -> (CAMetalLayer, NSLock)? in
                    guard let peerCanvas = peer.canvas else { return nil }
                    return (peer.surface, peerCanvas.drawing)
                }
                view.playback?.setFollowers(attached)
            } else {
                view.playback?.stop()
                view.playback = nil
            }
            if wasFollower || view.timer == nil { view.syncTimer() }
        }
    }

    private func syncTimer() {
        timer?.invalidate()
        timer = nil
        guard !pausedState else { return }
        let animated = playback != nil || mirrorLeader != nil
        if !animated || !preview {
            let slow = !animated
            let clock = Timer(fire: slow ? Date.now.addingTimeInterval(1) : Self.nextMinute(after: .now),
                              interval: slow ? 1 : 60, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated { self.tick() }
            }
            if !slow { clock.tolerance = 0.1 }
            RunLoop.main.add(clock, forMode: .common)
            timer = clock
        }
    }

    func prepare() async -> Bool {
        surface.drawableSize = Self.canvasSize(bounds.size, scale: screen.backingScaleFactor)
        let size = surface.drawableSize
        canvas = AuroraRenderer.Canvas(device: renderer.device, width: Int(size.width), height: Int(size.height))
        updateCaption(.now)
        guard let first = stillFrame() else { return false }
        return await withCheckedContinuation { completion in
            first.addCompletedHandler { completion.resume(returning: $0.status == .completed) }
            first.commit()
        }
    }

    func setPaused(_ paused: Bool) {
        rateChange?.cancel()
        rateChange = nil
        pausedState = paused
        playback?.setFollowers([])
        playback?.stop()
        playback = nil
        mirrorLeader = nil
        timer?.invalidate()
        timer = nil
        let center = NSWorkspace.shared.notificationCenter
        let change = NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
        center.removeObserver(self, name: change, object: nil)
        NotificationCenter.default.removeObserver(self, name: .NSSystemClockDidChange, object: nil)
        NotificationCenter.default.removeObserver(self, name: .NSSystemTimeZoneDidChange, object: nil)
        if paused {
            Self.activeViews.remove(self)
            Self.rebalanceMirrors()
            return
        }
        setFrameRateLimit(requestedLimit)
        center.addObserver(self, selector: #selector(motionChanged), name: change, object: nil)
        if !preview {
            Self.activeViews.add(self)
            for name in [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(clockChanged), name: name, object: nil)
            }
            Self.rebalanceMirrors()
        } else {
            if !reducedMotion, let canvas {
                playback = AuroraPlayback(screen: screen, canGroup: canGroup, surface: surface, renderer: renderer, canvas: canvas, motion: motion)
                playback?.start()
            }
            syncTimer()
        }
        refreshCaption()
    }

    func point(at target: SIMD2<Float>) {
        motion.withLock { $0.target = target; $0.interactiveUntil = CACurrentMediaTime() + 0.25 }
        mirrorLeader?.point(at: target)
    }

    func flash() {
        motion.withLock { $0.pulse = 1; $0.interactiveUntil = CACurrentMediaTime() + 0.25 }
        mirrorLeader?.flash()
    }

    func clearAudio() {
        motion.withLock {
            $0.bands = Array(repeating: 0, count: 64)
            $0.spectrum = false
            $0.hasSignal = false
        }
        mirrorLeader?.clearAudio()
    }

    func audio(_ levels: [Float]) {
        guard levels.count == 64 || levels.count == 128 else { return }
        motion.withLock { state in
            if levels.count == 64 { state.bands = levels }
            else { for i in state.bands.indices { state.bands[i] = (levels[i] + levels[i + 64]) * 0.5 } }
            state.spectrum = true
            state.hasSignal = state.bands.contains { $0 > 0 }
        }
        mirrorLeader?.audio(levels)
    }

    @objc private func motionChanged() {
        if reducedMotion != (playback == nil && mirrorLeader == nil) { setPaused(false) }
    }

    static func nextMinute(after now: Date) -> Date {
        Date(timeIntervalSince1970: (floor(now.timeIntervalSince1970 / 60) + 1) * 60)
    }

    @objc nonisolated private func clockChanged() {
        Task { @MainActor [weak self] in
            guard let self, let timer else { return }
            if playback != nil || mirrorLeader != nil { timer.fireDate = Self.nextMinute(after: .now) }
            refreshCaption()
        }
    }

    private func refreshCaption() {
        minute = -1
        if timer != nil { updateCaption(.now) }
    }

    private func tick() {
        updateCaption(.now)
        if playback == nil && mirrorLeader == nil { stillFrame()?.commit() }
    }

    private func stillFrame() -> MTLCommandBuffer? {
        guard let canvas, canvas.drawing.try() else { return nil }
        defer { canvas.drawing.unlock() }
        guard let drawable = surface.nextDrawable() else { return nil }
        let frame = motion.withLock { state in
            state.advance(nil)
            return state
        }
        return frame.encode(renderer, canvas, to: drawable)
    }

    private static func clockFormat(_ pattern: String) -> DateFormatter {
        let format = DateFormatter()
        format.locale = Locale(identifier: "zh_CN")
        format.timeZone = .autoupdatingCurrent
        format.dateFormat = pattern
        return format
    }
    private static let dateFormat = clockFormat("M月d日 　EEEE")
    private static let timeFormat = clockFormat("HH:mm")

    private struct CaptionKey: Hashable {
        let width: Int
        let height: Int
        let scale: Int
        let minute: Int
        let weather: String
        let denied: Bool
    }
    private static var captionCache: (key: CaptionKey, image: CGImage, size: CGSize)?

    private func updateCaption(_ now: Date) {
        guard !preview else { return }
        let current = Int(now.timeIntervalSince1970 / 60)
        guard minute != current else { return }
        minute = current
        let scale = screen.backingScaleFactor
        let key = CaptionKey(width: Int(bounds.width.rounded()), height: Int(bounds.height.rounded()),
                             scale: Int((scale * 100).rounded()), minute: current, weather: weather, denied: denied)
        let image: CGImage
        let size: CGSize
        if let cached = Self.captionCache, cached.key == key {
            image = cached.image
            size = cached.size
        } else {
            let date = Self.dateFormat.string(from: now)
            let time = Self.timeFormat.string(from: now)
            let unit = min(bounds.width, bounds.height) / 100
            let dateSize = min(27, max(14, unit * 1.75))
            let clockSize = min(216, max(78, unit * 14))
            let weatherSize = min(23, max(13, unit * 1.55))
            let shadow = NSShadow()
            shadow.shadowColor = NSColor(srgbRed: 6/255, green: 22/255, blue: 47/255, alpha: 154/255)
            shadow.shadowOffset = CGSize(width: 0, height: -1)
            shadow.shadowBlurRadius = 32
            func line(_ value: String, _ font: NSFont, _ spacing: CGFloat, _ alpha: CGFloat = 1) -> NSAttributedString {
                NSAttributedString(string: value, attributes: [
                    .font: font, .kern: font.pointSize * spacing, .shadow: shadow,
                    .foregroundColor: NSColor(srgbRed: 239/255, green: 1, blue: 1, alpha: alpha)
                ])
            }
            // CSS weight 200 sits between the system font's thin and light faces.
            let digits = NSFont.monospacedDigitSystemFont(ofSize: clockSize, weight: .thin)
            let descriptor = digits.fontDescriptor.addingAttributes([.variation: [0x77676874: 200]]) // wght
            var rows = [
                line(date, .systemFont(ofSize: dateSize, weight: .medium), 0.208),
                line(time, NSFont(descriptor: descriptor, size: clockSize) ?? digits, -0.05),
                line(weather, .systemFont(ofSize: weatherSize), 0.08, 0.87)
            ]
            if denied { rows.append(line("请允许 Lumen 采集系统音频，或关闭音乐频谱", .systemFont(ofSize: 13), 0)) }
            let width = ceil(min(bounds.width, (rows.map { $0.size().width }.max() ?? 0) + 96))
            let height = ceil(rows.reduce(96 + unit * 1.8) { $0 + $1.size().height })
            guard let context = CGContext(data: nil, width: Int(width * scale), height: Int(height * scale),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.scaleBy(x: scale, y: scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            var y = height - 47
            for (index, row) in rows.enumerated() {
                y -= row.size().height + (index == 2 ? floor(unit * 1.8) : 0)
                row.draw(at: CGPoint(x: (width - row.size().width) / 2, y: y))
            }
            NSGraphicsContext.restoreGraphicsState()
            guard let made = context.makeImage() else { return }
            image = made
            size = CGSize(width: width, height: height)
            Self.captionCache = (key, image, size)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        caption.contentsScale = scale
        caption.frame = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height * 0.76).rounded() + 48 - size.height,
                               width: size.width, height: size.height)
        caption.contents = image
        CATransaction.commit()
    }
}

struct AuroraPreview: View {
    @State private var renderer: AuroraRenderer?

    var body: some View {
        GeometryReader { proxy in
            if let renderer, let screen = NSScreen.main, proxy.size.width > 0, proxy.size.height > 0 {
                Native(screen: screen, renderer: renderer, size: proxy.size)
                    .id([proxy.size.width, proxy.size.height])
                    .overlay { Text(Date.now, style: .time).font(.system(size: 28, weight: .light)).foregroundStyle(.white) }
            }
        }
        .allowsHitTesting(false)
        .task { renderer = try? await AuroraRenderer() }
    }

    private struct Native: NSViewRepresentable {
        let screen: NSScreen
        let renderer: AuroraRenderer
        let size: CGSize

        func makeNSView(context: Context) -> AuroraView {
            let view = AuroraView(screen: screen, renderer: renderer, previewSize: size)
            context.coordinator.task = Task {
                if await view.prepare(), !Task.isCancelled { view.setPaused(false) }
            }
            return view
        }
        func updateNSView(_ view: AuroraView, context: Context) {}
        final class Coordinator { var task: Task<Void, Never>? }
        func makeCoordinator() -> Coordinator { Coordinator() }
        static func dismantleNSView(_ view: AuroraView, coordinator: Coordinator) {
            coordinator.task?.cancel()
            view.setPaused(true)
        }
    }
}
