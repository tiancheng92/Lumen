import AppKit
@preconcurrency import ApplicationServices

enum Yunshu {
    enum Action: String {
        case connect = "立即连接"
        case disconnect = "断开连接"

        static func match(_ labels: [String]) -> Self? {
            // The separate 网络准入 tab also has an 立即连接 control.
            guard labels.contains("网络区域：") else { return nil }
            let actions = labels.compactMap(Self.init(rawValue:))
            return actions.count == 1 ? actions.first : nil
        }
    }

    private static let identifier = "com.eagleyun.sase"
    private static let unavailable = LumenError("未找到可用的内网开关，请检查云枢登录和连接状态。")

    static func toggle() async throws -> String {
        guard SessionActivity.current.active else { throw CancellationError() }
        guard AXIsProcessTrusted() else {
            throw LumenError("请在「隐私与安全性 → 辅助功能」中允许 Lumen。")
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first
        guard let url = running?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
              LumenSignature.developerSigned(url, identifier: identifier, team: "585Z2747F9") else {
            throw LumenError("未找到签名有效的云枢客户端。")
        }

        let app: NSRunningApplication
        if let running, !windows(AXUIElementCreateApplication(running.processIdentifier)).isEmpty {
            app = running
        } else {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.allowsRunningApplicationSubstitution = false
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
        guard app.bundleIdentifier == identifier, app.bundleURL == url else { throw unavailable }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let deadline = ContinuousClock.now + .seconds(3)
        while windows(root).isEmpty, .now < deadline { try await Task.sleep(for: .milliseconds(100)) }
        let candidates = windows(root)
        guard candidates.count == 1, let window = candidates.first,
              value(window, kAXModalAttribute) as? Bool == false else { throw unavailable }

        let hidden = value(root, kAXHiddenAttribute) as? Bool == true
        let minimized = value(window, kAXMinimizedAttribute) as? Bool == true
        if hidden { AXUIElementSetAttributeValue(root, kAXHiddenAttribute as CFString, kCFBooleanFalse) }
        if minimized { AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
        defer {
            if value(root, kAXFrontmostAttribute) as? Bool == false {
                if minimized { AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) }
                if hidden { AXUIElementSetAttributeValue(root, kAXHiddenAttribute as CFString, kCFBooleanTrue) }
            }
        }
        // Yunshu reports AXDialog until the window has been restored.
        while value(window, kAXSubroleAttribute) as? String != kAXStandardWindowSubrole {
            guard hidden || minimized, .now < deadline else { throw unavailable }
            try await Task.sleep(for: .milliseconds(80))
        }

        let wasHome = group(in: window).map { page in
            children(page, role: kAXStaticTextRole).contains { value($0, kAXValueAttribute) as? String == "网络状态" }
        } ?? false
        try select("网络", in: window, window: window, labelY: 0.75)
        guard let page = group(in: window) else { throw unavailable }
        try select("内网连接", in: page, window: window, labelY: 0.5)
        guard let (action, button) = control(in: window) else { throw unavailable }
        guard windows(root) == [window] else { throw unavailable }
        try click(button, in: window, pid: app.processIdentifier, action: action)
        let timeout = ContinuousClock.now + .seconds(8)
        repeat {
            try await Task.sleep(for: .milliseconds(150))
            guard SessionActivity.current.active else { throw CancellationError() }
            guard !app.isTerminated else { break }
            if let (next, _) = control(in: window), next != action {
                if wasHome { try? select("主页", in: window, window: window, labelY: 0.75) }
                return action == .connect ? "云枢内网已连接" : "云枢内网已断开"
            }
        } while .now < timeout
        throw LumenError("未能确认切换结果，请在云枢中查看。")
    }

    private static func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.2)
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success ? result : nil
    }

    private static func windows(_ root: AXUIElement) -> [AXUIElement] {
        value(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    private static func children(_ element: AXUIElement, role: String) -> [AXUIElement] {
        let elements = value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        return elements.filter { value($0, kAXRoleAttribute) as? String == role }
    }

    private static func group(in parent: AXUIElement) -> AXUIElement? {
        let groups = children(parent, role: kAXGroupRole)
        return groups.count == 1 ? groups.first : nil
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let raw = value(element, "AXFrame"), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(raw as! AXValue, .cgRect, &rect), !rect.isEmpty else { return nil }
        return rect
    }

    private static func hit(_ window: AXUIElement, at point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        return AXUIElementCopyElementAtPosition(window, Float(point.x), Float(point.y), &element) == .success ? element : nil
    }

    // Yunshu exposes navigation labels only when hit-testing inside their buttons.
    private static func select(_ title: String, in parent: AXUIElement, window: AXUIElement, labelY: CGFloat) throws {
        for button in children(parent, role: kAXButtonRole) {
            guard let rect = frame(button),
                  let label = hit(window, at: CGPoint(x: rect.midX, y: rect.minY + labelY * rect.height)),
                  value(label, kAXValueAttribute) as? String == title,
                  value(button, kAXEnabledAttribute) as? Bool == true else { continue }
            guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else { throw unavailable }
            return
        }
        throw unavailable
    }

    private static func control(in window: AXUIElement) -> (Action, AXUIElement)? {
        guard let page = group(in: window), let section = group(in: page) else { return nil }
        let texts = children(section, role: kAXStaticTextRole)
        let labels = texts.map { value($0, kAXValueAttribute) as? String ?? "" }
        guard let action = Action.match(labels), let index = labels.firstIndex(of: action.rawValue),
              value(texts[index], kAXEnabledAttribute) as? Bool == true else { return nil }
        return (action, texts[index])
    }

    // The action is AXStaticText without AXPress. Address the client's window directly, never the system cursor.
    private static func click(_ button: AXUIElement, in window: AXUIElement, pid: pid_t, action: Action) throws {
        guard let bounds = frame(window), let rect = frame(button), bounds.contains(rect),
              let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
              let target = list.first(where: { entry in
                  guard entry[kCGWindowOwnerPID as String] as? pid_t == pid,
                        let box = entry[kCGWindowBounds as String] as? NSDictionary else { return false }
                  return CGRect(dictionaryRepresentation: box) == bounds
              }), let number = target[kCGWindowNumber as String] as? Int else { throw unavailable }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard let (current, element) = control(in: window), current == action, element == button,
              hit(window, at: center) == button, SessionActivity.current.active else { throw unavailable }

        // AppKit converts the event's Y from the main display origin before delivery to another process.
        let location = CGPoint(x: center.x - bounds.minX, y: CGDisplayBounds(CGMainDisplayID()).height - (center.y - bounds.minY))
        let events = [NSEvent.EventType.leftMouseDown, .leftMouseUp].compactMap { type in
            NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: number, context: nil, eventNumber: 1, clickCount: 1,
                               pressure: type == .leftMouseDown ? 1 : 0)?.cgEvent
        }
        guard events.count == 2 else { throw unavailable }
        for event in events { event.postToPid(pid) }
    }
}
