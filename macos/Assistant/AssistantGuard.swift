import AppKit
import Carbon.HIToolbox

@MainActor final class AssistantGuard {
    static let marker: Int64 = 0x4C554D4E
    private var port: CFMachPort?
    private var monitor: Any?
    private weak var engine: AssistantEngine?

    func start(_ engine: AssistantEngine) {
        guard self.engine == nil else { return }
        self.engine = engine
        if CGPreflightListenEventAccess(),
           let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
               eventsOfInterest: 1 << CGEventType.keyDown.rawValue, callback: { _, type, event, context in
                   MainActor.assumeIsolated {
                       let guarder = Unmanaged<AssistantGuard>.fromOpaque(context!).takeUnretainedValue()
                       if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                           if let port = guarder.port { CGEvent.tapEnable(tap: port, enable: true) }
                       } else if event.getIntegerValueField(.keyboardEventKeycode) == kVK_Escape {
                           guarder.engine?.abort(reason: .escape)
                       }
                   }
                   return Unmanaged.passUnretained(event)
               }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
           let source = CFMachPortCreateRunLoopSource(nil, port, 0) {
            self.port = port
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        } else {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if event.keyCode == kVK_Escape { self?.engine?.abort(reason: .escape) }
            }
        }
    }

    func stop() {
        if let port { CFMachPortInvalidate(port) }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        port = nil
        engine = nil
    }
}
