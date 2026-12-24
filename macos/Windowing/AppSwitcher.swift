import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox

struct SwitchKeys {
    enum Action: Equatable { case step(Int), window(Int), page(Int), accept, cancel }

    private var holding = false
    private var consumed = Set<Int>()

    mutating func handle(_ type: CGEventType, key: Int, flags: CGEventFlags) -> (action: Action?, consume: Bool) {
        if type == .keyUp { return (nil, consumed.remove(key) != nil) }
        if type == .flagsChanged, holding, !flags.contains(.maskCommand) {
            holding = false
            return (.accept, false)
        }
        guard type == .keyDown else { return (nil, false) }
        let command = flags.contains(.maskCommand) && flags.isDisjoint(with: [.maskAlternate, .maskControl])
        let action: Action
        if command && key == kVK_Tab {
            holding = true
            action = .step(flags.contains(.maskShift) ? -1 : 1)
        } else if holding {
            switch key {
            case kVK_Escape: holding = false; action = .cancel
            case kVK_Return, kVK_ANSI_KeypadEnter: holding = false; action = .accept
            case kVK_LeftArrow, kVK_ANSI_Grave: action = .step(-1)
            case kVK_RightArrow: action = .step(1)
            case kVK_UpArrow: action = .window(-1)
            case kVK_DownArrow: action = .window(1)
            case kVK_PageUp: action = .page(-1)
            case kVK_PageDown: action = .page(1)
            default: holding = false; return (.cancel, false)
            }
        } else { return (nil, false) }
        consumed.insert(key)
        return (action, true)
    }
}

// A slow layout or a modal dialog on the main thread must never delay typing in other apps.
private final class SwitchTap: @unchecked Sendable {
    private var keys = SwitchKeys() // Only accessed by the tap's run loop.
    private var port: CFMachPort!
    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private let send: @MainActor @Sendable (SwitchKeys.Action) -> Void

    init?(_ send: @escaping @MainActor @Sendable (SwitchKeys.Action) -> Void) {
        self.send = send
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: { _, type, event, context in
                let tap = Unmanaged<SwitchTap>.fromOpaque(context!).takeUnretainedValue()
                return tap.receive(type, event) ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard port != nil else { return nil }
        Thread.detachNewThread { [self] in
            Thread.current.name = "Lumen.AppSwitcher"
            let loop = CFRunLoopGetCurrent()!
            lock.withLock { runLoop = loop }
            guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return }
            CFRunLoopAddSource(loop, source, .defaultMode)
            withExtendedLifetime(self) { CFRunLoopRun() }
        }
    }

    var active: Bool { CGEvent.tapIsEnabled(tap: port) }
    func stop() {
        CFMachPortInvalidate(port)
        guard let loop = lock.withLock({ runLoop }) else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
        CFRunLoopWakeUp(loop)
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            keys = SwitchKeys()
            DispatchQueue.main.async { [send] in send(.cancel) }
            if type == .tapDisabledByTimeout { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        }
        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let result = keys.handle(type, key: key, flags: event.flags)
        if let action = result.action { DispatchQueue.main.async { [send] in send(action) } }
        return result.consume
    }
}

enum SwitcherStyle: String { case row, ring }

struct SwitchApp {
    private(set) var members: [NSRunningApplication]
    var primary: NSRunningApplication { members[0] }

    // Keep the most recently used process first, including when multiple copies are running.
    static func grouped(_ recent: [NSRunningApplication]) -> [Self] {
        var positions = [String: Int]()
        var groups = [Self]()
        for app in recent {
            let key = app.bundleIdentifier ?? app.bundleURL?.resolvingSymlinksInPath().path ?? "pid:\(app.processIdentifier)"
            if let index = positions[key] {
                groups[index].members.append(app)
            } else {
                positions[key] = groups.count
                groups.append(Self(members: [app]))
            }
        }
        return groups
    }
}

struct SwitchWindow: Sendable {
    let pid: pid_t
    let element: AXUIElement
    let title: String
    let minimized: Bool
    let frame: CGRect?
    var tab: SwitchTab?
    var label: String { tab?.title ?? title }

    static func list(pid: pid_t) -> [Self] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return [] }
        let keys = [kAXTitleAttribute, kAXMinimizedAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute] as CFArray
        var result = [Self]()
        for window in windows {
            if Task.isCancelled { break }
            AXUIElementSetMessagingTimeout(window, 0.08)
            var values: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(window, keys, [], &values)
            if status == .cannotComplete { break }
            guard status == .success, let items = values as? [AnyObject], items.count == 6,
                  items[5] as? String == kAXWindowRole, items[2] as? String != kAXFloatingWindowSubrole else { continue }
            let title = (items[0] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var origin = CGPoint.zero, size = CGSize.zero
            var frame: CGRect?
            if CFGetTypeID(items[3]) == AXValueGetTypeID(), CFGetTypeID(items[4]) == AXValueGetTypeID(),
               AXValueGetValue(items[3] as! AXValue, .cgPoint, &origin),
               AXValueGetValue(items[4] as! AXValue, .cgSize, &size) {
                frame = CGRect(origin: origin, size: size)
            }
            result.append(Self(pid: pid, element: window, title: title.isEmpty ? "窗口 \(result.count + 1)" : title,
                               minimized: items[1] as? Bool == true, frame: frame))
        }
        return result
    }
}

@MainActor @Observable
final class AppSwitcher {
    private let store: Store
    private(set) var enabled: Bool
    private(set) var style: SwitcherStyle
    private var tap: SwitchTap?
    var active: Bool { tap?.active == true }
    @ObservationIgnored weak var panel: SearchPanel?
    @ObservationIgnored private var recent: [NSRunningApplication] = []
    @ObservationIgnored private var delay: Task<Void, Never>?
    @ObservationIgnored private var hud: SwitchPanel?
    private(set) var apps: [SwitchApp] = []
    private(set) var selected = 0
    private(set) var items: [SwitchItem] = []
    private(set) var itemIndex: Int?
    private var currentTab: Int? { items.firstIndex { $0.source?.tab?.current == true } }
    var itemPage: SwitchPage { SwitchPage(count: items.count, index: itemIndex ?? currentTab ?? 0) }
    @ObservationIgnored private var pendingSteps = 0
    @ObservationIgnored private var reading: Task<Void, Never>?

    init(store: Store) throws {
        self.store = store
        enabled = try store.get("app_switcher_enabled") == "1"
        style = try SwitcherStyle(rawValue: store.get("app_switcher_style")) ?? .ring
    }

    func setStyle(_ value: SwitcherStyle) throws {
        try store.set("app_switcher_style", value.rawValue)
        style = value
    }

    func setEnabled(_ value: Bool) throws {
        try store.set("app_switcher_enabled", value ? "1" : "0")
        enabled = value
        updateTap()
    }

    func updateTap() {
        guard enabled, AXIsProcessTrusted() else { stop(); return }
        guard !active else { return }
        tap?.stop()
        tap = SwitchTap { [weak self] action in
            guard let self, enabled else { return }
            switch action {
            case .step(let delta):
                panel?.launcher.appShortcuts.resetTap()
                if !ShortcutRecorder.reportConflictIfRecording() { step(delta) }
            case .window(let delta): stepItem(delta)
            case .page(let delta): turnPage(delta)
            case .accept: finish(activate: true)
            case .cancel: finish(activate: false)
            }
        }
    }

    func stop() {
        tap?.stop()
        tap = nil
        finish(activate: false)
    }

    func remember(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular, !app.isTerminated, app != .current else { return }
        recent.removeAll { $0 == app || $0.isTerminated }
        recent.insert(app, at: 0)
    }

    // Use the window order for applications already open when Lumen started.
    private func candidates() -> [SwitchApp] {
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0 != .current
        }
        if let front = NSWorkspace.shared.frontmostApplication { remember(front) }
        recent.removeAll { !running.contains($0) }
        var others = running.filter { !recent.contains($0) }
        if others.count > 1, let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID) as? [[String: Any]] {
            for window in windows where window[kCGWindowLayer as String] as? Int == 0 {
                guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                      let index = others.firstIndex(where: { $0.processIdentifier == pid }) else { continue }
                recent.append(others.remove(at: index))
            }
        }
        recent += others
        return SwitchApp.grouped(recent)
    }

    func show() { step(1, manual: true) }

    func step(_ delta: Int, manual: Bool = false) {
        if apps.isEmpty {
            apps = candidates()
            guard !apps.isEmpty else { NSSound.beep(); return }
            selected = apps[0].primary.isActive || delta < 0 ? 0 : apps.count - 1
            let pointer = NSEvent.mouseLocation
            if manual {
                panel?.dismiss(immediately: true)
            } else {
                // Quick taps switch directly without flashing the overlay.
                delay = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    if !Task.isCancelled { self?.display(manual: false, pointer: pointer) }
                }
            }
        }
        select((selected + delta + apps.count) % apps.count)
        if manual { display(manual: true, pointer: NSEvent.mouseLocation) }
    }

    private func display(manual: Bool, pointer: NSPoint) {
        guard !apps.isEmpty, let area = SearchPanel.pointerScreen?.visibleFrame else { return }
        let window = SwitchPanel(switcher: self, area: area, pointer: pointer)
        hud = window
        if manual { window.makeKeyAndOrderFront(nil) }
        else { window.orderFrontRegardless() }
        loadItems()
    }

    private func loadItems() {
        reading?.cancel()
        items = []
        itemIndex = nil
        guard hud != nil, apps.indices.contains(selected), AXIsProcessTrusted() else { return }
        let pids = apps[selected].members.map(\.processIdentifier)
        let source = style == .ring ? apps[selected].primary.bundleURL : nil
        let bundle = style == .ring ? apps[selected].primary.bundleIdentifier : nil
        reading = Task.detached(priority: .userInitiated) { [weak self] in
            let windows = pids.flatMap { SwitchWindow.list(pid: $0) }
            let entries = SwitchTab.expand(windows, for: source).map(SwitchItem.window)
            let commands = bundle.map { SwitchCommand.list(for: $0, pid: pids[0]) } ?? []
            let list = entries + commands.map(SwitchItem.command)
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.items = list
                if !list.isEmpty && pendingSteps != 0 { stepItem(pendingSteps) }
                pendingSteps = 0
            }
        }
    }

    func select(_ index: Int) {
        guard apps.indices.contains(index) else { return }
        if itemIndex != nil { itemIndex = nil }
        guard selected != index else { return }
        pendingSteps = 0
        selected = index
        loadItems()
    }

    func selectItem(_ index: Int) {
        if items.indices.contains(index) { itemIndex = index }
    }

    func stepItem(_ delta: Int) {
        // A key can arrive before the panel delay or the accessibility reply.
        guard !items.isEmpty else {
            if !apps.isEmpty { pendingSteps += delta }
            return
        }
        let index = itemIndex ?? currentTab ?? (style == .ring && delta > 0 ? -1 : 0)
        selectItem((index + delta % items.count + items.count) % items.count)
    }

    func turnPage(_ delta: Int) {
        guard style == .ring, itemPage.total > 1 else { return }
        selectItem(itemPage.turn(delta))
    }

    func finish(activate: Bool) {
        guard apps.indices.contains(selected) else { return }
        let members = apps[selected].members
        let item = itemIndex.map { items[$0] }
        let chosen = item?.source
        reading?.cancel()
        reading = nil
        pendingSteps = 0
        itemIndex = nil
        items = []
        delay?.cancel()
        delay = nil
        hud?.switcher = nil
        hud?.orderOut(nil)
        hud?.contentView = nil
        hud = nil
        apps = []
        guard activate, let target = members.first(where: {
            !$0.isTerminated && (chosen == nil || $0.processIdentifier == chosen?.pid)
        }) else { return }
        panel?.dismiss(immediately: true)
        if let chosen, (try? ApplicationToggle.raise(chosen.element, in: target)) == true {
            if let tab = chosen.tab, !tab.current,
               AXUIElementPerformAction(tab.element, kAXPressAction as CFString) != .success { NSSound.beep() }
            return
        }
        if target.isHidden { target.unhide() }
        if !target.isActive && !target.activate() { NSSound.beep(); return }
        if case let .command(command) = item, target == members.first { command.perform(in: target) }
    }
}
