import AppKit
@preconcurrency import ApplicationServices

@MainActor enum ApplicationToggle {
    // Minimizing a window can focus another window of the same application.
    private static var minimized: [NSRunningApplication: AXUIElement] = [:]
    private static let permission = LumenError("请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 Lumen 控制应用窗口。")

    static func toggle(_ url: URL) async throws {
        let target = url.resolvingSymlinksInPath()
        guard target.isFileURL, target.pathExtension.lowercased() == "app",
              target.path != Bundle.main.bundleURL.resolvingSymlinksInPath().path,
              let bundle = Bundle(url: target), let executable = bundle.executableURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw LumenError("应用不可用，请重新选择要绑定的应用。")
        }
        let workspace = NSWorkspace.shared
        let running = bundle.bundleIdentifier.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            ?? workspace.runningApplications
        let matches = running.filter {
            !$0.isTerminated && $0 != .current && $0.activationPolicy != .prohibited &&
                ($0.bundleURL?.path == target.path || $0.bundleURL?.path == url.path)
        }
        minimized = minimized.filter { !$0.key.isTerminated }
        if let app = matches.first(where: \.isActive) ?? matches.first, try toggleWindow(app) { return }

        // A running app with no windows needs a reopen event, too.
        let config = NSWorkspace.OpenConfiguration()
        config.allowsRunningApplicationSubstitution = false
        try await workspace.openApplication(at: target, configuration: config)
    }

    private static func toggleWindow(_ app: NSRunningApplication) throws -> Bool {
        guard AXIsProcessTrusted() else {
            if app.isActive { throw permission }
            return false
        }
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        let window: AXUIElement
        if let previous = minimized[app], try isMinimized(previous) {
            window = previous
        } else if let focused = try attribute(owner, kAXFocusedWindowAttribute),
                  CFGetTypeID(focused) == AXUIElementGetTypeID() {
            window = focused as! AXUIElement
            if app.isActive && !app.isHidden, try !isMinimized(window) {
                try setMinimized(window, true)
                minimized[app] = window
                return true
            }
        } else {
            let windows = try attribute(owner, kAXWindowsAttribute) as? [AXUIElement] ?? []
            guard let candidate = try windows.first(where: { try !isMinimized($0) }) ?? windows.first else { return false }
            window = candidate
        }

        return try raise(window, in: app)
    }

    static func raise(_ window: AXUIElement, in app: NSRunningApplication) throws -> Bool {
        if app.isHidden { app.unhide() }
        if try isMinimized(window) { try setMinimized(window, false) }
        minimized[app] = nil
        let activated = app.isActive || app.activate()
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        return activated
    }

    private static func attribute(_ object: AXUIElement, _ key: String) throws -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(object, 0.25)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(object, key as CFString, &value) {
        case .success: return value
        case .apiDisabled: throw permission
        case .cannotComplete: throw LumenError("应用暂时没有响应，请稍后重试。")
        default: return nil
        }
    }

    private static func isMinimized(_ window: AXUIElement) throws -> Bool {
        try attribute(window, kAXMinimizedAttribute) as? Bool == true
    }

    private static func setMinimized(_ window: AXUIElement, _ value: Bool) throws {
        switch AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, value as CFBoolean) {
        case .success: return
        case .apiDisabled: throw permission
        default: throw LumenError(value ? "当前窗口无法最小化。" : "无法恢复已最小化的窗口。")
        }
    }
}
