import AppKit
import ApplicationServices

enum FullDiskAccess: String {
    case available = "已检测到"
    case unavailable = "未检测到"
    case unknown = "无法确认"

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!

    // shortcut: a protected-file probe approximates access until macOS exposes a public status API.
    static func check() -> Self {
        let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return status(for: errno) }
        close(fd)
        return .available
    }

    static func status(for failure: Int32) -> Self {
        failure == EPERM || failure == EACCES ? .unavailable : .unknown
    }

    @MainActor static func openSettings() async throws {
        let app = try await NSWorkspace.shared.open(settingsURL, configuration: .init())
        // macOS 27.3 stops at the privacy list. Never request control just to navigate.
        #if compiler(>=6.4.4)
        guard #available(macOS 27.3, *), app.bundleURL?.path == "/System/Applications/System Settings.app",
              AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionTargetBundleIdentifier as String:
                                            "com.apple.systempreferences"] as CFDictionary) else { return }
        await Task.detached {
            let settings = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(settings, 0.25)
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(150))
                guard app.isActive else { return }
                guard let windows = attribute(settings, kAXWindowsAttribute) as? [AXUIElement],
                      let window = windows.first, let row = navigationRow(in: window, depth: 8) else { continue }
                if app.isActive { AXUIElementPerformAction(row, kAXPressAction as CFString) }
                return
            }
        }.value
        #endif
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, key as CFString, &value)
        return value
    }

    // shortcut: match only known Settings navigation buttons, fall back to the list if Apple renames them.
    static func isNavigationRow(role: String, identifier: String) -> Bool {
        guard role == kAXButtonRole else { return false }
        let name = identifier.prefix { $0 != "," }
        return name == "完全磁盘访问权限_Navigator" || name == "Full Disk Access_Navigator"
    }

    private static func navigationRow(in element: AXUIElement, depth: Int) -> AXUIElement? {
        guard depth > 0, let role = attribute(element, kAXRoleAttribute) as? String else { return nil }
        if role == kAXButtonRole {
            guard let id = attribute(element, kAXIdentifierAttribute) as? String else { return nil }
            return isNavigationRow(role: role, identifier: id) ? element : nil
        }
        guard [kAXWindowRole, kAXSplitGroupRole, kAXScrollAreaRole, kAXGroupRole].contains(role),
              let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for child in children {
            if let row = navigationRow(in: child, depth: depth - 1) { return row }
        }
        return nil
    }
}
