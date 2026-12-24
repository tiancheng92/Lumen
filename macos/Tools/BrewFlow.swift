import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

extension BrewAction {
    var title: String {
        switch self {
        case .start: "启动"
        case .stop: "停止"
        case .restart: "重启"
        case .run: "临时运行"
        }
    }

    var symbol: String {
        switch self {
        case .start: "play.fill"
        case .stop: "stop.fill"
        case .restart: "arrow.clockwise"
        case .run: "play.circle"
        }
    }

    var effect: String {
        switch self {
        case .start: "立即启动，并设为登录时自动启动"
        case .stop: "停止服务并取消登录时自动启动"
        case .restart: "重新启动服务，并设为登录时自动启动"
        case .run: "仅本次运行，不注册登录自启动"
        }
    }
}

extension BrewService {
    var running: Bool { status == "started" || status == "running" }
    var stopped: Bool { status == "none" || status == "stopped" }
    var primary: BrewAction { stopped ? .start : .stop }
    var statusText: String {
        if running { return "运行中" }
        if stopped { return status == "none" ? "未启动" : "已停止" }
        if status == "scheduled" { return "已调度" }
        if status == "error" { return exitCode.map { "异常 · \($0)" } ?? "异常" }
        return status
    }

    var plist: URL? {
        guard let file else { return nil }
        let path = (file as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), path.hasSuffix(".plist") else { return nil }
        return URL(fileURLWithPath: path)
    }
}

@MainActor @Observable final class BrewFlow {
    private let brew: BrewServices
    let actions = ActionMenu()
    private(set) var services: [BrewService] = []
    private(set) var task: Task<Void, Never>?
    private var changingService = false
    private(set) var message = ""
    private(set) var error: String?
    var confirmation: BrewAction?
    var query = "" { didSet { index = 0 } }
    var index = 0

    init(brew: BrewServices = BrewServices()) { self.brew = brew }

    nonisolated static func matches(_ term: String) -> Bool {
        ["服务", "管理服务", "brew服务", "homebrew服务", "管理homebrew服务", "fuwu", "service", "services"].contains(term)
        || (term.count >= 4 && ["brewservices", "homebrewservices", "manageservices"].contains { $0.hasPrefix(term) })
    }

    var rows: [BrewService] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? services : services.filter { $0.name.localizedCaseInsensitiveContains(term) }
    }

    var selected: BrewService? {
        let list = rows
        return list.indices.contains(index) ? list[index] : nil
    }

    func open() {
        query = ""
        refresh()
    }

    func close() {
        // Closing the page should never interrupt a service change the user confirmed.
        if !changingService {
            task?.cancel()
            task = nil
        }
        actions.dismiss()
        confirmation = nil
    }

    func refresh() { execute(nil, name: nil) }

    func performPrimary() {
        if let selected { execute(selected.primary, name: selected.name) }
    }

    func confirmAll() {
        guard let action = confirmation else { return }
        confirmation = nil
        execute(action, name: nil)
    }

    private func execute(_ action: BrewAction?, name: String?) {
        guard task == nil, confirmation == nil else { return }
        actions.dismiss()
        error = nil
        let target = name ?? "全部服务"
        message = action.map { "正在\($0.title) \(target)…" } ?? "正在读取服务…"
        changingService = action != nil
        task = Task {
            defer { if !Task.isCancelled { task = nil; changingService = false } }
            if let action {
                do { try await brew.perform(action, name: name) }
                catch { self.error = error.localizedDescription }
            }
            // A failed batch may still have changed some services.
            do {
                let latest = try await brew.list()
                guard !Task.isCancelled else { return }
                let previous = selected?.name
                services = latest
                index = rows.firstIndex { $0.name == previous } ?? 0
                message = action.map { "\($0.title) \(target) · 已刷新" } ?? ""
                if action != nil, self.error == nil,
                   let failed = latest.first(where: { (name == nil || $0.name == name) && $0.status == "error" }) {
                    self.error = "\(failed.name) 服务状态异常" + (failed.exitCode.map { "，退出码 \($0)" } ?? "")
                }
            } catch {
                guard !Task.isCancelled else { return }
                services = []
                self.error = [self.error, error.localizedDescription].compactMap { $0 }.joined(separator: "\n")
            }
        }
    }

    func showActions() {
        guard let item = selected, task == nil, confirmation == nil else { return }
        let choices: [BrewAction] = item.stopped ? [.start, .run] : [.stop, .restart]
        var items = choices.map { action in
            ActionMenu.Item(title: action.title + (action == .run ? "（不设自启动）" : "服务"),
                            icon: action.symbol, keys: action == item.primary ? "↵" : action == .restart ? "⌘↵" : "") {
                [weak self] in self?.execute(action, name: item.name)
            }
        }
        if let url = item.plist {
            items.append(.init(title: "在访达中显示配置文件", icon: ActionMenu.finderIcon, keys: "⇧⌘O", startsGroup: true) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            })
            items.append(.init(title: "选择应用打开配置文件…", icon: "macwindow") { [weak self] in self?.openPlist(url) })
            items.append(.init(title: "复制配置文件路径", icon: "doc.on.doc", keys: "⌥⌘C") { [weak self] in self?.copyPath(url) })
        }
        for action in [BrewAction.start, .stop, .restart] {
            items.append(.init(title: action.title + "全部服务…", icon: action.symbol, startsGroup: action == .start,
                               destructive: action != .start) { [weak self] in self?.confirmation = action })
        }
        actions.present(item.name, items: items)
    }

    private func copyPath(_ url: URL) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(url.path, forType: .string) {
            error = nil
            message = "已复制配置文件路径"
        } else { error = "无法复制配置文件路径" }
    }

    private func openPlist(_ url: URL) {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.prompt = "打开"
        picker.message = "选择用于打开 \(url.lastPathComponent) 的应用"
        guard picker.runModal() == .OK, let app = picker.url else { return }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) { _, error in
            if let error { Task { @MainActor in NSAlert(error: error).runModal() } }
        }
    }

    func handle(_ event: NSEvent, back: () -> Void) -> Bool {
        if actions.isPresented { return actions.handle(event) }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let code = Int(event.keyCode)
        if (flags.isEmpty && code == kVK_Escape) || (flags == .command && code == kVK_ANSI_W) {
            if !event.isARepeat {
                if confirmation != nil { confirmation = nil } else { back() }
            }
            return true
        }
        guard confirmation == nil else { return false }
        if flags == .command, code == kVK_ANSI_K {
            if !event.isARepeat { showActions() }
            return true
        }
        if flags == .command, code == kVK_ANSI_R {
            if !event.isARepeat { refresh() }
            return true
        }
        if flags.isEmpty, code == kVK_UpArrow || code == kVK_DownArrow {
            let count = rows.count
            if count > 0 { index = (index + count + (code == kVK_UpArrow ? -1 : 1)) % count }
            return true
        }
        if flags.isEmpty, code == kVK_Return || code == kVK_ANSI_KeypadEnter {
            if !event.isARepeat { performPrimary() }
            return true
        }
        guard let item = selected, !event.isARepeat else { return false }
        switch ActionMenu.shortcut(event) {
        case "⌘↵" where !item.stopped: execute(.restart, name: item.name)
        case "⇧⌘O": if let url = item.plist { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case "⌥⌘C": if let url = item.plist { copyPath(url) }
        default: return false
        }
        return true
    }
}
