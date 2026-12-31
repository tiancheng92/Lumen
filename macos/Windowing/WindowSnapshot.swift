import AppKit
import Carbon.HIToolbox

@MainActor final class WindowSnapshot {
    @MainActor final class Source {
        let pid: pid_t
        let element: AXUIElement
        let frame: CGRect
        let windowID: CGWindowID
        let screen: NSScreen
        let scale: CGFloat
        let area: CGRect
        let behind: [CGWindowID]

        init?(_ window: WindowAccess) {
            let screens = NSScreen.screens
            let frames = WindowManager.visibleFrames(screens)
            guard let index = frames.firstIndex(where: { window.fits($0) }),
                  let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
            else { return nil }
            let area = frames[index]
            // Two overlapping windows with the same frame cannot be distinguished safely.
            let matches = windows.indices.filter { i in
                let row = windows[i]
                guard row[kCGWindowOwnerPID as String] as? pid_t == window.pid,
                      row[kCGWindowLayer as String] as? Int == 0,
                      let bounds = row[kCGWindowBounds as String] as? NSDictionary else { return false }
                return CGRect(dictionaryRepresentation: bounds) == window.frame
            }
            guard matches.count == 1, let i = matches.first,
                  let id = windows[i][kCGWindowNumber as String] as? CGWindowID, id != kCGNullWindowID,
                  let sharing = windows[i][kCGWindowSharingState as String] as? Int, sharing != 0 else { return nil }
            let behind = windows.dropFirst(i + 1).compactMap { row -> CGWindowID? in
                guard let owner = row[kCGWindowOwnerPID as String] as? pid_t,
                      let sharing = row[kCGWindowSharingState as String] as? Int, sharing != 0,
                      let raw = row[kCGWindowBounds as String] as? NSDictionary,
                      let frame = CGRect(dictionaryRepresentation: raw), area.intersects(frame),
                      KeyDisplay.canShow(for: owner, bundle: NSRunningApplication(processIdentifier: owner)?.bundleIdentifier,
                                         recordingApp: nil) else { return nil }
                return row[kCGWindowNumber as String] as? CGWindowID
            }
            guard !behind.isEmpty else { return nil }
            pid = window.pid
            element = window.element
            frame = window.frame
            windowID = id
            screen = screens[index]
            scale = screen.backingScaleFactor
            self.area = area
            self.behind = behind
        }

        nonisolated var currentFrame: CGRect? { CaptureSource.currentFrame(of: windowID, pid: pid) }
    }

    private let source: Source
    private var area: CGRect { source.area }
    private let scale: CGFloat
    private let hz: Int
    private let panel: NSPanel
    private let stage = CALayer()
    private let backdrop = CALayer()
    private let clip = CALayer()
    private var spring: WindowSpring?
    private var started: CFTimeInterval = 0
    private var request: ObjectIdentifier?
    private var redraw: Task<Void, Never>?
    private(set) var target: CGRect?

    nonisolated static func prepare(_ source: Source, moving: Bool) async -> WindowSnapshot? {
        guard !Task.isCancelled, let frame = source.currentFrame else { return nil }
        let id = source.windowID, area = source.area, behind = source.behind
        async let face = captureWindow(id, frame: frame, scale: source.scale, margin: moving ? 160 : 8)
        async let backdrop = capture(behind, in: area)
        let snapshot = await WindowSnapshot(source: source)
        guard let image = await face, let background = await backdrop, !Task.isCancelled,
              !IsSecureEventInputEnabled(), SessionActivity.current.active else { return nil }
        await snapshot.populate(image: image, background: background)
        return snapshot
    }

    // Use the verified window IDs directly, avoiding another round of window discovery during motion.
    private nonisolated static func capture(_ ids: [CGWindowID], in rect: CGRect) async -> CGImage? {
        guard !Task.isCancelled, !ids.isEmpty, !ids.contains(kCGNullWindowID) else { return nil }
        var pointers = ids.map { UnsafeRawPointer(bitPattern: Int($0)) }
        guard let list = CFArrayCreate(nil, &pointers, pointers.count, nil) else { return nil }
        return CGImage(windowListFromArrayScreenBounds: rect, windowArray: list,
                       imageOption: [.bestResolution, .boundsIgnoreFraming])
    }

    private nonisolated static func captureWindow(_ id: CGWindowID, frame: CGRect, scale: CGFloat,
                                                  margin: CGFloat) async -> CGImage? {
        // A write can reach WindowServer between choosing the capture rectangle and reading its pixels.
        let rect = frame.insetBy(dx: -margin, dy: -margin)
        guard let image = await capture([id], in: rect), CGFloat(image.width) == rect.width * scale,
              CGFloat(image.height) == rect.height * scale else { return nil }
        return croppedWindow(image, margin: Int(margin * scale))
    }

    nonisolated static func croppedWindow(_ image: CGImage, margin: Int) -> CGImage? {
        guard margin > 0, margin <= Int.max / 3 else { return nil }
        // Scan four thin strips through the centre so a moving window keeps its actual pixel origin.
        func inset(vertical: Bool, end: Bool) -> Int? {
            let w = image.width, h = image.height
            let count = min((vertical ? h : w) / 2, margin * 3)
            let x = vertical ? w / 2 : (end ? w - count : 0)
            let y = vertical ? (end ? h - count : 0) : h / 2
            let rect = CGRect(x: x, y: y, width: vertical ? 1 : count, height: vertical ? count : 1)
            guard let strip = image.cropping(to: rect),
                  let context = CGContext(data: nil, width: strip.width, height: strip.height, bitsPerComponent: 8,
                                          bytesPerRow: 4 * strip.width, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            context.setBlendMode(.copy)
            context.draw(strip, in: CGRect(origin: .zero, size: rect.size))
            return withExtendedLifetime(context) {
                (0..<count).first { pixels[4 * (end ? count - 1 - $0 : $0) + 3] > 232 }
            }
        }
        guard let left = inset(vertical: false, end: false), let right = inset(vertical: false, end: true),
              let top = inset(vertical: true, end: false), let bottom = inset(vertical: true, end: true),
              min(left, right, top, bottom) > 0 else { return nil }
        return image.cropping(to: CGRect(x: left, y: top, width: image.width - left - right,
                                         height: image.height - top - bottom))
    }

    private init(source: Source) {
        self.source = source
        let screen = source.screen
        scale = source.scale
        hz = max(1, screen.maximumFramesPerSecond)
        panel = NSPanel(contentRect: screen.visibleFrame, styleMask: [.nonactivatingPanel, .borderless],
                        backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = .normal
        panel.animationBehavior = .none
        // Keep the underlying app drawing while it reflows at the destination.
        panel.alphaValue = 0.997
        let view = panel.contentView!
        view.wantsLayer = true
        stage.frame = view.bounds
        stage.isGeometryFlipped = true
        view.layer?.addSublayer(stage)
        stage.addSublayer(backdrop)
        stage.addSublayer(clip)
        clip.anchorPoint = .zero
        clip.frame = source.frame.offsetBy(dx: -area.minX, dy: -area.minY)
        clip.masksToBounds = true
        clip.cornerRadius = 12
        clip.cornerCurve = .continuous
        // Register the empty, click-through panel while the pixels are being read.
        stage.isHidden = true
        panel.order(.above, relativeTo: Int(source.windowID))
        CATransaction.flush()
    }

    isolated deinit { panel.orderOut(nil) }

    private func populate(image: CGImage, background: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        backdrop.contents = background
        // Sample inside the content. Chrome's outer border can be bright even on a dark page.
        let inset = 16 * scale
        let width = min(CGFloat(image.width), source.frame.width * scale)
        let height = min(CGFloat(image.height), source.frame.height * scale)
        clip.contents = image.cropping(to: CGRect(x: min(inset, width - 1), y: max(0, height - 2 * inset),
                                                 width: 1, height: 1))
        let face = image.cropping(to: CGRect(x: 0, y: 0, width: width, height: height)) ?? image
        addImage(face, size: CGSize(width: CGFloat(face.width) / scale, height: CGFloat(face.height) / scale))
    }

    private func addImage(_ image: CGImage, size: CGSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // A held shortcut can retarget the same overlay many times.
        if let layers = clip.sublayers, layers.count > 1 { layers.first?.removeFromSuperlayer() }
        let layer = CALayer()
        layer.frame = CGRect(origin: .zero, size: size)
        layer.contents = image
        clip.addSublayer(layer)
        if !stage.isHidden {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.085
            layer.add(fade, forKey: "redraw")
        }
    }

    func currentFrame(for window: WindowAccess, sliding: Bool = false) -> CGRect? {
        guard backdrop.contents != nil, source.pid == window.pid, CFEqual(window.element, source.element),
              window.fits(area) || (sliding && spring != nil && area.contains(window.frame.origin)),
              SessionActivity.current.active else { return nil }
        if spring != nil { return window.frame }
        guard window.frame == source.frame, let current = source.currentFrame, area.intersects(current) else { return nil }
        if window.slideSize == .zero { return current }
        return WindowAccess.slidingFrame(current, minimum: window.slideSize).intersection(area)
    }

    func canReach(_ target: CGRect) -> Bool { area.contains(target) }

    func show(_ window: WindowAccess, from initial: CGRect, target: CGRect) -> TimeInterval {
        redraw?.cancel()
        self.target = target
        request = ObjectIdentifier(window)
        // Leave the rest of the desktop live. Include the shadow of the real window.
        let cover = source.frame.union(initial).union(target).insetBy(dx: -48, dy: -48).intersection(area)
        let local = cover.offsetBy(dx: -area.minX, dy: -area.minY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop.frame = local
        backdrop.contentsRect = CGRect(x: local.minX / area.width, y: local.minY / area.height,
                                      width: local.width / area.width, height: local.height / area.height)
        CATransaction.commit()
        return animate(from: initial.intersection(area), to: target)
    }

    private func animate(from initial: CGRect, to target: CGRect, remaining: TimeInterval? = nil) -> TimeInterval {
        let now = CACurrentMediaTime()
        let elapsed = now - started
        let current = spring.flatMap { _ in clip.presentation()?.frame }
        let from = current?.offsetBy(dx: area.minX, dy: area.minY) ?? spring?.frame(at: elapsed) ?? initial
        let path = WindowSpring(from: from, to: target, velocity: spring?.velocity(at: elapsed) ?? .zero)
        let count = max(2, Int(ceil((remaining ?? path.duration) * Double(hz))))
        let duration = Double(count) / Double(hz)
        let frames = path.keyframes(in: area, scale: scale, ticks: count)
        func animate(_ key: String, values: [NSValue]) {
            let motion = CAKeyframeAnimation(keyPath: key)
            motion.values = values
            motion.calculationMode = .discrete
            motion.duration = duration
            motion.beginTime = now
            motion.fillMode = .backwards
            let rate = Float(hz)
            motion.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
            clip.add(motion, forKey: key)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clip.frame = frames.last!
        animate("position", values: frames.map { NSValue(point: $0.origin) })
        animate("bounds.size", values: frames.map { NSValue(size: $0.size) })
        stage.isHidden = false
        CATransaction.commit()
        CATransaction.flush()
        spring = path
        started = now
        return duration
    }

    func landed(_ frame: CGRect?, request: ObjectIdentifier) {
        guard self.request == request else { return }
        guard let frame, area.contains(frame), let spring else { dismiss(); return }
        if frame != spring.end {
            // Terminals and minimum-size windows can round or reject the requested size.
            let remaining = spring.duration - (CACurrentMediaTime() - started)
            guard remaining > 2 / Double(hz) else { dismiss(); return }
            _ = animate(from: frame, to: frame, remaining: remaining)
        }
        guard frame.size != source.frame.size || (clip.sublayers?.count ?? 0) > 1 else { return }
        redraw = Task { [weak self, source, hz] in
            do {
                try await Task.sleep(for: .seconds(1 / Double(hz)))
                guard !IsSecureEventInputEnabled(), SessionActivity.current.active,
                      source.currentFrame == frame else { return }
                guard let image = await Self.capture([source.windowID], in: .null),
                      let self, self.request == request, !Task.isCancelled, !IsSecureEventInputEnabled(),
                      SessionActivity.current.active, source.currentFrame == frame,
                      CGFloat(image.width) == frame.width * self.scale,
                      CGFloat(image.height) == frame.height * self.scale else { return }
                self.addImage(image, size: frame.size)
            } catch { return }
        }
    }

    func dismiss() {
        request = nil
        target = nil
        spring = nil
        redraw?.cancel()
        panel.orderOut(nil)
        backdrop.contents = nil
        clip.contents = nil
        clip.sublayers = nil
    }
}
