import AppKit
import Carbon.HIToolbox

@MainActor protocol AssistantEventSink {
    func post(_ event: CGEvent, to pid: pid_t?)
}

struct LiveAssistantEventSink: AssistantEventSink {
    func post(_ event: CGEvent, to pid: pid_t?) {
        if let pid { event.postToPid(pid) }
        else {
            AssistantGuard.echo.record(event.type, at: event.location)
            event.post(tap: .cghidEventTap)
        }
    }
}

@MainActor struct AssistantInput {
    let sink: any AssistantEventSink
    let validate: (CGPoint?) throws -> Void

    private func post(_ event: CGEvent, to pid: pid_t? = nil) {
        // Drag release and scroll events are allocated before the gesture starts.
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        event.setIntegerValueField(.eventSourceUserData, value: AssistantGuard.marker)
        sink.post(event, to: pid)
    }

    private func mouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton = .left) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        else { throw AssistantAX.stale }
        event.flags = []
        return event
    }

    private func move(_ point: CGPoint) async throws {
        try validate(point)
        post(try mouse(.mouseMoved, at: point))
        try await Task.sleep(for: .milliseconds(15))
    }

    func click(_ point: CGPoint, right: Bool = false, count: Int = 1) async throws {
        guard (1...2).contains(count) else { throw AssistantTools.invalid }
        try await move(point)
        let button: CGMouseButton = right ? .right : .left
        for i in 1...count {
            if i == 2 { try await Task.sleep(for: .milliseconds(40)) }
            try validate(point)
            let down = try mouse(right ? .rightMouseDown : .leftMouseDown, at: point, button: button)
            let up = try mouse(right ? .rightMouseUp : .leftMouseUp, at: point, button: button)
            for event in [down, up] { event.setIntegerValueField(.mouseEventClickState, value: Int64(i)) }
            post(down)
            post(up)
        }
    }

    func scroll(_ point: CGPoint, dx: Int, dy: Int) async throws {
        guard (-2000...2000).contains(dx), (-2000...2000).contains(dy), dx != 0 || dy != 0,
              let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                  wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else { throw AssistantTools.invalid }
        try await move(point)
        try validate(point)
        event.flags = []
        event.location = point
        post(event)
    }

    static func dragPoints(from start: CGPoint, to end: CGPoint) -> [CGPoint] {
        (1...9).map { i in
            let t = CGFloat(i) / 10
            return CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
        } + [end]
    }

    func drag(from start: CGPoint, to end: CGPoint) async throws {
        try await move(start)
        try validate(start)
        let up = try mouse(.leftMouseUp, at: start)
        post(try mouse(.leftMouseDown, at: start))
        // Release at the last validated point even if focus or the session changes.
        defer { post(up) }
        for point in Self.dragPoints(from: start, to: end) {
            try await Task.sleep(for: .milliseconds(18))
            try validate(point)
            let event = try mouse(.leftMouseDragged, at: point)
            up.location = point
            post(event)
        }
        try Task.checkCancellation()
    }

    func key(_ code: CGKeyCode, flags: CGEventFlags, units: [UInt16] = [], to pid: pid_t) throws {
        try validate(nil)
        guard units.count <= 20, let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { throw AssistantAX.stale }
        for event in [down, up] {
            event.flags = flags
            if !units.isEmpty { event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units) }
            post(event, to: pid)
        }
    }

    func type(_ text: String, submit: Bool, to pid: pid_t) async throws {
        var units = [UInt16]()
        for scalar in text.unicodeScalars {
            let next = scalar.utf16
            if units.count + next.count > 20 {
                try key(0, flags: [], units: units, to: pid)
                try await Task.sleep(for: .milliseconds(8))
                units.removeAll(keepingCapacity: true)
            }
            units.append(contentsOf: next)
        }
        if !units.isEmpty { try key(0, flags: [], units: units, to: pid) }
        if submit {
            try await Task.sleep(for: .milliseconds(8))
            try key(CGKeyCode(kVK_Return), flags: [], to: pid)
        }
    }
}
