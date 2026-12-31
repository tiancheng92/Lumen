import AppKit
import Carbon.HIToolbox

enum WindowCommand: String, CaseIterable {
    case left = "Left Half", right = "Right Half", top = "Top Half", bottom = "Bottom Half"
    case topLeft = "Top Left Quarter", topRight = "Top Right Quarter"
    case bottomLeft = "Bottom Left Quarter", bottomRight = "Bottom Right Quarter"
    case maximize = "Maximize"

    var title: String {
        switch self {
        case .left: "左半屏"
        case .right: "右半屏"
        case .top: "上半屏"
        case .bottom: "下半屏"
        case .topLeft: "左上角"
        case .topRight: "右上角"
        case .bottomLeft: "左下角"
        case .bottomRight: "右下角"
        case .maximize: "最大化"
        }
    }

    var symbol: String {
        switch self {
        case .left: "rectangle.lefthalf.filled"
        case .right: "rectangle.righthalf.filled"
        case .top: "rectangle.tophalf.filled"
        case .bottom: "rectangle.bottomhalf.filled"
        case .topLeft: "arrow.up.left.square"
        case .topRight: "arrow.up.right.square"
        case .bottomLeft: "arrow.down.left.square"
        case .bottomRight: "arrow.down.right.square"
        case .maximize: "arrow.up.left.and.arrow.down.right"
        }
    }

    var tileIdentifier: String {
        switch self {
        case .left: "_zoomLeft:"
        case .right: "_zoomRight:"
        case .top: "_zoomTop:"
        case .bottom: "_zoomBottom:"
        case .topLeft: "_zoomTopLeft:"
        case .topRight: "_zoomTopRight:"
        case .bottomLeft: "_zoomBottomLeft:"
        case .bottomRight: "_zoomBottomRight:"
        case .maximize: "_zoomFill:"
        }
    }

    var defaultShortcut: Shortcut? {
        let key: Int
        switch self {
        case .left: key = kVK_LeftArrow
        case .right: key = kVK_RightArrow
        case .top: key = kVK_UpArrow
        case .bottom: key = kVK_DownArrow
        case .topLeft: key = kVK_ANSI_U
        case .topRight: key = kVK_ANSI_I
        case .bottomLeft: key = kVK_ANSI_J
        case .bottomRight: key = kVK_ANSI_K
        case .maximize: return nil
        }
        return Shortcut(key: key, flags: controlKey | optionKey)
    }

    var hotKeyID: UInt32 { 10 + UInt32(Self.allCases.firstIndex(of: self)!) }
    var setting: String { "window_hotkey_" + rawValue.lowercased().replacingOccurrences(of: " ", with: "_") }
    var hit: Hit { Hit(title: title, path: "lumen:" + setting, kind: .command) }
    fileprivate static let byPath = Dictionary(uniqueKeysWithValues: allCases.map { ($0.hit.path, $0) })
    private static let names = allCases.map { ($0, $0.rawValue.lowercased().replacingOccurrences(of: " ", with: "")) }

    var searchAliases: [String] {
        switch self {
        case .left: ["左半屏", "left half", "lefthalf", "zuobanping"]
        case .right: ["右半屏", "right half", "righthalf", "youbanping"]
        case .top: ["上半屏", "top half", "tophalf", "shangbanping"]
        case .bottom: ["下半屏", "bottom half", "bottomhalf", "xiabanping"]
        case .topLeft: ["左上角", "top left quarter", "topleft", "zuoshangjiao"]
        case .topRight: ["右上角", "top right quarter", "topright", "youshangjiao"]
        case .bottomLeft: ["左下角", "bottom left quarter", "bottomleft", "zuoxiajiao"]
        case .bottomRight: ["右下角", "bottom right quarter", "bottomright", "youxiajiao"]
        case .maximize: ["最大化", "maximize", "zuidahua"]
        }
    }

    static let groupAliases = ["窗口", "窗口管理", "window", "window management", "windowmanagement", "chuangkou"]

    static func matching(_ term: String) -> [WindowCommand] {
        if ["窗口", "窗口管理", "window", "windowmanagement"].contains(term) { return allCases }
        return names.compactMap { command, name in
            command.title.hasPrefix(term) || name.hasPrefix(term) ? command : nil
        }
    }

    func frame(in bounds: CGRect, gap: CGFloat, fraction: CGFloat = 0.5) -> CGRect {
        // Opposite tiles share a rounding boundary, even on odd-sized displays.
        func split(_ length: CGFloat, _ leading: Bool, _ trailing: Bool) -> (CGFloat, CGFloat) {
            if leading { return (0, ((length + gap) * fraction).rounded() - gap) }
            if trailing {
                let offset = ((length + gap) * (1 - fraction)).rounded()
                return (offset, length - offset)
            }
            return (0, length)
        }
        let (x, w) = split(bounds.width, self == .left || self == .topLeft || self == .bottomLeft,
                           self == .right || self == .topRight || self == .bottomRight)
        let (y, h) = split(bounds.height, self == .top || self == .topLeft || self == .topRight,
                           self == .bottom || self == .bottomLeft || self == .bottomRight)
        return CGRect(x: bounds.minX + x, y: bounds.minY + y, width: w, height: h)
    }
}

extension Hit {
    var windowCommand: WindowCommand? {
        guard kind == .command else { return nil }
        return WindowCommand.byPath[path]
    }
}

enum WindowCycle: String, CaseIterable {
    case none, sizes, displays
    var title: String {
        switch self {
        case .none: "不循环"
        case .sizes: "½ → ⅔ → ⅓"
        case .displays: "移至相邻显示器"
        }
    }
}

@MainActor @Observable
final class WindowManager {
    static let gaps = [0, 2, 4, 8, 16, 32]
    private let store: Store
    private(set) var windowGap: Int
    private(set) var screenGap: Int
    private(set) var cycle: WindowCycle
    private(set) var shortcuts: [WindowCommand: Shortcut] = [:]
    private(set) var conflicts: Set<WindowCommand> = []
    private var keys: [WindowCommand: EventHotKeyRef] = [:]
    @ObservationIgnored private weak var motion: WindowMotion?
    @ObservationIgnored private var snapshot: WindowSnapshot?
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private var captureAccess: Task<Bool, Never>?
    @ObservationIgnored private var startingWindow: WindowSnapshot.Source?
    @ObservationIgnored private var preparing: pid_t?
    @ObservationIgnored private var lastTile: (window: WindowAccess, target: CGRect)?
    @ObservationIgnored private var native: (window: WindowAccess, target: CGRect, bounds: CGRect)?
    @ObservationIgnored private var lastChrome: (app: NSRunningApplication, element: AXUIElement, bounds: ChromeBounds)?

    init(store: Store) throws {
        self.store = store
        windowGap = Int(try store.get("window_gap")).flatMap { Self.gaps.contains($0) ? $0 : nil } ?? 0
        screenGap = Int(try store.get("screen_gap")).flatMap { Self.gaps.contains($0) ? $0 : nil } ?? 0
        cycle = WindowCycle(rawValue: try store.get("window_cycle")) ?? .sizes
        for command in WindowCommand.allCases {
            shortcuts[command] = Shortcut(rawValue: try store.get(command.setting))
        }
    }

    func setGaps(window: Int, screen: Int) throws {
        guard Self.gaps.contains(window), Self.gaps.contains(screen) else { throw LumenError("无效的间距") }
        if window != windowGap {
            try store.set("window_gap", String(window))
            windowGap = window
        }
        if screen != screenGap {
            try store.set("screen_gap", String(screen))
            screenGap = screen
        }
    }

    func setCycle(_ value: WindowCycle) throws {
        try store.set("window_cycle", value.rawValue)
        cycle = value
    }

    func isRegistered(_ command: WindowCommand) -> Bool {
        keys[command] != nil
    }

    func retry(isTaken: ((Shortcut) -> Bool)? = nil) {
        for (command, shortcut) in shortcuts where keys[command] == nil {
            if let isTaken, isTaken(shortcut) {
                conflicts.insert(command)
                continue
            }
            do { try bind(command, to: shortcut) }
            catch { conflicts.insert(command) }
        }
    }

    func bind(_ command: WindowCommand, to shortcut: Shortcut?) throws {
        let changed = shortcuts[command] != shortcut
        guard changed || keys[command] == nil else { return }
        let next = try shortcut?.register(id: command.hotKeyID)
        do {
            if changed { try store.set(command.setting, shortcut?.rawValue ?? "") }
        } catch {
            if let next { UnregisterEventHotKey(next) }
            throw error
        }
        if let old = keys[command] { UnregisterEventHotKey(old) }
        keys[command] = next
        shortcuts[command] = shortcut
        conflicts.remove(command)
    }

    static func visibleFrames(_ screens: [NSScreen]) -> [CGRect] {
        guard let primary = screens.first else { return [] }
        return screens.map {
            let visible = $0.visibleFrame
            return CGRect(x: visible.minX, y: primary.frame.maxY - visible.maxY,
                          width: visible.width, height: visible.height)
        }
    }

    func layout(_ command: WindowCommand, frame: CGRect, screens: [CGRect],
                resizable: Bool = true) throws -> (target: CGRect, bounds: CGRect) {
        func area(_ screen: CGRect) -> CGFloat {
            let rect = screen.intersection(frame)
            return rect.isNull ? 0 : rect.width * rect.height
        }
        guard let screen = screens.max(by: { area($0) < area($1) }) else { throw LumenError("未找到可用显示器") }
        let margin = CGFloat(screenGap)
        let gap = CGFloat(windowGap)
        let bounds = screen.insetBy(dx: margin, dy: margin)
        guard screen.width > 2 * (margin + gap), screen.height > 2 * (margin + gap) else {
            throw LumenError("间距过大，请在窗口管理中调小间距。")
        }
        func place(_ command: WindowCommand, in bounds: CGRect) -> CGRect {
            let tile = command.frame(in: bounds, gap: gap)
            return resizable ? tile : WindowAccess.aligned(tile, size: frame.size, in: bounds)
        }
        let half = place(command, in: bounds)
        guard [.left, .right, .top, .bottom].contains(command) else { return (half, bounds) }
        func matches(_ rect: CGRect) -> Bool {
            abs(frame.minX - rect.minX) <= 1 && abs(frame.minY - rect.minY) <= 1 &&
            abs(frame.width - rect.width) <= 1 && abs(frame.height - rect.height) <= 1
        }
        switch cycle {
        case .none: break
        case .sizes:
            guard resizable else { break }
            let large = command.frame(in: bounds, gap: gap, fraction: 2 / 3)
            if matches(half) { return (large, bounds) }
            if matches(large) { return (command.frame(in: bounds, gap: gap, fraction: 1 / 3), bounds) }
        case .displays:
            guard matches(half) else { break }
            let direction: (CGRect) -> CGFloat
            let opposite: WindowCommand
            switch command {
            case .left: direction = { screen.midX - $0.midX }; opposite = .right
            case .right: direction = { $0.midX - screen.midX }; opposite = .left
            case .top: direction = { screen.midY - $0.midY }; opposite = .bottom
            default: direction = { $0.midY - screen.midY }; opposite = .top
            }
            let horizontal = command == .left || command == .right
            let neighbors = screens.filter {
                guard direction($0) > 0 else { return false }
                return horizontal ? $0.maxY > screen.minY && $0.minY < screen.maxY
                                  : $0.maxX > screen.minX && $0.minX < screen.maxX
            }
            if let other = neighbors.min(by: { direction($0) < direction($1) }) {
                let next = other.insetBy(dx: margin, dy: margin)
                return (place(opposite, in: next), next)
            }
        }
        return (half, bounds)
    }

    func canTileNatively(_ command: WindowCommand, target: CGRect, bounds: CGRect, from frame: CGRect) -> Bool {
        windowGap == 0 && screenGap == 0 && bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) &&
            command.frame(in: bounds, gap: 0) == target
    }

    // When shrinking against a physical edge, moving first keeps the old bounds clipped offscreen.
    nonisolated static func canSlide(from frame: CGRect, to target: CGRect, display: CGSize) -> Bool {
        frame.contains(target) && frame.origin != target.origin &&
            (frame.minX == target.minX || (frame.maxX == target.maxX && target.maxX == display.width)) &&
            (frame.minY == target.minY || (frame.maxY == target.maxY && target.maxY == display.height))
    }

    // Only the outer edges of the desktop can hide the excess without spilling onto another display.
    nonisolated static func slideSize(from frame: CGRect, to target: CGRect, edge: CGPoint) -> CGSize {
        let right = frame.maxX >= edge.x && target.maxX == edge.x && frame.minX != target.minX
        let bottom = frame.maxY >= edge.y && target.maxY == edge.y && frame.minY != target.minY
        return CGSize(width: right ? max(frame.width, target.width) : 0,
                      height: bottom ? max(frame.height, target.height) : 0)
    }

    func modifiersChanged(_ flags: Int) {
        guard snapshot?.target == nil, motion == nil else { return }
        guard flags != 0, !keys.isEmpty, let app = NSWorkspace.shared.frontmostApplication, app != .current,
              KeyDisplay.canShow(for: app.processIdentifier, bundle: app.bundleIdentifier, recordingApp: nil) else {
            dismissSnapshot()
            return
        }
        let chords = keys.keys.compactMap { shortcuts[$0]?.modifiers }.filter { $0.nonzeroBitCount >= 2 }
        if chords.contains(UInt32(flags)) {
            prime(pid: app.processIdentifier)
        } else if snapshotTask == nil, flags == controlKey || flags == optionKey,
                  chords.contains(where: { $0 & UInt32(flags) != 0 }) {
            prime(pid: app.processIdentifier, listOnly: true)
        } else {
            dismissSnapshot()
        }
    }

    func prime(pid: pid_t, listOnly: Bool = false, window: WindowAccess? = nil) {
        guard preparing == nil, snapshot == nil, motion == nil, native == nil, AXIsProcessTrusted(),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              !IsSecureEventInputEnabled(), SessionActivity.current.active,
              let app = NSRunningApplication(processIdentifier: pid),
              KeyDisplay.canShow(for: pid, bundle: app.bundleIdentifier, recordingApp: nil) else { return }
        // A single modifier only checks existing permission, never reading any windows.
        let access = captureAccess ?? Task.detached(priority: .userInitiated) { CGPreflightScreenCaptureAccess() }
        captureAccess = access
        if !listOnly { preparing = pid }
        snapshotTask?.cancel()
        // Start reading pixels while the first Chrome Apple event verifies the window ID.
        let original = listOnly ? nil : window.flatMap(WindowSnapshot.Source.init)
        startingWindow = original
        snapshotTask = Task.detached(priority: .userInitiated) { [weak self] in
            let allowed = await access.value
            guard !Task.isCancelled else { return }
            var ready: WindowSnapshot?
            if allowed, !listOnly, !IsSecureEventInputEnabled(), SessionActivity.current.active {
                var source = original
                if source == nil { source = await self?.captureSource(pid) }
                if let source { ready = await WindowSnapshot.prepare(source, moving: original != nil) }
            }
            await self?.use(ready, keepAccess: allowed && listOnly)
        }
    }

    private func captureSource(_ pid: pid_t) -> WindowSnapshot.Source? {
        guard !Task.isCancelled, !IsSecureEventInputEnabled(), SessionActivity.current.active else { return nil }
        return try? startingWindow ?? WindowSnapshot.Source(WindowAccess(pid: pid, timeout: 0.025))
    }

    private func use(_ ready: WindowSnapshot?, keepAccess: Bool) async {
        defer { if !Task.isCancelled { dismissSnapshot() } }
        guard !Task.isCancelled, native == nil else { return }
        if let ready {
            if let motion {
                guard let duration = try? await motion.adopt(ready), !Task.isCancelled else { return }
                snapshot = ready
                try? await Task.sleep(for: .seconds(duration + 0.01))
                return
            }
            guard startingWindow == nil else { return }
            snapshot = ready
        } else if !keepAccess {
            return
        }
        try? await Task.sleep(for: .milliseconds(300))
    }

    func dismissSnapshot() {
        preparing = nil
        captureAccess = nil
        startingWindow = nil
        snapshotTask?.cancel()
        snapshotTask = nil
        snapshot?.dismiss()
        snapshot = nil
    }

    func run(_ command: WindowCommand, pid: pid_t) throws {
        let previous = motion
        let window = try WindowAccess(pid: pid)
        let screens = NSScreen.screens
        let frames = Self.visibleFrames(screens)
        // Cycle from the requested tile, but start the next animation at the actual frame.
        if let native, !CFEqual(native.window.element, window.element) { self.native = nil }
        let slide = previous?.slideBounds(for: window)
        if let snapshot, snapshot.currentFrame(for: window, sliding: slide != nil) != window.frame { dismissSnapshot() }
        let adjusted = lastTile.flatMap { $0.window.adjustedTarget($0.target, for: window) }
        let reference = native?.target ?? adjusted ?? snapshot?.target ?? previous?.destination(for: window) ?? window.frame
        let (target, bounds) = try layout(command, frame: reference, screens: frames, resizable: window.resizable)
        guard target != reference else { return }
        lastTile = nil
        if let previous {
            previous.interrupt(for: window)
            motion = nil
            try window.refreshFrame()
            if snapshot == nil { dismissSnapshot() }
        }
        // A slow capture never delays the first frame of a command.
        if let snapshot, native == nil, snapshot.canReach(target), !IsSecureEventInputEnabled(),
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            snapshotTask?.cancel()
            let duration = snapshot.show(window, from: window.frame, target: target)
            snapshotTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(duration + 0.01)) } catch { return }
                self?.dismissSnapshot()
            }
            try animate(window, to: target, in: bounds, snapshot: snapshot)
            return
        }
        if snapshot != nil || (preparing != nil && preparing != pid) || native != nil { dismissSnapshot() }
        let continuingSlide = slide == bounds && bounds.contains(window.frame.origin) && !bounds.contains(window.frame)
        if native != nil || continuingSlide || (window.frame.origin != target.origin && window.frame.size != target.size),
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let app = NSRunningApplication(processIdentifier: pid) {
            let chrome = app.bundleIdentifier == "com.google.Chrome"
            if chrome, native == nil {
                if bounds.contains(window.frame) || continuingSlide, let primary = screens.first {
                    let desktop = screens.reduce(CGRect.null) { $0.union($1.frame) }
                    let edge = CGPoint(x: desktop.maxX, y: primary.frame.maxY - desktop.minY)
                    window.slideSize = Self.slideSize(from: window.frame, to: target, edge: edge)
                    if window.slideSize != .zero,
                       WindowAccess.slidingFrame(target, minimum: window.slideSize).size == window.frame.size {
                        window.slide = true
                        try animate(window, to: target, in: bounds)
                        return
                    }
                }
                if preparing == nil { prime(pid: pid, window: window) }
                // A Chrome window ID is stable only within the same application instance and AX window.
                let cached = lastChrome.flatMap { $0.app == app && CFEqual($0.element, window.element) ? $0.bounds : nil }
                if let selected = window.selectChromeWindow(pid: pid, target: target, reusing: cached) {
                    lastChrome = (app, window.element, selected)
                    try animate(window, to: target, in: bounds)
                    return
                }
                window.slideSize = .zero
                lastChrome = nil
            }
            // Separate AX writes can expose a gap for one frame along a fixed right or bottom edge.
            let anchored = (reference.maxX == target.maxX && reference.minX != target.minX) ||
                (reference.maxY == target.maxY && reference.minY != target.minY)
            if screens.count == 1 {
                window.slide = Self.canSlide(from: window.frame, to: target, display: screens[0].frame.size)
            }
            if #available(macOS 15, *), chrome || (anchored && !window.slide) || native != nil,
               canTileNatively(command, target: target, bounds: bounds, from: window.frame),
               startNativeTile(command, app: app, window: window, target: target, bounds: bounds) { return }
        }
        if native != nil {
            native?.target = target
            native?.bounds = bounds
        } else {
            try animate(window, to: target, in: bounds)
        }
    }

    nonisolated static func nativeCheckDelay(elapsed: Duration, frame: CGRect, initial: CGRect, target: CGRect) -> Duration? {
        // A successful menu press can leave the window untouched.
        if elapsed < .milliseconds(200) { return .milliseconds(200) - elapsed }
        guard frame != initial, frame != target else { return nil }
        // Chrome can hold the tile one point short for ~0.6 s, overwriting early AX writes.
        if elapsed < .milliseconds(600) { return .milliseconds(600) - elapsed }
        guard elapsed < .milliseconds(700) else { return nil }
        return min(.milliseconds(16), .milliseconds(700) - elapsed)
    }

    @available(macOS 15, *)
    private func startNativeTile(_ command: WindowCommand, app: NSRunningApplication, window: WindowAccess,
                                 target: CGRect, bounds: CGRect) -> Bool {
        let activating = !app.isActive
        guard activating ? (native == nil && NSApp.isActive) : window.tileUsingWindowMenu(command.tileIdentifier)
        else { return false }
        native = (window, target, bounds)
        Task { [weak self] in
            var started = !activating
            if activating {
                // The search panel returns focus after run() exits.
                for _ in 0..<10 {
                    if app.isActive { break }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                guard self?.native?.window === window else { return }
                started = app.isActive && self?.native?.target == target && window.tileUsingWindowMenu(command.tileIdentifier)
            }
            let initial = window.frame
            let start = ContinuousClock.now
            func nextCheck() -> Duration? {
                guard started else { return nil }
                return Self.nativeCheckDelay(elapsed: start.duration(to: .now), frame: window.frame,
                                             initial: initial, target: target)
            }
            do {
                var delay = nextCheck()
                repeat {
                    if let delay { try await Task.sleep(for: delay, tolerance: .milliseconds(1)) }
                    guard self?.native?.window === window else { return }
                    guard app.isActive, window.isFocused else { self?.native = nil; return }
                    try window.refreshFrame()
                    delay = nextCheck()
                } while delay != nil
                guard let self, let last = self.native else { return }
                self.native = nil
                // Retry an ignored press, but never undo a manual move after tiling.
                if started && last.target == target && window.frame != initial { return }
                try self.animate(window, to: last.target, in: last.bounds)
            } catch {
                if self?.native?.window === window { self?.native = nil }
                WindowHint.show(error.localizedDescription)
            }
        }
        return true
    }

    private func animate(_ window: WindowAccess, to target: CGRect, in bounds: CGRect,
                         snapshot: WindowSnapshot? = nil) throws {
        guard target != window.frame else { return }
        window.prepare()
        lastTile = (window, target)
        let screens = NSScreen.screens
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let index = Self.visibleFrames(screens).firstIndex(where: { $0.contains(bounds) }) else {
            defer { window.restore() }
            try window.apply(target, in: bounds)
            return
        }
        let next = WindowMotion(window: window, target: target, bounds: bounds, screen: screens[index], snapshot: snapshot)
        next.start()
        // Start real movement first. Never wait for permission checks or pixels on a cold shortcut.
        if snapshot == nil, self.snapshot == nil {
            if preparing == nil { prime(pid: window.pid, window: window) }
            else if preparing == window.pid, startingWindow == nil { startingWindow = WindowSnapshot.Source(window) }
        }
        motion = next
    }

    func stopAnimation() {
        dismissSnapshot()
        native = nil
        lastTile = nil
        lastChrome = nil
        motion?.finish()
        motion = nil
    }

    nonisolated static func interpolate(from start: CGRect, to end: CGRect, progress: CGFloat) -> CGRect {
        guard progress > 0 else { return start }
        guard progress < 1 else { return end }
        // Accelerate and brake over a quarter of the travel time each, limiting peak speed.
        let t: CGFloat
        if progress < 0.25 { t = 8 * progress * progress / 3 }
        else if progress > 0.75 { t = 1 - 8 * (1 - progress) * (1 - progress) / 3 }
        else { t = (progress - 0.125) / 0.75 }
        func edge(_ a: CGFloat, _ b: CGFloat) -> CGFloat { (a + (b - a) * t).rounded() }
        let x = edge(start.minX, end.minX), y = edge(start.minY, end.minY)
        if start.size == end.size { return CGRect(origin: CGPoint(x: x, y: y), size: start.size) }
        return CGRect(x: x, y: y, width: edge(start.maxX, end.maxX) - x, height: edge(start.maxY, end.maxY) - y)
    }

    nonisolated static func duration(from start: CGRect, to end: CGRect) -> TimeInterval {
        let travel = max(abs(end.minX - start.minX), abs(end.maxX - start.maxX),
                         abs(end.minY - start.minY), abs(end.maxY - start.maxY))
        return min(0.28, 0.17 + travel / 10_000)
    }
}

// AX writes are synchronous. Keep them off the launcher run loop and serialize interruptions with each frame.
private final class WindowMotion: Thread, @unchecked Sendable {
    private let window: WindowAccess
    private let target: CGRect
    private let bounds: CGRect
    private let duration: TimeInterval
    private let chromeMotion: Bool
    private var snapshot: WindowSnapshot?
    private let started = CACurrentMediaTime()
    private let lock = NSLock()
    private var done = false
    private var runLoop: CFRunLoop?
    private var link: CADisplayLink!
    private var previousTick: CFTimeInterval?
    private var joined = false
    private var coverTicks = 0
    private var elapsed: CFTimeInterval = 0

    @MainActor init(window: WindowAccess, target: CGRect, bounds: CGRect, screen: NSScreen, snapshot: WindowSnapshot?) {
        self.window = window
        self.target = target
        self.bounds = bounds
        self.snapshot = snapshot
        duration = WindowManager.duration(from: window.frame, to: target)
        chromeMotion = window.usesChromeBounds
        super.init()
        name = "Lumen Window Motion"
        qualityOfService = .userInteractive
        link = screen.displayLink(target: self, selector: #selector(tick))
        let hz = Float(screen.maximumFramesPerSecond)
        if hz > 0 {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
            if snapshot == nil { elapsed = 1 / Double(hz) }
        }
    }

    // An in-flight write can own the lock. Retry only while the animation is still starting.
    @MainActor func adopt(_ next: WindowSnapshot) async throws -> TimeInterval {
        while CACurrentMediaTime() - started < min(0.108, duration / 2) {
            try Task.checkCancellation()
            // Committing the panel can take a refresh. Keep the real window moving meanwhile.
            if let from = try tryAdopt(next) { return next.show(window, from: from, target: target) }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw CancellationError()
    }

    @MainActor private func tryAdopt(_ next: WindowSnapshot) throws -> CGRect? {
        // AX and WindowServer queries can each take a refresh. Don't block the display link on them.
        guard !IsSecureEventInputEnabled(), !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              next.canReach(target), window.isFocused,
              let current = next.currentFrame(for: window) else { throw CancellationError() }
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        // Asynchronous Chrome events can still be queued when the panel takes over.
        guard !done, snapshot == nil,
              window.frame.union(window.last).insetBy(dx: -1, dy: -1).contains(current) else { throw CancellationError() }
        snapshot = next
        joined = true
        return chromeMotion ? current : window.last
    }

    override func main() {
        defer {
            link.invalidate()
            lock.withLock { runLoop = nil }
        }
        lock.withLock { runLoop = CFRunLoopGetCurrent() }
        link.add(to: .current, forMode: .default)
        if elapsed > 0 { updateFrame() }
        // A sleeping or disconnected display may stop delivering frames.
        let deadline = Date().addingTimeInterval(0.45)
        while !lock.withLock({ done }) && Date() < deadline {
            if !RunLoop.current.run(mode: .default, before: deadline) { break }
        }
        finish()
    }

    @objc private func tick(_ link: CADisplayLink) {
        // The first callback can predate the overlay's first presentation, especially during handoff.
        if lock.withLock({ snapshot != nil }) {
            coverTicks += 1
            if coverTicks >= (joined ? 4 : 3) { finish() }
            if !joined || coverTicks > 1 { return }
        }
        // Let a clipped slide reach its last position one refresh before shrinking the real window.
        if elapsed >= duration { finish(); return }
        // Don't jump across several frames when a slow resize misses a refresh.
        let interval = link.targetTimestamp - link.timestamp
        let step = link.targetTimestamp - (previousTick ?? link.timestamp)
        let split = !chromeMotion && window.slideSize == .zero &&
            window.frame.origin != target.origin && window.frame.size != target.size
        elapsed += min(max(0, step), split ? interval : interval * 1.5)
        previousTick = link.targetTimestamp
        // Let the preceding refresh finish before issuing AX writes.
        if !chromeMotion {
            let delay = link.timestamp + min(interval / 3, 0.0023) - CACurrentMediaTime()
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        }
        updateFrame()
    }

    private func updateFrame() {
        let progress = elapsed / duration
        guard progress < 1 || (!chromeMotion && window.slideSize != .zero) else { finish(); return }
        do {
            try lock.withLock {
                guard !done, snapshot == nil || (joined && coverTicks <= 1) else { return }
                let frame = progress < 1 ? target : CGRect(origin: target.origin, size: window.last.size)
                try window.move(to: frame, in: bounds, progress: progress)
            }
        } catch { finish(error: error) }
    }

    func slideBounds(for next: WindowAccess) -> CGRect? {
        window.slideSize != .zero && CFEqual(next.element, window.element) ? bounds : nil
    }

    func destination(for next: WindowAccess) -> CGRect? {
        guard CFEqual(next.element, window.element) else { return nil }
        return lock.withLock { done ? nil : window.destination(target, in: bounds, continuingWith: next) }
    }

    func interrupt(for next: WindowAccess) {
        finish(applyTarget: !CFEqual(next.element, window.element))
    }

    func finish(error: Error? = nil, applyTarget: Bool = true) {
        let loop: CFRunLoop? = lock.withLock {
            guard !done else { return nil }
            done = true
            defer { window.restore() }
            guard applyTarget else { return runLoop }
            var frame: CGRect?
            defer {
                if let snapshot {
                    let actual = frame, request = ObjectIdentifier(window)
                    DispatchQueue.main.async { snapshot.landed(actual, request: request) }
                }
            }
            do {
                if let error, !chromeMotion { throw error }
                frame = try window.apply(target, in: bounds)
            } catch {
                LumenLog.window.error("Window animation failed, code \((error as NSError).code)")
                let message = error.localizedDescription
                DispatchQueue.main.async { WindowHint.show(message) }
            }
            return runLoop
        }
        guard let loop, Thread.current !== self else { return }
        // The interrupt can race the short interval just before run(mode:before:).
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
        CFRunLoopWakeUp(loop)
    }
}
