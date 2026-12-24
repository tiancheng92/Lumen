import AppKit
import Carbon.HIToolbox

@MainActor @Observable
final class KeyDisplay {
    private let store: Store
    private(set) var enabled: Bool
    private var recording = false
    private var suspended = false
    private var tap: CFMachPort?
    private var panel: KeycapPanel?
    private var area: CGRect?
    private var application: pid_t?
    private var keyboard = KeyboardState()

    init(store: Store) throws {
        self.store = store
        enabled = try store.get("desktop_show_keys") == "1"
    }

    func setEnabled(_ value: Bool) throws {
        guard value != enabled else { return }
        if value && !recording && !suspended { try listen() }
        do { try store.set("desktop_show_keys", value ? "1" : "0") }
        catch {
            if value && !recording { stop() }
            throw error
        }
        enabled = value
        if !value && !recording { stop() }
    }

    func suspend() {
        suspended = true
        stop()
    }

    func resume() {
        suspended = false
        guard !recording, enabled, tap == nil else { return }
        do { try listen(request: false) }
        catch { try? setEnabled(false) }
    }

    func beginRecording(on screen: NSScreen, target: ScreenRecording.Target, showKeys: Bool) throws -> KeycapPanel? {
        // Suspend the desktop overlay even when the recording has no overlay of its own.
        recording = true
        stop()
        guard showKeys else { return nil }
        let frame = screen.frame
        switch target {
        case .application(let pid):
            application = pid
            area = screen.visibleFrame
            panel = KeycapPanel(avoiding: pid == getpid() ? frame : nil)
        case .display: area = frame
        case .region(let rect):
            guard let aligned = ScreenRecording.alignedRegion(rect) else { throw LumenError("录屏区域已不可用。") }
            area = screen.visibleFrame
            panel = KeycapPanel(avoiding: aligned.offsetBy(dx: frame.minX, dy: frame.minY))
        }
        try listen()
        return panel
    }

    func endRecording() {
        recording = false
        stop()
        if !suspended { resume() }
    }

    private func listen(request: Bool = true) throws {
        guard tap == nil else { return }
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard CGPreflightListenEventAccess() || (request && CGRequestListenEventAccess()),
              let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                eventsOfInterest: mask, callback: { _, type, event, context in
                    MainActor.assumeIsolated {
                        Unmanaged<KeyDisplay>.fromOpaque(context!).takeUnretainedValue().receive(type, event)
                    }
                    return Unmanaged.passUnretained(event)
                }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            throw LumenError("请在「系统设置 → 隐私与安全性 → 输入监控」中允许 Lumen，按系统提示重新打开后再开启按键显示。")
        }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private func stop() {
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        clear()
        panel?.orderOut(nil)
        panel = nil
        area = nil
        application = nil
    }

    func clear() {
        keyboard = KeyboardState()
        panel?.clear()
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        guard let tap else { return }
        guard type == .keyDown || type == .keyUp || type == .flagsChanged else {
            clear()
            if type == .tapDisabledByTimeout { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        guard !IsSecureEventInputEnabled(), !ScreenshotController.shared.isActive,
              !((NSApp.keyWindow?.firstResponder as? NSTextView)?.delegate is NSSecureTextField),
              let app = NSWorkspace.shared.frontmostApplication,
              Self.canShow(for: app.processIdentifier, bundle: app.bundleIdentifier, recordingApp: application),
              let bounds = area ?? NSScreen.main?.visibleFrame else { clear(); return }
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
        let previous = keyboard.held
        keyboard.update(type, key: code, flags: flags)
        let current = keyboard.held
        if code == kVK_CapsLock && type == .flagsChanged {
            if panel == nil { panel = KeycapPanel() }
            panel?.show(current.union([code]), in: bounds)
            panel?.release(current, in: bounds)
        } else if current.isStrictSubset(of: previous) {
            panel?.release(current, in: bounds)
        } else if current != previous || type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            if panel == nil { panel = KeycapPanel() }
            panel?.show(current, in: bounds)
        }
    }

    static func canShow(for pid: pid_t, bundle: String?, recordingApp: pid_t?) -> Bool {
        if let recordingApp, pid != recordingApp { return false }
        switch bundle {
        case PasswordFill.bundle, "com.apple.Passwords", "com.apple.loginwindow", "com.apple.SecurityAgent": return false
        default: return true
        }
    }
}

final class KeycapPanel: NSPanel {
    weak var movie: CaptureMovie?
    private let keys = NSView()
    private var views = [TimeInterval: KeycapView]()
    private let excluded: CGRect?
    private var dismissal: Task<Void, Never>?
    private var run = KeycapRun()

    init(avoiding excluded: CGRect? = nil) {
        self.excluded = excluded
        super.init(contentRect: CGRect(x: 0, y: 0, width: 48, height: 48),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Lumen 按键提示"
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        contentView = keys
        keys.wantsLayer = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    static func placement(_ size: CGSize, in area: CGRect) -> CGRect {
        let margin = min(26, floor(min(area.width, area.height) * 0.05))
        let scale = min(1, area.width * 0.85 / size.width, area.height * 0.32 / size.height)
        let w = floor(size.width * scale), h = floor(size.height * scale)
        return CGRect(x: area.maxX - margin - w, y: area.minY + margin, width: w, height: h)
    }

    // Keep the live preview outside a region recorded verbatim. The file has its own strip.
    static func preview(_ frame: CGRect, in area: CGRect, avoiding rect: CGRect?) -> CGRect? {
        guard let rect else { return frame }
        let x = min(max(rect.maxX - frame.width, area.minX), area.maxX - frame.width)
        let below = CGRect(x: x, y: rect.minY - frame.height - 8, width: frame.width, height: frame.height)
        let above = CGRect(x: x, y: rect.maxY + 8, width: frame.width, height: frame.height)
        return [below, frame, above].first { area.contains($0) && !rect.intersects($0) }
    }

    func show(_ caps: Set<Int>, in area: CGRect) {
        let now = CACurrentMediaTime()
        let animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        run.press(caps, at: now, animated: animated)
        display(in: area)
    }

    func release(_ remaining: Set<Int>, in area: CGRect) {
        run.release(remaining, at: CACurrentMediaTime())
        display(in: area)
    }

    private func display(in area: CGRect) {
        dismissal?.cancel()
        dismissal = nil
        let now = CACurrentMediaTime()
        let animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        run.advance(to: now, animated: animated)
        guard !run.entries.isEmpty else { clear(); return }

        var next = [TimeInterval: KeycapView]()
        var width: CGFloat = 0
        for entry in run.entries {
            let view = views.removeValue(forKey: entry.appeared) ?? KeycapView()
            if view.superview == nil {
                keys.addSubview(view)
                view.wantsLayer = true
            }
            let size = view.configure(entry.codes, count: entry.count)
            if width > 0 { width += KeycapImage.gap }
            view.setFrameOrigin(CGPoint(x: width, y: 0))
            width += size.width
            next[entry.appeared] = view
        }
        for view in views.values { view.removeFromSuperview() }
        views = next
        let size = CGSize(width: width, height: KeycapImage.height)
        let desired = Self.placement(size, in: area)
        let preview = Self.preview(desired, in: area, avoiding: excluded)
        if preview == nil { orderOut(nil) }
        setFrame(preview ?? desired, display: false)
        keys.bounds = CGRect(origin: .zero, size: size)
        for entry in run.entries {
            views[entry.appeared]?.animate(entry, at: now, animated: animated)
        }
        if preview != nil && !isVisible { orderFrontRegardless() }
        if let movie {
            let images = run.entries.compactMap { entry -> KeycapImage? in
                guard let image = views[entry.appeared]?.snapshot() else { return nil }
                return KeycapImage(image: image, appeared: entry.appeared, released: entry.released)
            }
            movie.updateKeys(images, animated: animated)
        }

        // A new press can reschedule this wake-up, but never changes earlier release dates.
        if let deadline = run.nextChange(after: now, animated: animated) {
            dismissal = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, deadline - CACurrentMediaTime()))) }
                catch { return }
                self?.display(in: area)
            }
        }
    }

    func clear() {
        run = KeycapRun()
        dismissal?.cancel()
        dismissal = nil
        guard !views.isEmpty else { return }
        for view in views.values { view.removeFromSuperview() }
        views.removeAll()
        movie?.updateKeys([])
        orderOut(nil)
    }
}
