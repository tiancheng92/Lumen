import AppKit
import Carbon.HIToolbox

@MainActor final class AssistantGuard {
    nonisolated static let marker: Int64 = 0x4C554D4E
    static let interruptID: UInt32 = 0 // LauncherKey starts at 1.
    private let engine: AssistantEngine
    private var port: CFMachPort?
    private var monitor: Any?
    private var localMonitor: Any?
    private var interruptKey: EventHotKeyRef?
    private var firstEscape: (time: CGEventTimestamp, released: Bool)?
    private var movement = AssistantMouseMovement()

    init(_ engine: AssistantEngine) { self.engine = engine }

    var interruptShortcut: Shortcut? { interruptKey == nil ? nil : engine.config.interruptShortcut }

    func start() {
        guard port == nil, monitor == nil, localMonitor == nil else { return }
        // If another app has taken the custom shortcut, keep double Esc available.
        interruptKey = try? engine.config.interruptShortcut?.register(id: Self.interruptID)
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                     .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let mask = events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        if CGPreflightListenEventAccess(),
           let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
               eventsOfInterest: mask, callback: { _, type, event, context in
                   MainActor.assumeIsolated {
                       let guarder = Unmanaged<AssistantGuard>.fromOpaque(context!).takeUnretainedValue()
                       guarder.receive(type, event)
                   }
                   return Unmanaged.passUnretained(event)
               }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
           let source = CFMachPortCreateRunLoopSource(nil, port, 0) {
            self.port = port
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        } else {
            let keys: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged]
            monitor = NSEvent.addGlobalMonitorForEvents(matching: keys.union([.leftMouseDown, .rightMouseDown,
                .otherMouseDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged])) { [weak self] event in
                if let cg = event.cgEvent { self?.receive(cg.type, cg) }
            }
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: keys) { [weak self] event in
                if let cg = event.cgEvent { self?.receive(cg.type, cg) }
                return event
            }
        }
    }

    func receive(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            firstEscape = nil
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        guard event.getIntegerValueField(.eventSourceUserData) != Self.marker else { return }
        if type == .keyDown || type == .keyUp || type == .flagsChanged {
            guard interruptKey == nil, engine.state != .idle, !ShortcutRecorder.isRecording,
                  event.getIntegerValueField(.keyboardEventKeycode) == kVK_Escape,
                  event.flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn]).isEmpty,
                  event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { firstEscape = nil; return }
            if type == .keyUp { firstEscape?.released = true; return }
            let now = event.timestamp
            if let firstEscape, firstEscape.released, now > firstEscape.time, now - firstEscape.time <= 400_000_000 {
                self.firstEscape = nil
                engine.abort(reason: .escape)
            } else { firstEscape = (now, false) }
            return
        }
        let down = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
        if down { firstEscape = nil }
        guard engine.canTakeOver else { movement = AssistantMouseMovement(); return }
        if movement.accept(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY),
                           click: down, time: Double(event.timestamp) / 1e9, tag: event.getIntegerValueField(.eventSourceUserData)) {
            engine.pauseByUser()
        }
    }

    func stop() {
        if let port { CFMachPortInvalidate(port) }
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let interruptKey { UnregisterEventHotKey(interruptKey) }
        monitor = nil
        localMonitor = nil
        port = nil
        interruptKey = nil
        firstEscape = nil
        movement = AssistantMouseMovement()
    }
}

struct AssistantMouseMovement {
    private var samples: [(time: Double, distance: Double)] = []
    private var distance = 0.0

    mutating func accept(dx: Double, dy: Double, click: Bool, time: Double, tag: Int64) -> Bool {
        guard tag != AssistantGuard.marker else { return false }
        if click { return true }
        while let first = samples.first, time - first.time > 0.25 {
            distance -= samples.removeFirst().distance
        }
        let delta = hypot(dx, dy)
        if delta > 0 {
            samples.append((time, delta))
            distance += delta
        }
        return distance > 24
    }
}
