import AppKit
import Carbon.HIToolbox

@MainActor final class AssistantGuard {
    nonisolated static let marker: Int64 = 0x4C554D4E
    private var port: CFMachPort?
    private var monitor: Any?
    private weak var engine: AssistantEngine?
    private var movement = AssistantMouseMovement()

    func start(_ engine: AssistantEngine) {
        guard self.engine == nil else { return }
        self.engine = engine
        let events: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved,
                                     .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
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
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown,
                .otherMouseDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { [weak self] event in
                if let cg = event.cgEvent { self?.receive(cg.type, cg) }
            }
        }
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        if type == .keyDown {
            if event.getIntegerValueField(.keyboardEventKeycode) == kVK_Escape { engine?.abort(reason: .escape) }
            return
        }
        guard let engine, engine.canTakeOver else { movement = AssistantMouseMovement(); return }
        let down = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
        if movement.accept(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY),
                           click: down, time: Double(event.timestamp) / 1e9, tag: event.getIntegerValueField(.eventSourceUserData)) {
            engine.pauseByUser()
        }
    }

    func stop() {
        if let port { CFMachPortInvalidate(port) }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        port = nil
        engine = nil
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
