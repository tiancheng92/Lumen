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

    static func matching(_ term: String) -> [WindowCommand] {
        if ["窗口", "窗口管理", "window", "windowmanagement"].contains(term) { return allCases }
        return allCases.filter { $0.title.hasPrefix(term) || $0.rawValue.lowercased().replacingOccurrences(of: " ", with: "").hasPrefix(term) }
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
        return WindowCommand.allCases.first { $0.hit.path == path }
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
    @ObservationIgnored private var native: (window: WindowAccess, target: CGRect, bounds: CGRect)?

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

    func retry() {
        for (command, shortcut) in shortcuts where keys[command] == nil {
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

    func layout(_ command: WindowCommand, frame: CGRect, screens: [CGRect]) throws -> (target: CGRect, bounds: CGRect) {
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
        let half = command.frame(in: bounds, gap: gap)
        guard [.left, .right, .top, .bottom].contains(command) else { return (half, bounds) }
        func matches(_ rect: CGRect) -> Bool {
            abs(frame.minX - rect.minX) <= 1 && abs(frame.minY - rect.minY) <= 1 &&
            abs(frame.width - rect.width) <= 1 && abs(frame.height - rect.height) <= 1
        }
        switch cycle {
        case .none: break
        case .sizes:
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
                return (opposite.frame(in: next, gap: gap), next)
            }
        }
        return (half, bounds)
    }

    func canTileNatively(_ command: WindowCommand, target: CGRect, bounds: CGRect, from frame: CGRect) -> Bool {
        windowGap == 0 && screenGap == 0 && bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) &&
            command.frame(in: bounds, gap: 0) == target
    }

    func run(_ command: WindowCommand, pid: pid_t) throws {
        let previous = motion
        let window = try WindowAccess(pid: pid)
        let frames = Self.visibleFrames(NSScreen.screens)
        // Cycle from the requested tile, but start the next animation at the actual frame.
        let pending = previous?.interrupt(for: window)
        motion = nil
        if previous != nil { try window.refreshFrame() }
        if let native, !CFEqual(native.window.element, window.element) { self.native = nil }
        let reference = native?.target ?? pending ?? window.frame
        let (target, bounds) = try layout(command, frame: reference, screens: frames)
        guard target != (native?.target ?? window.frame) else { return }
        if native != nil || (window.frame.origin != target.origin && window.frame.size != target.size),
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "com.google.Chrome" {
            if native == nil, window.selectChromeWindow(pid: pid, target: target) {
                try animate(window, to: target, in: bounds)
                return
            }
            if #available(macOS 15, *), canTileNatively(command, target: target, bounds: bounds, from: window.frame),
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
        guard frame != initial else { return nil }
        // Chrome can hold the tile one point short for ~0.6 s, overwriting early AX writes.
        if elapsed < .milliseconds(600) { return .milliseconds(600) - elapsed }
        guard frame != target, elapsed < .milliseconds(700) else { return nil }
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
                NSSound.beep()
            }
        }
        return true
    }

    private func animate(_ window: WindowAccess, to target: CGRect, in bounds: CGRect) throws {
        guard target != window.frame else { return }
        try window.prepare(for: target)
        let screens = NSScreen.screens
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let index = Self.visibleFrames(screens).firstIndex(where: { $0.contains(bounds) }) else {
            defer { window.restore() }
            try window.apply(target, in: bounds)
            return
        }
        let next = WindowMotion(window: window, target: target, bounds: bounds, screen: screens[index])
        motion = next
        next.start()
    }

    func stopAnimation() {
        native = nil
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
    private static let chromeRate = 100
    private let lock = NSLock()
    private var done = false
    private var link: CADisplayLink!
    private var previousTick: CFTimeInterval?
    private var elapsed: CFTimeInterval = 0

    @MainActor init(window: WindowAccess, target: CGRect, bounds: CGRect, screen: NSScreen) {
        self.window = window
        self.target = target
        self.bounds = bounds
        duration = WindowManager.duration(from: window.frame, to: target)
        chromeMotion = window.usesChromeBounds
        super.init()
        name = "Lumen Window Motion"
        qualityOfService = .userInteractive
        link = screen.displayLink(target: self, selector: #selector(tick))
        let hz = Float(chromeMotion ? min(Self.chromeRate, screen.maximumFramesPerSecond) : screen.maximumFramesPerSecond)
        if hz > 0 { link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz) }
    }

    override func main() {
        defer { link.invalidate() }
        link.add(to: .current, forMode: .default)
        // A sleeping or disconnected display may stop delivering frames.
        let deadline = Date().addingTimeInterval(0.45)
        while !lock.withLock({ done }) && Date() < deadline {
            if !RunLoop.current.run(mode: .default, before: deadline) { break }
        }
        finish()
    }

    @objc private func tick(_ link: CADisplayLink) {
        // Don't jump across several frames when a slow resize misses a refresh.
        let interval = link.targetTimestamp - link.timestamp
        if chromeMotion {
            // Chrome batches bounds updates. Never catch up in a burst after a reply.
            elapsed += max(interval, 1 / Double(Self.chromeRate))
        } else {
            let step = link.targetTimestamp - (previousTick ?? link.timestamp)
            elapsed += min(max(0, step), interval * 1.5)
            previousTick = link.targetTimestamp
        }
        let progress = elapsed / duration
        guard progress < 1 else { finish(); return }
        do {
            try lock.withLock {
                guard !done else { return }
                try window.move(to: WindowManager.interpolate(from: window.frame, to: target, progress: progress))
            }
        } catch { finish() }
    }

    func interrupt(for next: WindowAccess) -> CGRect? {
        guard CFEqual(next.element, window.element) else { finish(); return nil }
        return lock.withLock {
            guard !done else { return nil }
            done = true
            window.restore()
            return target
        }
    }

    func finish() {
        lock.withLock {
            guard !done else { return }
            done = true
            defer { window.restore() }
            do { try window.apply(target, in: bounds) }
            catch { DispatchQueue.main.async { NSSound.beep() } }
        }
    }
}
