import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox

enum SwitchItem: Sendable {
    case window(SwitchWindow)
    case command(SwitchCommand)

    var source: SwitchWindow? {
        if case let .window(window) = self { return window }
        return nil
    }

    var label: String {
        switch self {
        case .window(let window): window.label
        case .command(let command): command.label
        }
    }
}

struct SwitchCommand: Sendable {
    let label: String
    let icon: String
    private let title: String
    private let element: AXUIElement

    private typealias Entry = (menu: [String], names: [String], label: String, icon: String)

    private static func entries(for bundle: String) -> [Entry] {
        switch bundle {
        case "com.apple.finder":
            [(["前往", "Go"], ["下载", "Downloads"], "下载", "arrow.down.circle"),
             (["前往", "Go"], ["个人", "Home"], "个人目录", "house"),
             (["前往", "Go"], ["前往文件夹…", "Go to Folder…"], "前往文件夹", "folder")]
        case "dev.zed.Zed":
            [(["Go", "前往"], ["Go to File…", "转到文件…"], "转到文件", "doc.text.magnifyingglass"),
             (["Go", "前往"], ["Command Palette…", "命令面板…"], "命令面板", "command"),
             (["Edit", "编辑"], ["Find in Project", "在项目中查找"], "项目内查找", "magnifyingglass")]
        case "com.tencent.xinWeChat":
            [(["编辑", "Edit"], ["搜索", "Search"], "搜索", "magnifyingglass"),
             (["窗口", "Window"], ["通讯录", "Contacts"], "通讯录", "person.2"),
             (["窗口", "Window"], ["收藏", "Favorites"], "收藏", "star")]
        case "com.openai.codex":
            [(["文件", "File"], ["新聊天", "New Chat"], "新聊天", "square.and.pencil"),
             (["视图", "View"], ["查找", "Find"], "查找", "magnifyingglass")]
        case "com.electron.lark":
            [(["历史记录", "History"], ["查看全部历史记录", "Show All History"], "全部历史记录", "clock.arrow.circlepath")]
        case "com.apple.systempreferences":
            [(["显示", "View"], ["搜索", "Search"], "搜索设置", "magnifyingglass")]
        default: []
        }
    }

    private static func value(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(item, 0.06)
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(item, key as CFString, &result) == .success ? result : nil
    }

    static func list(for bundle: String, pid: pid_t) -> [Self] {
        let entries = entries(for: bundle)
        guard !entries.isEmpty, !Task.isCancelled,
              let bar = value(AXUIElementCreateApplication(pid), kAXMenuBarAttribute),
              CFGetTypeID(bar) == AXUIElementGetTypeID() else { return [] }
        func children(_ item: AXUIElement) -> [AXUIElement] {
            value(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        var found = [String: Self]()
        let deadline = ContinuousClock.now + .milliseconds(120)
        for menu in children(bar as! AXUIElement) {
            if Task.isCancelled || .now >= deadline { break }
            guard let name = value(menu, kAXTitleAttribute) as? String else { continue }
            let options = entries.filter { $0.menu.contains(name) }
            guard !options.isEmpty, let container = children(menu).first else { continue }
            for item in children(container) {
                if Task.isCancelled || .now >= deadline { break }
                if bundle == "com.electron.lark", value(item, kAXIdentifierAttribute) as? String != "openAllHistoryPage:" { continue }
                guard let title = value(item, kAXTitleAttribute) as? String,
                      let match = options.first(where: { $0.names.contains(title.replacingOccurrences(of: "...", with: "…")) }) else { continue }
                found[match.label] = Self(label: match.label, icon: match.icon, title: title, element: item)
                if options.allSatisfy({ found[$0.label] != nil }) { break }
            }
        }
        return entries.compactMap { found[$0.label] }
    }

    static func zedKey(_ label: String, character: String, modifiers: Int) -> Int? {
        switch (label, character.uppercased(), modifiers) {
        case ("转到文件", "P", 0), ("命令面板", "P", 1): kVK_ANSI_P
        case ("项目内查找", "F", 1): kVK_ANSI_F
        default: nil
        }
    }

    // Zed exposes inactive menu items that accept AXPress without opening the picker.
    @MainActor private func performZedCommand(_ app: NSRunningApplication) -> Bool {
        guard let character = Self.value(element, kAXMenuItemCmdCharAttribute) as? String,
              let modifiers = Self.value(element, kAXMenuItemCmdModifiersAttribute) as? Int,
              let code = Self.zedKey(label, character: character, modifiers: modifiers),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false),
              app.isActive else { return false }
        for event in [down, up] {
            event.flags = modifiers == 0 ? .maskCommand : [.maskCommand, .maskShift]
            event.postToPid(app.processIdentifier)
        }
        return true
    }

    @MainActor func perform(in app: NSRunningApplication) {
        Task {
            for _ in 0..<12 where !app.isActive {
                guard !app.isTerminated else { return }
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard app.isActive, Self.value(element, kAXTitleAttribute) as? String == title else { NSSound.beep(); return }
            if app.bundleIdentifier == "dev.zed.Zed" {
                if !performZedCommand(app) { NSSound.beep() }
            } else if Self.value(element, kAXEnabledAttribute) as? Bool != true ||
                        AXUIElementPerformAction(element, kAXPressAction as CFString) != .success {
                NSSound.beep()
            }
        }
    }
}
