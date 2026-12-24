import AppKit
import Carbon.HIToolbox

@MainActor @Observable final class ProcessFlow {
    enum Filter: String, CaseIterable {
        case all = "全部", ports = "有端口", listening = "监听中"
    }
    struct Confirmation {
        let entry: ProcessEntry
        let force: Bool
        var title: String { force ? "强制结束" : "结束进程" }
    }

    let actions = ActionMenu()
    private let snapshot: @Sendable () async throws -> [ProcessEntry]
    private var entries: [ProcessEntry] = []
    private(set) var rows: [ProcessEntry] = []
    private(set) var task: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private(set) var message = ""
    private(set) var error: String?
    var confirmation: Confirmation?
    var filter: Filter = .all { didSet { apply() } }
    var query = "" { didSet { apply() } }
    var index = 0
    var selected: ProcessEntry? { rows.indices.contains(index) ? rows[index] : nil }
    var portCount: Int { entries.filter(\.hasPorts).count }

    func parentName(for pid: Int) -> String {
        if pid == 0 { return "kernel_task" }
        return entries.first { $0.stat.pid == pid }?.name ?? "名称不可用"
    }

    init(snapshot: @escaping @Sendable () async throws -> [ProcessEntry] = ProcessInspector.snapshot) {
        self.snapshot = snapshot
    }

    func open(query: String, portsOnly: Bool = false) {
        filter = portsOnly ? .ports : .all
        self.query = query
        refresh()
    }

    func close() {
        task?.cancel()
        task = nil
        timer?.cancel()
        timer = nil
        confirmation = nil
        actions.dismiss()
        entries = []
        rows = []
        message = ""
        error = nil
    }

    private func apply() {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace)
        let listen = filter == .listening || terms.contains("listen") || terms.contains("监听")
        let tcp = terms.contains("tcp"), udp = terms.contains("udp")
        let needsPort = filter == .ports || listen || tcp || udp
        rows = entries.compactMap { entry in
            var number: Int?
            for term in terms {
                if ["tcp", "udp", "listen", "监听"].contains(term) { continue }
                if term.hasPrefix("pid:") {
                    guard Int32(term.dropFirst(4)) == entry.pid else { return nil }
                } else if let n = Int(term.first == ":" ? term.dropFirst() : term) {
                    if term.first != ":", !needsPort, entry.pid == n,
                       entry.ports?.contains(where: { $0.number == n }) != true { continue }
                    guard number == nil || number == n else { return nil }
                    number = n
                } else if !entry.name.localizedCaseInsensitiveContains(term) &&
                            !entry.stat.name.localizedCaseInsensitiveContains(term) { return nil }
            }
            guard needsPort || number != nil else { return entry }
            // Protocol, state and number must describe the same socket.
            guard let port = entry.ports?.first(where: {
                (!listen || $0.kind == .listening) && (!tcp || $0.kind != .udp) &&
                    (!udp || $0.kind == .udp) && (number == nil || $0.number == number)
            }) else { return nil }
            var row = entry
            if number != nil || listen || tcp || udp { row.matchedPort = port }
            return row
        }
        index = 0
        message = ""
    }

    func refresh() { load(after: nil) }

    private func load(after action: Confirmation?) {
        guard task == nil, confirmation == nil, !actions.isPresented else { return }
        if timer == nil {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    self?.refresh()
                }
            }
        }
        error = nil
        message = ""
        task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.task = nil } }
            do {
                if let action {
                    try ProcessInspector.signal(action.entry, force: action.force)
                    try await Task.sleep(for: .milliseconds(250))
                }
                let next = try await snapshot()
                try Task.checkCancellation()
                let old = selected
                entries = next
                apply()
                if let old, let position = rows.firstIndex(where: { $0.pid == old.pid && $0.identity == old.identity }) {
                    index = position
                }
                if let action {
                    let alive = next.contains { $0.pid == action.entry.pid }
                    let signal = action.force ? "SIGKILL" : "SIGTERM"
                    message = alive ? "已发送 \(signal)，进程仍在运行" : "\(action.entry.name) 已退出 · PID \(action.entry.pid)"
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    func ask(force: Bool) {
        guard task == nil, confirmation == nil, let entry = selected, entry.restriction == nil else { return }
        confirmation = Confirmation(entry: entry, force: force)
    }

    func confirm() {
        guard let action = confirmation else { return }
        confirmation = nil
        load(after: action)
    }

    func showActions() {
        guard let item = selected, task == nil, confirmation == nil else { return }
        var choices: [ActionMenu.Item] = [
            .init(title: "复制 PID", icon: "doc.on.doc", keys: "⌥⌘C") { [weak self] in self?.copy(String(item.pid)) }
        ]
        if let ports = item.ports, !ports.isEmpty {
            choices.append(.init(title: "复制本地端口号", icon: "network") { [weak self] in
                self?.copy(Set(ports.map(\.number)).sorted().map(String.init).joined(separator: ", "))
            })
        }
        if item.restriction == nil {
            choices.append(.init(title: "结束进程…", icon: "stop.circle", keys: "↵", destructive: true) {
                [weak self] in self?.ask(force: false)
            })
            choices.append(.init(title: "强制结束进程…", icon: "xmark.octagon", keys: "⌃⌥⇧Q", destructive: true) {
                [weak self] in self?.ask(force: true)
            })
        }
        actions.present("\(item.name) · PID \(item.pid)", items: choices)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) {
            error = nil
            message = "已复制 \(value)"
        } else { error = "无法写入剪贴板" }
    }

    func handle(_ event: NSEvent, back: () -> Void) -> Bool {
        if actions.isPresented { return actions.handle(event) }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let code = Int(event.keyCode)
        let enter = code == kVK_Return || code == kVK_ANSI_KeypadEnter
        if (flags.isEmpty && code == kVK_Escape) || (flags == .command && code == kVK_ANSI_W) {
            if !event.isARepeat {
                if confirmation != nil { confirmation = nil } else { back() }
            }
            return true
        }
        if confirmation != nil {
            if enter, flags == .command, !event.isARepeat { confirm() }
            return enter || flags.isEmpty && code != kVK_Tab
        }
        if flags.isEmpty, code == kVK_UpArrow || code == kVK_DownArrow {
            if !rows.isEmpty { index = (index + rows.count + (code == kVK_UpArrow ? -1 : 1)) % rows.count }
            return true
        }
        if enter && flags.isEmpty {
            if !event.isARepeat { ask(force: false) }
            return true
        }
        if flags == .command && code == kVK_ANSI_K {
            if !event.isARepeat { showActions() }
            return true
        }
        switch ActionMenu.shortcut(event) {
        case "⌘R": if !event.isARepeat { refresh() }
        case "⌥⌘C": if let selected, !event.isARepeat { copy(String(selected.pid)) }
        case "⌃⌥⇧Q": if !event.isARepeat { ask(force: true) }
        default: return false
        }
        return true
    }
}
