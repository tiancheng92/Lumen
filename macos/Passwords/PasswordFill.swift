import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum PasswordFill {
    static let bundle = "com.1password.1password"

    @MainActor private static func application() throws -> URL {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle),
              OnePassword.signed(url, identifier: bundle) else {
            throw LumenError("未找到签名有效的 1Password 8。")
        }
        return url
    }

    // Only explicit viewing uses view-item, which brings the main window forward.
    @MainActor static func view(_ item: PasswordItem?) throws {
        let url = try application()
        let config = NSWorkspace.OpenConfiguration()
        config.addsToRecentItems = false
        if let item {
            guard let link = item.link else { throw LumenError("无法定位 1Password 条目。") }
            NSWorkspace.shared.open([link], withApplicationAt: url, configuration: config)
        } else {
            NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
    }

    static var quickAccess: Shortcut {
        if #available(macOS 27, *) { return Shortcut(key: kVK_ANSI_Backslash, flags: optionKey | cmdKey)! }
        return Shortcut(key: kVK_Space, flags: shiftKey | cmdKey)!
    }

    @MainActor static func fill(_ item: PasswordItem, uniqueTitle: Bool, in panel: SearchPanel) async throws {
        guard item.canFill else { throw LumenError("该条目没有可填充的网站。") }
        let url = try application()
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            .first(where: { $0.bundleURL == url && !$0.isTerminated }) else {
            throw LumenError("请先启动 1Password。")
        }
        guard AXIsProcessTrusted() else { throw LumenError("请在「隐私与安全性 → 辅助功能」中允许 Lumen。") }
        let shortcut = quickAccess
        let launcher = panel.launcher
        guard !shortcut.isSystemShortcut, !launcher.appShortcuts.bindings.values.contains(.key(shortcut)),
              !launcher.windows.shortcuts.values.contains(shortcut),
              launcher.boundAction(for: shortcut) == nil else {
            throw LumenError("1Password 快速访问键 \(shortcut.title) 与现有快捷键冲突。")
        }
        guard panel.isKeyWindow, !Task.isCancelled else { throw CancellationError() }
        let flags: CGEventFlags = shortcut.keyCode == kVK_Space ? [.maskCommand, .maskShift] : [.maskCommand, .maskAlternate]
        try send(CGKeyCode(shortcut.keyCode), flags: flags, to: nil)
        // Only the shortcut is global. Never post a query, a credential or Return to an arbitrary app.
        guard try await search(item, uniqueTitle: uniqueTitle, pid: app.processIdentifier) else {
            throw LumenError("未检测到 1Password 快速访问，请检查其快捷键是否为 \(shortcut.title)。")
        }
    }

    private static func send(_ key: CGKeyCode, flags: CGEventFlags, to pid: pid_t?) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else {
            throw LumenError("无法触发 1Password 快捷键。")
        }
        for event in [down, up] {
            event.flags = flags
            if let pid { event.postToPid(pid) }
            else { event.post(tap: .cghidEventTap) }
        }
    }

    private static func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.08)
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success ? result : nil
    }

    private static func element(_ parent: AXUIElement, _ key: String) -> AXUIElement? {
        guard let result = value(parent, key), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }

    private static func focusedSearch(_ pid: pid_t) -> AXUIElement? {
        guard let field = element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(field, &owner) == .success, owner == pid,
              let role = value(field, kAXRoleAttribute) as? String, [kAXTextFieldRole, kAXComboBoxRole].contains(role),
              let window = element(field, kAXWindowAttribute) else { return nil }
        let subrole = value(field, kAXSubroleAttribute) as? String
        guard subrole != kAXSecureTextFieldSubrole else { return nil }
        if isQuickAccess(value(window, kAXTitleAttribute) as? String) { return field }
        guard value(window, kAXMainAttribute) as? Bool == false else { return nil }
        let hint = value(field, kAXPlaceholderValueAttribute) as? String ?? ""
        guard subrole == kAXSearchFieldSubrole ||
              hint.localizedCaseInsensitiveContains("search") || hint.contains("搜索") else { return nil }
        return field
    }

    private static func isQuickAccess(_ title: String?) -> Bool {
        guard let title else { return false }
        return ["Quick Access", "快速访问", "快速存取", "快速取用"].contains { title.localizedCaseInsensitiveContains($0) }
    }

    private static func search(_ item: PasswordItem, uniqueTitle: Bool, pid: pid_t) async throws -> Bool {
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(60))
            guard let field = focusedSearch(pid), let window = element(field, kAXWindowAttribute) else { continue }
            let query = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty, !query.contains(where: { $0.isNewline }),
                  let initial = value(field, kAXValueAttribute) as? String, initial.isEmpty || initial == query,
                  AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, query as CFString) == .success else { return true }
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(95))
                guard let focus = focusedSearch(pid), CFEqual(field, focus),
                      value(field, kAXValueAttribute) as? String == query else { return true }
                guard selected(item, uniqueTitle: uniqueTitle, in: window) else { continue }
                try Task.checkCancellation()
                guard let current = focusedSearch(pid), CFEqual(field, current),
                      value(field, kAXValueAttribute) as? String == query else { return true }
                try send(CGKeyCode(kVK_Return), flags: .maskAlternate, to: pid)
                return true
            }
            // An ambiguous result stays in Quick Access for the user to select.
            return true
        }
        return false
    }

    static func matches(_ item: PasswordItem, uniqueTitle: Bool, identifier: String?, label: String?) -> Bool {
        let ids: [Substring] = (identifier ?? "").split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { $0.count == 26 }
        if !ids.isEmpty { return ids.contains(Substring(item.itemID)) }
        guard uniqueTitle, !item.title.isEmpty, let label else { return false }
        return label == item.title || label.hasPrefix(item.title + "\n")
    }

    private static func selected(_ item: PasswordItem, uniqueTitle: Bool, in window: AXUIElement) -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(160)
        let keys = [kAXRoleAttribute, kAXSelectedAttribute, kAXIdentifierAttribute,
                    "AXDOMIdentifier", kAXChildrenAttribute, kAXSelectedChildrenAttribute] as CFArray
        func visit(_ node: AXUIElement, depth: Int, selectedRow: Bool, rowID: String?, active: Bool = false) -> Bool {
            guard depth < 30, .now < deadline, !Task.isCancelled else { return false }
            AXUIElementSetMessagingTimeout(node, 0.08)
            var data: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node, keys, [], &data) == .success,
                  let values = data as? [Any], values.count == 6, let role = values[0] as? String else { return false }
            if role == kAXTextFieldRole || role == kAXTextAreaRole { return false }
            let selected = active || values[1] as? Bool == true
            let id = selected ? [values[2], values[3]].compactMap { $0 as? String }.joined(separator: " ") : rowID
            if selected || (selectedRow && role == kAXStaticTextRole) {
                if matches(item, uniqueTitle: false, identifier: id, label: nil) { return true }
                for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                    if matches(item, uniqueTitle: uniqueTitle, identifier: id, label: value(node, key) as? String) { return true }
                }
            }
            if let choices = values[5] as? [AXUIElement], !choices.isEmpty {
                return choices.count == 1 && visit(choices[0], depth: depth + 1, selectedRow: false, rowID: nil, active: true)
            }
            guard let children = values[4] as? [AXUIElement] else { return false }
            return children.contains { visit($0, depth: depth + 1, selectedRow: selected || selectedRow, rowID: id) }
        }
        return visit(window, depth: 0, selectedRow: false, rowID: nil)
    }
}
