import SwiftUI
import Carbon.HIToolbox

@MainActor @Observable
final class UninstallFlow {
    enum Page { case loading, apps, files, confirm, moving, result }
    let actions = ActionMenu()
    var page = Page.loading
    var query = "" { didSet { index = 0 } }
    var bySize = false { didSet { index = 0 } }
    var index = 0
    private(set) var selected = Set<String>()
    private(set) var preview: UninstallPreview?
    private(set) var message = ""
    private(set) var failed = false
    private(set) var willQuit = false
    private var apps: [AppEntry] = []
    private var listQuery: String?
    private var scanPath: String?
    private var task: Task<Void, Never>?
    let roots: [String]

    init(roots: [String]) { self.roots = roots }

    var navigationDepth: Int? {
        switch page {
        case .loading, .moving: nil
        case .apps: 1
        case .files: 2
        case .confirm: 3
        case .result: 4
        }
    }

    var candidates: [AppEntry] {
        query.isEmpty ? apps : apps.filter { app in
            app.title.localizedCaseInsensitiveContains(query) || app.aliases.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var chosen: [UninstallItem] { preview?.items.filter { selected.contains($0.path) } ?? [] }
    static func bytes(_ value: UInt64) -> String {
        if value < 1000 { return "\(value) B" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }

    var total: String {
        let sizes = chosen.compactMap(\.size)
        return sizes.count == selected.count ? Self.bytes(sizes.reduce(0, +)) : "大小未知"
    }

    var files: [UninstallItem] {
        let rows = preview?.items ?? []
        if page == .confirm { return chosen }
        return rows.filter { query.isEmpty || $0.path.localizedCaseInsensitiveContains(query) }.sorted {
            if bySize { return ($0.size ?? 0) > ($1.size ?? 0) }
            if $0.kind == .app || $1.kind == .app { return $1.kind != .app }
            return $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
    }

    func cancelScan() {
        if page == .loading { task?.cancel() }
    }

    func resume() {
        if page == .loading { start(scanPath) }
        if page == .confirm { page = .files }
    }

    func start(_ path: String?) {
        guard page != .moving else { return }
        actions.dismiss()
        task?.cancel()
        scanPath = path
        page = .loading
        selected = []
        preview = nil
        failed = false
        message = ""
        query = ""
        task = Task { [roots] in
            do {
                if let path {
                    let snapshot = try await Task.detached(priority: .userInitiated) {
                        try UninstallPreview.scan(path, roots: roots)
                    }.value
                    guard !Task.isCancelled else { return }
                    display(snapshot)
                } else {
                    let list = await Task.detached(priority: .userInitiated) {
                        Applications.scan(roots: roots).filter { UninstallTarget.candidate($0.path) }
                    }.value
                    guard !Task.isCancelled else { return }
                    apps = list
                    page = .apps
                }
            } catch {
                if !Task.isCancelled { finish(error.localizedDescription, failed: true) }
            }
        }
    }

    func display(_ snapshot: UninstallPreview) {
        preview = snapshot
        selected = Set(snapshot.items.filter(\.selectable).map(\.path))
        page = .files
    }

    func open(_ app: AppEntry) {
        listQuery = query
        start(app.path)
    }

    func toggle(_ item: UninstallItem) {
        guard page == .files, item.selectable else { return }
        if !selected.insert(item.path).inserted { selected.remove(item.path) }
    }

    func review() {
        guard page == .files, !selected.isEmpty, let preview else { return }
        willQuit = !preview.running.isEmpty
        page = .confirm
    }

    func commit() {
        guard page == .confirm, let preview, !selected.isEmpty else { return }
        page = .moving
        task = Task { [selected, willQuit] in
            do {
                let count = try await preview.moveToTrash(selected, roots: roots, allowQuit: willQuit)
                finish("已将 \(count) 项移到废纸篓。", failed: false)
            } catch { finish(error.localizedDescription, failed: true) }
        }
    }

    private func finish(_ text: String, failed: Bool) {
        message = text
        self.failed = failed
        page = .result
    }

    func back() -> Bool {
        if actions.isPresented { actions.dismiss(); return false }
        switch page {
        case .moving: return false
        case .confirm: page = .files; return false
        default:
            task?.cancel()
            if let listQuery {
                self.listQuery = nil
                if page == .result { start(nil); query = listQuery }
                else { page = .apps; query = listQuery; preview = nil }
                return false
            }
            return true
        }
    }

    func move(_ delta: Int) {
        let count = page == .apps ? candidates.count : files.count
        if count > 0 { index = (index + delta + count) % count }
    }
}

extension UninstallFlow {
    func fileActions() {
        guard page == .files else { return }
        let rows = files
        guard rows.indices.contains(index) else { return }
        fileActions(for: rows[index])
    }

    func fileActions(for item: UninstallItem) {
        guard page == .files || page == .confirm else { return }
        var items: [ActionMenu.Item] = []
        if page == .files, item.selectable {
            let checked = selected.contains(item.path)
            items.append(.init(title: checked ? "取消勾选" : "勾选", icon: checked ? "square" : "checkmark.square",
                               keys: "⌘↵") { [weak self] in self?.toggle(item) })
        }
        items.append(.init(title: "在访达中显示", icon: ActionMenu.finderIcon, keys: "⇧⌘O") { [weak self] in self?.reveal(item) })
        items.append(.init(title: "复制路径", icon: "doc.on.doc", keys: "⌥⌘C") { [weak self] in self?.copyPath(item) })
        actions.present(item.url.lastPathComponent, items: items)
    }

    func handleKeyEquivalent(_ event: NSEvent, back: () -> Void) -> Bool {
        if actions.handle(event) { return true }
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if flags == .command, event.keyCode == kVK_ANSI_W {
            if !event.isARepeat && page != .moving { back() }
            return true
        }
        guard page == .files, !actions.isPresented else { return false }
        if flags == .command, event.keyCode == kVK_ANSI_K {
            if !event.isARepeat { fileActions() }
            return true
        }
        guard let key = ActionMenu.shortcut(event) else { return false }
        let rows = files
        guard rows.indices.contains(index) else { return false }
        let item = rows[index]
        switch key {
        case "⌘↵": if !event.isARepeat { toggle(item) }
        case "⌥⌘C": if !event.isARepeat { copyPath(item) }
        case "⇧⌘O": if !event.isARepeat { reveal(item) }
        default: return false
        }
        return true
    }

    func handleKeyDown(_ event: NSEvent, back: () -> Void) -> Bool {
        guard event.type == .keyDown else { return false }
        if actions.isPresented { return actions.handle(event) }
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        switch Int(event.keyCode) {
        case kVK_Escape:
            if !event.isARepeat && page != .moving { back() }
        case kVK_UpArrow, kVK_DownArrow:
            guard page == .apps || page == .files else { return false }
            move(event.keyCode == kVK_UpArrow ? -1 : 1)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            guard !event.isARepeat else { return true }
            switch page {
            case .apps:
                let rows = candidates
                if rows.indices.contains(index) { open(rows[index]) }
            case .files: review()
            case .result: back()
            case .loading, .confirm, .moving: break
            }
        default: return false
        }
        return true
    }

    func reveal(_ item: UninstallItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func copyPath(_ item: UninstallItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.path, forType: .string)
    }
}
