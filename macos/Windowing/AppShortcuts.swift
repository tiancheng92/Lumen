import AppKit
import Carbon.HIToolbox

enum AppShortcut: Equatable {
    case key(Shortcut)
    case doubleTap(UInt32)

    static let modifiers: [(mask: UInt32, name: String)] = [
        (UInt32(controlKey), "⌃ Control"), (UInt32(optionKey), "⌥ Option"),
        (UInt32(cmdKey), "⌘ Command"), (UInt32(shiftKey), "⇧ Shift")
    ]

    init?(rawValue: String) {
        if let key = Shortcut(rawValue: rawValue) { self = .key(key) }
        else if let modifier = Self.modifiers.first(where: { rawValue == "double:\($0.mask)" }) {
            self = .doubleTap(modifier.mask)
        } else { return nil }
    }

    var rawValue: String {
        switch self {
        case .key(let key): key.rawValue
        case .doubleTap(let mask): "double:\(mask)"
        }
    }

    @MainActor var title: String {
        switch self {
        case .key(let key): key.title
        case .doubleTap(let mask): "双击 " + (Self.modifiers.first { $0.mask == mask }?.name ?? "")
        }
    }
}

@Observable @MainActor final class AppShortcuts {
    private let store: Store
    private(set) var bindings: [String: AppShortcut]
    private(set) var conflicts = Set<String>()
    private var registrations: [String: (id: UInt32, ref: EventHotKeyRef)] = [:]
    private var nextID: UInt32 = 100
    private var globalMonitor: Any?
    private var localMonitor: Any?
    @ObservationIgnored private var tap = ModifierTap()
    var onTrigger: ((String) -> Void)?

    init(store: Store) throws {
        self.store = store
        bindings = try store.appShortcuts()
    }

    func isRegistered(_ path: String) -> Bool {
        registrations[path] != nil
    }

    func retry(isTaken: ((Shortcut) -> Bool)? = nil) {
        for (path, shortcut) in bindings where registrations[path] == nil {
            if case .key(let key) = shortcut {
                if let isTaken, isTaken(key) {
                    conflicts.insert(path)
                    continue
                }
                do { try bind(path, to: shortcut) }
                catch { conflicts.insert(path) }
            }
        }
        updateMonitors()
    }

    func bind(_ path: String, to shortcut: AppShortcut?) throws {
        let changed = bindings[path] != shortcut
        guard changed || registrations[path] == nil else { return }
        if let shortcut, let other = bindings.first(where: { $0.key != path && $0.value == shortcut }) {
            let name = URL(fileURLWithPath: other.key).deletingPathExtension().lastPathComponent
            throw LumenError("\(shortcut.title) 已绑定到 \(name)。")
        }
        var next: (id: UInt32, ref: EventHotKeyRef)?
        if case .key(let key) = shortcut {
            next = (nextID, try key.register(id: nextID))
            nextID += 1
        }
        do {
            if changed { try store.setAppShortcut(path, shortcut) }
        } catch {
            if let next { UnregisterEventHotKey(next.ref) }
            throw error
        }
        if let old = registrations[path] { UnregisterEventHotKey(old.ref) }
        registrations[path] = next
        bindings[path] = shortcut
        conflicts.remove(path)
        if changed { updateMonitors() }
    }

    func trigger(id: UInt32) {
        if let path = registrations.first(where: { $0.value.id == id })?.key { onTrigger?(path) }
    }

    func resetTap() { tap = ModifierTap() }

    func updateMonitors() {
        resetTap()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        guard onTrigger != nil, !bindings.isEmpty else { return }
        let doubleTap = AppShortcut.modifiers.contains { bindings.values.contains(.doubleTap($0.mask)) }
        if doubleTap {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: ModifierTap.events) { [weak self] event in
                self?.handleModifierEvent(event)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: doubleTap ? ModifierTap.events : .keyDown) { [weak self] event in
            guard let self else { return event }
            if doubleTap { self.handleModifierEvent(event) }
            // Some key events reach Lumen directly instead of the Carbon hotkey handler.
            if event.type == .keyDown, !ShortcutRecorder.isRecording, !self.registrations.isEmpty,
               (event.window?.firstResponder as? NSTextView)?.hasMarkedText() != true,
               let key = Shortcut(event: event),
               let path = self.registrations.keys.first(where: { self.bindings[$0] == .key(key) }) {
                if !event.isARepeat { self.onTrigger?(path) }
                return nil
            }
            return event
        }
    }

    func handleModifierEvent(_ event: NSEvent) {
        guard !ShortcutRecorder.isRecording else { resetTap(); return }
        if let mask = tap.consume(event), let path = bindings.first(where: { $0.value == .doubleTap(mask) })?.key {
            onTrigger?(path)
        }
    }
}
