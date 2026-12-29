import AppKit
import Carbon.HIToolbox

struct AssistantSyntheticEcho {
    private var recent: [(type: CGEventType, point: CGPoint, expires: ContinuousClock.Instant)] = []

    mutating func record(_ type: CGEventType, at point: CGPoint, now: ContinuousClock.Instant = .now) {
        if recent.count == 16 { recent.removeFirst() }
        recent.append((type, point, now + .milliseconds(60)))
    }

    mutating func consume(_ type: CGEventType, at point: CGPoint, tag: Int64, now: ContinuousClock.Instant = .now) -> Bool {
        guard tag == 0 || tag == AssistantGuard.marker, let index = recent.firstIndex(where: {
            $0.type == type && now < $0.expires && hypot($0.point.x - point.x, $0.point.y - point.y) <= 2
        }) else { return false }
        recent.remove(at: index)
        return true
    }
}

@MainActor final class AssistantGuard {
    nonisolated static let marker: Int64 = 0x4C554D4E
    static var echo = AssistantSyntheticEcho()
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
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if type == .keyDown || type == .keyUp || type == .flagsChanged {
            guard tag != Self.marker else { return }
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
        // Retire even a tagged echo so the next physical click at that point cannot consume its slot.
        if port == nil, Self.echo.consume(type, at: event.location, tag: tag) { return }
        guard tag != Self.marker else { return }
        let down = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
        if down { firstEscape = nil }
        guard engine.canTakeOver else { movement = AssistantMouseMovement(); return }
        if movement.accept(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY),
                           click: down, time: Double(event.timestamp) / 1e9, tag: tag) {
            engine.pauseByUser()
        }
    }

    func stop() {
        Self.echo = AssistantSyntheticEcho()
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
