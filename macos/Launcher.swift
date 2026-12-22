import SwiftUI

@MainActor @Observable
final class Launcher {
    let store: Store
    let clipboard: ClipboardHistory
    let widgets: Widgets
    let windows: WindowManager
    let appShortcuts: AppShortcuts
    private(set) var appSearchOptions: [String: AppSearchOptions]
    let appSwitcher: AppSwitcher
    let keyDisplay: KeyDisplay
    let calculator: Calculator
    let passwordList = PasswordListCache()
    private(set) var passwordAccounts: [String]
    let brew = BrewFlow()
    let processes = ProcessFlow()
    let actions = ActionMenu()
    private let limit: Int
    let appRoots: [String]
    private var catalog: Search.Catalog?
    var apps: [AppEntry] { catalog?.apps ?? [] }
    private(set) var runningPaths = Set<String>()
    private(set) var favoritePaths = Set<String>()
    private var ticket: UInt64 = 0
    @ObservationIgnored private var appWatcher: Applications.Watcher?
    @ObservationIgnored private var runningObserver: NSKeyValueObservation?
    @ObservationIgnored private var installedApps: [(app: AppEntry, resolved: String)] = []
    @ObservationIgnored private var runningBundles = Set<String>()
    @ObservationIgnored private var refreshingApps = false
    @ObservationIgnored private var rescanApps = false
    private var pending = false
    private var openAfterSearch: Bool?
    private var restarts: [NSRunningApplication: Task<Void, Never>] = [:]
    weak var panel: SearchPanel?
    weak var field: NSTextField?
    var showClipboard: () -> Void = {}
    var takeScreenshot: (CaptureMode) -> Void = { _ in }
    var toggleRecording: () -> Void = {}
    var recording: ScreenRecording?
    var recordingAction: String {
        guard let recording else { return "开始录屏" }
        return recording.isStopping ? "正在保存…" : "停止录屏"
    }
    var lockScreen: () -> Void = {}
    var showSettings: () -> Void = {}
    var showWindowSettings: () -> Void = {}
    private var lastActiveApp: NSRunningApplication?
    var windowTarget: NSRunningApplication? { panel?.previousApp ?? lastActiveApp }
    var showUninstall: (String?) -> Void = { _ in }
    var shortcut: Shortcut?
    var captureShortcut: Shortcut?
    var captureError: String?
    var recordingShortcut: Shortcut?
    var recordingError: String?
    var imageTranslationShortcut: Shortcut?
    var imageTranslationError: String?
    var ocrShortcut: Shortcut?
    var ocrError: String?
    var documentShortcut: Shortcut?
    var documentError: String?
    var lockScreenShortcut: Shortcut?
    var lockScreenError: String?
    private(set) var folders: IndexFolders
    private(set) var appearance: PanelAppearance
    static let resetDelays = [0, 15, 30, 60, 90, 180, 300, -1]
    private(set) var resetDelay: Int
    var scope: Scope
    var text = ""
    fileprivate(set) var inlineCommand: (hit: Hit, command: String, input: String)?
    var hits: [Hit] = []
    var selected = 0
    var previewedFile: Hit?
    var widgetStripReady = false
    fileprivate(set) var searchPaused = false
    var status = LumenStatus(count: 0, errors: 0, revision: 0, scanning: true)
    var message: String?

    init(store: Store, board: NSPasteboard = .general) throws {
        self.store = store
        widgets = try Widgets(store: store)
        windows = try WindowManager(store: store)
        appShortcuts = try AppShortcuts(store: store)
        appSearchOptions = try store.appSearchOptions()
        appSwitcher = try AppSwitcher(store: store)
        keyDisplay = try KeyDisplay(store: store)
        let accounts = try store.get("onepassword_accounts")
        passwordAccounts = (try? Self.parsePasswordAccounts(accounts)) ?? []
        let delay = Int(try store.get("pop_to_root_seconds")) ?? 0
        resetDelay = Self.resetDelays.contains(delay) ? delay : 0
        calculator = Calculator(store: store, board: board)
        appearance = try PanelAppearance(rawValue: store.get("panel_appearance")) ?? .standard
        clipboard = try ClipboardHistory(store: store, board: board, browsing: false)
        let limit = Int(try store.get("result_limit")) ?? 0
        guard (1...100).contains(limit), let raw = UInt8(try store.get("scope")),
              let scope = Scope(rawValue: raw) else { throw LumenError("请检查搜索范围或结果上限") }
        self.limit = limit
        self.scope = scope
        appRoots = try store.roots("application_roots")
        folders = try store.indexFolders()
        try Search.start(folders, in: store)
    }

    func setAppearance(_ next: PanelAppearance) throws {
        guard (0...100).contains(next.transparency) else { throw LumenError("透明度应在 0 到 100 之间。") }
        guard next != appearance else { return }
        try store.set("panel_appearance", next.rawValue)
        appearance = next
    }

    func apply(_ next: IndexFolders) throws {
        guard next != folders else { return }
        try store.save(next)
        do { try Search.start(next, in: store) }
        catch {
            try store.save(folders)
            throw error
        }
        folders = next
        status = lumen_status()
        resetSearchResults()
    }

    var canRebuildIndex: Bool { !folders.roots.isEmpty && !status.scanning }

    func rebuildIndex() throws {
        guard canRebuildIndex else { return }
        try Search.start(folders, in: store, rebuild: true)
        status = lumen_status()
        resetSearchResults()
    }

    private func resetSearchResults() {
        actions.dismiss()
        ticket &+= 1
        lumen_request(ticket)
        openAfterSearch = nil
        pending = false
        hits = []
        selected = 0
        if panel?.searchVisible == true { search(text) }
    }

    func setResetDelay(_ seconds: Int) throws {
        guard Self.resetDelays.contains(seconds) else { throw LumenError("无效的页面保留时间。") }
        try store.set("pop_to_root_seconds", String(seconds))
        resetDelay = seconds
        panel?.scheduleReset()
    }

    private static func parsePasswordAccounts(_ text: String) throws -> [String] {
        var seen = Set<String>()
        var accounts = [String]()
        for part in text.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            let name = part.trimmingCharacters(in: .whitespaces)
            guard part.rangeOfCharacter(from: .controlCharacters) == nil,
                  name.utf8.count <= 256 else {
                throw LumenError("1Password 账户名不能含控制字符，且每个账户名最多 256 字节。")
            }
            let lower = name.lowercased()
            guard !name.contains("://"), !lower.hasPrefix("ops_"), !name.hasPrefix("eyJ"),
                  !lower.hasPrefix("bearer "), !lower.hasPrefix("op_session_"),
                  !lower.hasPrefix("op_service_account_token"), !lower.hasPrefix("op_connect_token") else {
                throw LumenError("只需填写 1Password 账户名或 UUID，请勿输入密钥引用或令牌。")
            }
            if !name.isEmpty, seen.insert(name).inserted { accounts.append(name) }
        }
        return accounts
    }

    func savePasswordAccounts(_ text: String) throws {
        let accounts = try Self.parsePasswordAccounts(text)
        guard accounts != passwordAccounts else { return }
        try store.set("onepassword_accounts", accounts.joined(separator: "\n"))
        passwordAccounts = accounts
        passwordList.clear()
        if let panel, case .passwords = panel.page { panel.dismiss(immediately: true) }
        Task { await PasswordSDK.shared.close() }
    }

    func show() { panel?.showLauncher() }

    func binding(for action: LauncherKey) -> Shortcut? {
        switch action {
        case .search: shortcut
        case .clipboard: clipboard.shortcut
        case .capture: captureShortcut
        case .recording: recordingShortcut
        case .imageTranslation: imageTranslationShortcut
        case .ocr: ocrShortcut
        case .document: documentShortcut
        case .lockScreen: lockScreenShortcut
        }
    }

    func boundAction(for key: Shortcut) -> LauncherKey? {
        LauncherKey.allCases.first { binding(for: $0) == key }
    }

    func handleScreenShortcut(_ key: Shortcut, repeating: Bool) -> Bool {
        guard let action = boundAction(for: key),
              action == .lockScreen || action == .recording || action.captureMode != nil else { return false }
        guard !repeating, !ShortcutRecorder.reportConflictIfRecording() else { return true }
        if let mode = action.captureMode { takeScreenshot(mode) }
        else if action == .recording { toggleRecording() }
        else { lockScreen() }
        return true
    }

    func hide(restoreFocus: Bool = false) { panel?.dismiss(restoreFocus: restoreFocus) }

    fileprivate func resumeSearch(preserving: Bool) {
        if !preserving { inlineCommand = nil }
        status = lumen_status()
        refreshApps()
        search(preserving ? text : "", preserveSelection: preserving)
    }

    fileprivate func suspendSearch() {
        previewedFile = nil
        actions.dismiss()
        calculator.update("")
        ticket &+= 1
        lumen_request(ticket)
        pending = false
        openAfterSearch = nil
    }

    func observeIndex() async {
        guard !folders.roots.isEmpty else { return }
        while !Task.isCancelled {
            if !pending { updateStatus() }
            try? await Task.sleep(for: .milliseconds(600), tolerance: .milliseconds(150))
        }
    }

    private func updateStatus() {
        let new = lumen_status()
        let changed = status.count != new.count || status.scanning != new.scanning || status.revision != new.revision
        guard changed || new.errors != status.errors else { return }
        status = new
        if panel?.searchVisible == true && changed && (scope == .all || scope == .files) && (!text.isEmpty || scope == .files || !new.scanning) {
            search(text, preserveSelection: true)
        }
    }

    func refreshApps() {
        if runningObserver == nil {
            let queue = DispatchQueue(label: "Lumen.runningApplications", qos: .userInitiated)
            runningObserver = NSWorkspace.shared.observe(\.runningApplications, options: .initial) { [weak self] workspace, _ in
                let apps = workspace.runningApplications
                queue.async { [weak self] in
                    let paths = Set(apps.compactMap { $0.bundleURL?.resolvingSymlinksInPath().path })
                    DispatchQueue.main.async { [weak self] in
                        guard let self, runningBundles != paths else { return }
                        runningBundles = paths
                        if catalog != nil { publishApps(runningChanged: true) }
                    }
                }
            }
        }
        if appWatcher == nil {
            appWatcher = Applications.Watcher(roots: appRoots) { [weak self] in self?.scanApps() }
            scanApps()
        } else if catalog == nil && !refreshingApps {
            publishApps()
        }
    }

    private func scanApps() {
        if refreshingApps {
            rescanApps = true
            return
        }
        refreshingApps = true
        let scan = Task.detached(priority: .userInitiated) { [appRoots] in
            Applications.scan(roots: appRoots).filter { $0.path != Bundle.main.bundlePath }
                .map { ($0, ($0.path as NSString).resolvingSymlinksInPath) }
        }
        Task { [weak self] in
            let discovered = await scan.value
            guard let self else { return }
            refreshingApps = false
            installedApps = discovered
            publishApps()
            if rescanApps {
                rescanApps = false
                scanApps()
            }
        }
    }

    private func publishApps(runningChanged: Bool = false) {
        let running = Set(installedApps.compactMap { runningBundles.contains($0.resolved) ? $0.app.path : nil })
        if runningChanged && running == runningPaths { return }
        if running != runningPaths { runningPaths = running }
        let sorted = installedApps.map(\.app).sorted { running.contains($0.path) && !running.contains($1.path) }
        do {
            let previousUsage = catalog?.usage
            if try updateCatalog(sorted), panel?.searchVisible == true, scope != .commands,
               scope != .files || previousUsage != catalog?.usage {
                search(text, preserveSelection: true)
            }
        } catch {
            pending = false
            message = error.localizedDescription
        }
    }

    @discardableResult
    private func updateCatalog(_ apps: [AppEntry]) throws -> Bool {
        let next = try Search.Catalog(apps: apps, usage: store.usage(), favorites: store.favoritePaths())
        guard catalog != next else { return false }
        try Search.update(next, options: appSearchOptions)
        catalog = next
        favoritePaths = Set(next.favorites)
        return true
    }

    func setAppSearchOptions(_ path: String, _ options: AppSearchOptions) throws {
        let previous = appSearchOptions[path] ?? AppSearchOptions()
        guard options != previous else { return }
        var next = appSearchOptions
        next[path] = options == AppSearchOptions() ? nil : options
        try store.setAppSearchOptions(path, options)
        do {
            if let catalog { try Search.update(catalog, options: next) }
        } catch {
            try store.setAppSearchOptions(path, previous)
            throw error
        }
        appSearchOptions = next
        if scope == .all || scope == .apps { resetSearchResults() }
    }

    private func setFavorite(_ hit: Hit, enabled: Bool) {
        do {
            try store.setFavorite(hit.path, enabled: enabled)
            try updateCatalog(apps)
            message = nil
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { search(text) }
        } catch { message = error.localizedDescription }
    }

    func selectScope(_ value: Scope) {
        do {
            try store.set("scope", String(value.rawValue))
            scope = value
            search(text)
            panel?.makeFirstResponder(field)
        } catch { message = error.localizedDescription }
    }

    private static func inlineHit(for command: String) -> Hit? {
        let key = command.lowercased()
        if key == "gs" { return .google }
        return Search.translationAliases.contains(key) ? .translate : nil
    }

    func editField(_ value: String) {
        if inlineCommand != nil {
            inlineCommand?.input = value
            message = nil
        } else if scope == .all || scope == .commands, let panel, panel.searchVisible,
                  let query = DeveloperTool.query(value), let input = query.input {
            text = query.tool.rawValue
            panel.present(.developer(query.tool, input))
        } else if scope != .files, let space = value.firstIndex(where: \.isWhitespace),
                  let hit = Self.inlineHit(for: String(value[..<space])) {
            beginInline(hit, command: String(value[..<space]), input: String(value[value.index(after: space)...]))
        } else {
            search(value)
        }
    }

    var filePreviewCandidate: Hit? {
        guard !pending, !actions.isPresented, inlineCommand == nil,
              hits.indices.contains(selected), hits[selected].supportsFilePreview,
              scope == .files || (scope == .all && Self.inlineHit(for: text) == nil
                  && DeveloperTool.query(text) == nil && Search.processQuery(text) != "") else { return nil }
        return hits[selected]
    }

    var inlineCandidate: Hit? {
        guard scope != .files, inlineCommand == nil else { return nil }
        if pending { return Self.inlineHit(for: text) }
        guard hits.indices.contains(selected) else { return nil }
        let hit = hits[selected]
        return hit == .translate || hit == .google ? hit : nil
    }

    func beginInline(_ hit: Hit, command: String, input: String = "") {
        inlineCommand = (hit, command, input)
        search("")
        focusField()
    }

    func cancelInline() {
        guard let draft = inlineCommand else { return }
        inlineCommand = nil
        search(draft.command)
        focusField()
    }

    func focusField(selectAll: Bool = false) {
        guard let field else { return }
        let value = inlineCommand?.input ?? text
        if field.stringValue != value { field.stringValue = value }
        if field.currentEditor() == nil { panel?.makeFirstResponder(field) }
        if selectAll { field.currentEditor()?.selectAll(nil) }
        else { field.currentEditor()?.selectedRange = NSRange(location: value.utf16.count, length: 0) }
    }

    func submitInline() {
        guard let draft = inlineCommand else { return }
        if draft.hit == .translate {
            panel?.present(.translation(draft.input))
        } else if draft.hit == .google, let url = Search.googleURL(draft.input) {
            guard NSWorkspace.shared.open(url) else {
                message = "无法在默认浏览器中打开 Google 搜索"
                return
            }
            hide()
        }
    }

    func search(_ value: String, preserveSelection: Bool = false) {
        if !preserveSelection || value != text { previewedFile = nil }
        text = value
        message = nil
        ticket &+= 1
        lumen_request(ticket)
        if !preserveSelection { openAfterSearch = nil }
        pending = true
        calculator.update(scope == .all ? value : "")
        let calculating = calculator.result != nil
        if calculating && (!preserveSelection || hits.first != .calculation) {
            hits = [.calculation]
            selected = 0
        } else if !calculating, hits.first == .calculation {
            hits = []
            selected = 0
        }
        guard catalog != nil || scope == .files || scope == .commands else {
            if !calculating { hits = [] }
            return
        }
        Task { [ticket, scope, limit] in
            guard ticket == self.ticket else { return }
            do {
                var rows = try await Task.detached(priority: .userInitiated) {
                    try Search.query(value, scope: scope, limit: limit, ticket: ticket)
                }.value
                guard ticket == self.ticket else { return }
                let term = rows.first?.detectedInput == nil ? value.lowercased().filter { !$0.isWhitespace } : ""
                if calculating {
                    if rows.count == limit { rows.removeLast() }
                    rows.insert(.calculation, at: 0)
                } else if scope == .all || scope == .apps, term.count >= 2 {
                    let exact = Self.inlineHit(for: value)
                    if exact != nil || Search.translationAliases.contains(where: { $0.hasPrefix(term) }) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(exact ?? .translate, at: exact == nil ? rows.endIndex : 0)
                    } else if Search.uninstallAliases.contains(where: { $0.hasPrefix(term) }) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.uninstall, at: term.hasPrefix("卸载") || term.hasPrefix("uninstall") ? 0 : rows.endIndex)
                    } else if Search.switchAliases.contains(where: { $0.hasPrefix(term) }) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.switchApps, at: Search.switchAliases.contains(term) || term == "切换" ? 0 : rows.endIndex)
                    } else if scope == .all, Search.lockScreenAliases.contains(term) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.lockScreen, at: 0)
                    } else if scope == .all, Search.passwordAliases.contains(term) {
                        if rows.count == limit { rows.removeLast() }
                        let afterApp = term == "1password" && rows.first?.kind == .app
                        rows.insert(.passwords, at: afterApp ? 1 : 0)
                    } else if scope == .all, let query = DeveloperTool.query(value) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(query.tool.hit, at: 0)
                    } else if scope == .all, BrewFlow.matches(term) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.brew, at: 0)
                    } else if scope == .all, Search.processQuery(value) != nil {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.processes, at: 0)
                    } else if scope == .all, Search.ocrAliases.contains(term) || term == "oc" {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.ocr, at: 0)
                    } else if scope == .all, Search.documentAliases.contains(term) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.document, at: 0)
                    } else if scope == .all, Search.recordingAliases.contains(term) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.recording, at: 0)
                    } else if scope == .all, Search.keyDisplayAliases.contains(where: { $0.hasPrefix(term) }) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.keyDisplay, at: Search.keyDisplayAliases.contains(term) ? 0 : rows.endIndex)
                    } else if scope == .all, Search.captureAliases.contains(where: { $0.hasPrefix(term) }) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.screenshot, at: Search.captureAliases.contains(term) ? 0 : rows.endIndex)
                    } else if scope == .all, Search.imageTranslationAliases.contains(where: { $0.hasPrefix(term) }) {
                        if rows.count == limit { rows.removeLast() }
                        rows.insert(.imageTranslation, at: 0)
                    } else if scope == .all {
                        let commands = WindowCommand.matching(term)
                        if !commands.isEmpty {
                            let exact = commands.contains { $0.title == term || $0.rawValue.lowercased().replacingOccurrences(of: " ", with: "") == term }
                            let matches = commands.prefix(limit).map(\.hit)
                            rows = Array(rows.prefix(limit - matches.count))
                            rows.insert(contentsOf: matches, at: exact || term.hasPrefix("窗口") ? 0 : rows.endIndex)
                        }
                    }
                }
                let path = preserveSelection && (selected != 0 || actions.isPresented || previewedFile != nil)
                    && hits.indices.contains(selected) ? hits[selected].path : nil
                selected = rows.firstIndex { $0.path == path } ?? 0
                if rows != hits { hits = rows }
                if let previewedFile, !rows.contains(previewedFile) { self.previewedFile = nil }
                pending = false
                if let reveal = openAfterSearch {
                    openAfterSearch = nil
                    open(reveal: reveal)
                }
            } catch {
                guard ticket == self.ticket else { return }
                hits = calculating ? [.calculation] : []
                previewedFile = nil
                pending = false
                message = error.localizedDescription
            }
        }
    }

    func move(_ delta: Int) {
        guard !hits.isEmpty else { return }
        selected = (selected + delta + hits.count) % hits.count
    }

    func showActions(for hit: Hit) {
        guard hit.kind != .command, let index = hits.firstIndex(of: hit) else { return }
        previewedFile = nil
        panel?.makeFirstResponder(nil)
        selected = index
        openAfterSearch = nil
        actions.present(hit.title, items: actionItems(for: hit))
    }

    func handleActionKey(_ event: NSEvent) -> Bool {
        if actions.isPresented { return actions.handle(event) }
        guard let key = ActionMenu.shortcut(event), key != "⌘↵", hits.indices.contains(selected),
              hits[selected].kind != .command else { return false }
        guard !event.isARepeat, !pending else { return true }
        guard let item = actionItems(for: hits[selected]).first(where: { $0.keys == key }) else { return false }
        item.run()
        return true
    }

    private func actionItems(for hit: Hit) -> [ActionMenu.Item] {
        let icon = hit.kind == .app ? "macwindow" : hit.kind == .folder ? "folder" : "doc"
        var items: [ActionMenu.Item] = [
            .init(title: "打开" + hit.kind.title, icon: icon, keys: "↵") { [weak self] in self?.open(hit) },
            .init(title: "在访达中显示", icon: ActionMenu.finderIcon, keys: "⌘↵") { [weak self] in self?.open(hit, reveal: true) },
            .init(title: "在访达中显示简介", icon: ActionMenu.finderIcon, keys: "⌘I") { [weak self] in self?.showInfo(hit) }
        ]
        guard hit.kind == .app else { return items }
        items.append(.init(title: "显示包内容", icon: "folder", keys: "⌥⌘I") { [weak self] in self?.showPackage(hit) })
        let favorite = favoritePaths.contains(hit.path)
        items.append(.init(title: favorite ? "从收藏中移除" : "添加到收藏", icon: favorite ? "star.fill" : "star",
                           keys: "⇧⌘F", startsGroup: true) { [weak self] in
            self?.setFavorite(hit, enabled: !favorite)
        })
        let path = hit.url.resolvingSymlinksInPath().path
        if let app = NSWorkspace.shared.runningApplications.first(where: {
            !$0.isTerminated && $0.activationPolicy != .prohibited && $0 != .current &&
            $0.bundleIdentifier != "com.apple.finder" && ($0.bundleURL?.path == hit.path || $0.bundleURL?.path == path)
        }) {
            items.append(.init(title: "关闭应用", icon: "xmark.circle", keys: "⌃⇧Q", startsGroup: true) { [weak self] in
                self?.quit(app, title: hit.title)
            })
            items.append(.init(title: "重启应用", icon: "arrow.clockwise", keys: "⌘R") { [weak self] in
                self?.quit(app, title: hit.title, restart: true)
            })
            items.append(.init(title: "强制退出应用…", icon: "xmark.circle.fill", keys: "⌃⌥⇧Q", destructive: true) { [weak self] in
                self?.confirmForceQuit(app, title: hit.title)
            })
        }
        if UninstallTarget.allows(hit.path) {
            items.append(.init(title: "卸载应用…", icon: "trash", destructive: true) { [weak self] in
                self?.showUninstall(hit.path)
            })
        }
        return items
    }

    private func quit(_ app: NSRunningApplication, title: String, restart: Bool = false) {
        restarts.removeValue(forKey: app)?.cancel()
        guard !app.isTerminated, let url = app.bundleURL, app.terminate() else {
            message = "无法请求关闭「\(title)」，请检查应用是否仍在运行"
            return
        }
        hide()
        guard restart else { return }
        // A successful quit request can still be cancelled in the app's save dialog.
        let deadline = ContinuousClock.now + .seconds(10)
        restarts[app] = Task {
            defer { if !Task.isCancelled { restarts[app] = nil } }
            while !app.isTerminated && .now < deadline {
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            }
            guard !Task.isCancelled, .now < deadline, app.isTerminated else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.allowsRunningApplicationSubstitution = false
            do { try await NSWorkspace.shared.openApplication(at: url, configuration: config) }
            catch { NSAlert(error: error).runModal() }
        }
    }

    private func confirmForceQuit(_ app: NSRunningApplication, title: String) {
        guard !app.isTerminated else { message = "该应用已退出"; return }
        hide()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "强制退出「\(title)」？"
        alert.informativeText = "未保存的更改可能会丢失。"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: "强制退出").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn, !app.isTerminated else { return }
        restarts.removeValue(forKey: app)?.cancel()
        if !app.forceTerminate() {
            NSAlert(error: LumenError("无法强制退出「\(title)」")).runModal()
        }
    }

    private func showInfo(_ hit: Hit) {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        guard FileManager.default.fileExists(atPath: hit.path),
              board.writeObjects([hit.url as NSURL]), NSPerformService("Finder/Show Info", board) else {
            message = "无法显示简介，请在访达中选中该项目后按 ⌘I"
            return
        }
        hide()
    }

    private func showPackage(_ hit: Hit) {
        // Select a child so Finder opens the package itself instead of launching it.
        let contents = hit.url.appendingPathComponent("Contents", isDirectory: true)
        guard FileManager.default.fileExists(atPath: contents.path) else {
            message = "找不到该应用的 Contents 目录"
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([contents])
        hide()
    }

    func open(reveal: Bool = false) {
        if hits.indices.contains(selected), hits[selected] == .calculation {
            if reveal { calculator.copy() }
            return
        }
        if pending {
            openAfterSearch = reveal
            return
        }
        guard hits.indices.contains(selected) else { NSSound.beep(); return }
        open(hits[selected], reveal: reveal)
    }

    // A reopen event can arrive after Lumen has already taken focus.
    func rememberWindowTarget(_ app: NSRunningApplication?) {
        if let app, app != .current {
            lastActiveApp = app
            appSwitcher.remember(app)
        }
    }

    func arrange(_ command: WindowCommand) {
        let target = panel?.isPresented == true ? windowTarget : NSWorkspace.shared.frontmostApplication
        guard let target, target != .current, !target.isTerminated else {
            if panel?.searchVisible == true { message = "请先选中要调整的窗口，再唤起搜索。" }
            else { NSSound.beep() }
            return
        }
        do {
            try windows.run(command, pid: target.processIdentifier)
            hide()
            if NSApp.isActive { target.activate() }
        } catch {
            if panel?.searchVisible == true { message = error.localizedDescription }
            else if error is WindowAccess.PermissionDenied { showWindowSettings() }
            else { NSSound.beep() }
        }
    }

    private func open(_ hit: Hit, reveal: Bool = false) {
        if hit.kind == .command {
            if hit == .translate { panel?.present(.translation("")) }
            else if hit == .google { beginInline(hit, command: text) }
            else if hit == .switchApps { appSwitcher.show() }
            else if hit == .lockScreen { lockScreen() }
            else if hit == .recording {
                panel?.dismiss(restoreFocus: true, immediately: true)
                toggleRecording()
            }
            else if hit == .keyDisplay {
                do {
                    try keyDisplay.setEnabled(!keyDisplay.enabled)
                    hide(restoreFocus: true)
                } catch { message = error.localizedDescription }
            }
            else if let mode = hit.captureKey?.captureMode {
                panel?.dismiss(restoreFocus: true, immediately: true)
                takeScreenshot(mode)
            }
            else if hit == .uninstall { showUninstall(nil) }
            else if hit == .brew { panel?.present(.brew) }
            else if let tool = hit.developerTool {
                panel?.present(.developer(tool, hit.detectedInput ?? DeveloperTool.query(text)?.input ?? ""))
            }
            else if hit == .processes { panel?.present(.processes(Search.processQuery(text) ?? "")) }
            else if hit == .passwords, let panel { panel.present(.passwords(PasswordFlow(panel: panel))) }
            else if let command = hit.windowCommand { arrange(command) }
            return
        }
        guard FileManager.default.fileExists(atPath: hit.path) else {
            message = "找不到该项目，可能已移动或删除"
            return
        }
        if reveal {
            NSWorkspace.shared.activateFileViewerSelecting([hit.url])
        } else if !NSWorkspace.shared.open(hit.url) {
            message = "无法打开所选项目，请检查访问权限或默认应用"
            return
        }
        hide()
        do {
            try store.record(hit.path)
            try updateCatalog(apps)
        } catch { NSAlert(error: error).runModal() }
    }
}

final class SearchPanel: NSPanel {
    static let size = NSSize(width: 750, height: 475)
    enum Page {
        case search, clipboard, translation(String), uninstall(UninstallFlow), widgets, brew
        case processes(String), passwords(PasswordFlow), developer(DeveloperTool, String)
    }

    let launcher: Launcher
    private let searchView: NSHostingView<PanelView>
    private(set) var page = Page.search
    private(set) var previousApp: NSRunningApplication?
    private var searchFrame: NSRect?
    private var dismissal: Task<Void, Never>?
    private var savedPage: (page: Page, view: NSView, closed: ContinuousClock.Instant)?
    private var resetTask: Task<Void, Never>?
    private weak var lastInput: NSView?
    private var lastSelection = NSRange()
    private var lastSearchKey: (TimeInterval, UInt16)?
    private var editingActions = false
    private(set) var switchingPage = false
    var clipboardSettings: () -> Void = {}
    var translationSettings: () -> Void = {}
    var translationReturn: ((_ copy: Bool) -> Void)?
    var canGoBackToSearch: Bool { searchFrame != nil }
    var isPresented: Bool { isVisible && dismissal == nil }
    var searchVisible: Bool { isPresented && contentView === searchView }
    override var canBecomeKey: Bool { dismissal == nil }

    init(_ launcher: Launcher) {
        self.launcher = launcher
        searchView = NSHostingView(rootView: PanelView(launcher: launcher))
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        launcher.panel = self
        launcher.appSwitcher.panel = self
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    }

    func toggleSearch() {
        if isPresented, case .clipboard = page { showLauncher() }
        else if isPresented { dismiss(restoreFocus: true) }
        else { showLauncher() }
    }

    fileprivate func showLauncher() {
        if isPresented {
            guard case .clipboard = page else { makeKeyAndOrderFront(nil); return }
        }
        guard leavePage() else { return }
        if let savedPage, launcher.resetDelay >= 0,
           savedPage.closed + .seconds(launcher.resetDelay) <= .now { clearPage() }
        showPage(savedPage?.page ?? .search, restoring: savedPage?.view)
    }

    private func rememberPage() {
        guard let contentView, launcher.resetDelay != 0 else { return }
        if case .clipboard = page { return }
        if case .passwords = page { return }
        if case .search = page, launcher.text.isEmpty, launcher.inlineCommand == nil, launcher.selected == 0 { return }
        savedPage = (page, contentView, .now)
        scheduleReset()
    }

    fileprivate func scheduleReset() {
        resetTask?.cancel()
        guard let savedPage, launcher.resetDelay >= 0 else { return }
        let deadline = savedPage.closed + .seconds(launcher.resetDelay)
        guard deadline > .now else { clearPage(); return }
        resetTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            if !Task.isCancelled { self?.clearPage() }
        }
    }

    private func clearPage() {
        savedPage = nil
        launcher.inlineCommand = nil
        if !launcher.text.isEmpty || launcher.selected != 0 { launcher.search("") }
    }

    func toggleClipboard() {
        if isPresented, case .clipboard = page { dismiss(restoreFocus: true) }
        else { present(.clipboard) }
    }

    func showUninstall(_ path: String?) {
        let flow = UninstallFlow(roots: launcher.appRoots)
        guard leavePage() else { return }
        flow.start(path)
        showPage(.uninstall(flow))
    }

    func showWidgets() {
        if case .widgets = page, isPresented { makeKeyAndOrderFront(nil); return }
        present(.widgets)
    }

    func back() {
        switch page {
        case .uninstall(let flow):
            if flow.back() { present(.search) }
        case .clipboard, .widgets, .translation, .brew, .processes, .passwords, .developer:
            if canGoBackToSearch { present(.search) }
            else { dismiss(restoreFocus: true) }
        default: dismiss(restoreFocus: true)
        }
    }

    private func leavePage(dismissing: Bool = false) -> Bool {
        switch page {
        case .widgets, .translation, .developer: break
        case .brew: launcher.brew.close()
        case .processes: launcher.processes.close()
        case .passwords(let flow): flow.close()
        case .search: launcher.suspendSearch()
        case .clipboard:
            if !dismissing { launcher.clipboard.closePanel() }
        case .uninstall(let flow):
            guard flow.page != .moving else { return false }
            flow.actions.dismiss()
            flow.cancelScan()
        }
        return true
    }

    fileprivate func present(_ next: Page) {
        guard leavePage() else { return }
        showPage(next)
    }

    private func showPage(_ next: Page, restoring: NSView? = nil) {
        let opening = !isPresented
        if opening {
            dismissal?.cancel()
            dismissal = nil
            previousApp = NSApp.isActive ? nil : NSWorkspace.shared.frontmostApplication
        } else if case .search = page {
            searchFrame = frame
        }
        // Capture the clipboard source before requesting focus, then lay out during activation.
        if case .clipboard = next {
            if !opening { rememberPage() }
            launcher.clipboard.poll()
        } else {
            resetTask?.cancel()
            if opening && restoring == nil && savedPage != nil { clearPage() }
            savedPage = nil
            if restoring != nil { searchFrame = defaultFrame() }
        }
        NSApp.activate()
        var orderedBeforeLayout = false
        if opening, case .search = next, contentView !== searchView {
            // Overlap activation with the initial SwiftUI layout.
            contentView = nil
            makeKeyAndOrderFront(nil)
            orderedBeforeLayout = true
        }
        makeFirstResponder(nil)
        lastSearchKey = nil
        page = next
        switch next {
        case .search:
            title = "Lumen · 流光一闪"
            launcher.resumeSearch(preserving: canGoBackToSearch)
            display(searchView, in: searchFrame ?? defaultFrame())
            launcher.focusField(selectAll: launcher.inlineCommand == nil)
            searchFrame = nil
        case .clipboard:
            title = "Lumen · 剪贴板历史"
            launcher.clipboard.openPanel()
            displayHistory()
        case .developer(let tool, let input):
            title = "Lumen · " + tool.hit.title
            let view = DeveloperView(panel: self, tool: tool, input: input).lumenPanel(launcher.appearance)
            display(NSHostingView(rootView: view), in: searchFrame ?? defaultFrame(), reusing: restoring)
            restoreInputFocus()
        case .translation(let input):
            title = "Lumen · 翻译"
            let view = TranslationView(panel: self, input: input)
                .lumenPanel(launcher.appearance)
            display(NSHostingView(rootView: view), in: searchFrame ?? defaultFrame(), reusing: restoring)
        case .uninstall(let flow):
            title = "Lumen · 卸载应用"
            if restoring != nil { flow.resume() }
            let view = UninstallView(flow: flow, panel: self).lumenPanel(launcher.appearance)
            display(NSHostingView(rootView: view), in: searchFrame ?? defaultFrame(), reusing: restoring)
        case .passwords(let flow):
            title = "Lumen · 1Password"
            let view = PasswordView(flow: flow, panel: self).lumenPanel(launcher.appearance)
            display(NSHostingView(rootView: view), in: searchFrame ?? defaultFrame())
            flow.refresh(useCache: true)
        case .brew:
            title = "Lumen · Homebrew 服务"
            if restoring == nil { launcher.brew.open() }
            else { launcher.brew.refresh() }
            let view = BrewView(flow: launcher.brew, panel: self).lumenPanel(launcher.appearance)
            display(NSHostingView(rootView: view), in: searchFrame ?? defaultFrame(), reusing: restoring)
        case .processes(let query):
            title = "Lumen · 进程与端口"
            if restoring == nil {
                let command = launcher.text.split(whereSeparator: \.isWhitespace).first?.lowercased() ?? ""
                launcher.processes.open(query: query, portsOnly: Search.portAliases.contains(command))
            }
            else { launcher.processes.refresh() }
            let view = ProcessView(flow: launcher.processes, panel: self).lumenPanel(launcher.appearance)
            display(NSHostingView(rootView: view), in: searchFrame ?? defaultFrame(), reusing: restoring)
        case .widgets:
            title = "Lumen · 管理小组件"
            let view = WidgetManager(panel: self).lumenPanel(launcher.appearance)
            let area = Self.pointerScreen?.visibleFrame ?? defaultFrame()
            let size = NSSize(width: min(830, area.width - 24), height: min(620, area.height - 24))
            let rect = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                              width: size.width, height: size.height)
            display(NSHostingView(rootView: view), in: rect, reusing: restoring)
        }
        if opening {
            ignoresMouseEvents = false
            contentView?.animateLumen(opening: true)
        }
        if !orderedBeforeLayout { makeKeyAndOrderFront(nil) }
        if case .search = next { launcher.searchPaused = false }
    }

    static var pointerScreen: NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    private func defaultFrame(_ style: ClipboardStyle? = nil) -> NSRect {
        guard let area = Self.pointerScreen?.visibleFrame else { return frame }
        let size = switch style {
        case .cards: NSSize(width: area.width - 24, height: min(340, area.height - 20))
        case .list: NSSize(width: min(820, area.width - 24), height: min(516, area.height - 20))
        case nil: Self.size
        }
        let y = style == .cards ? area.minY + 10 : area.minY + (area.height - size.height) * 0.6
        return NSRect(origin: NSPoint(x: area.midX - size.width/2, y: y), size: size)
    }

    func displayHistory() {
        let rect = launcher.clipboard.style == .cards ? defaultFrame(.cards) : searchFrame ?? defaultFrame(.list)
        display(NSHostingView(rootView: ClipboardView(history: launcher.clipboard, panel: self)), in: rect)
    }

    private func display<V: View>(_ make: @autoclosure () -> NSHostingView<V>, in rect: NSRect, reusing view: NSView? = nil) {
        let host = (view as? NSHostingView<V>) ?? make()
        switchingPage = isPresented && contentView != nil && contentView !== host
        if contentView !== host {
            contentView?.stopLumenMotion()
            host.sizingOptions = []
            contentView = host
        }
        if frame != rect { setFrame(rect, display: true) }
        host.layoutSubtreeIfNeeded()
    }

    func dismiss(restoreFocus: Bool = false, immediately: Bool = false) {
        if immediately, let dismissal {
            dismissal.cancel()
            finishDismissal()
            return
        }
        guard isPresented, leavePage(dismissing: true) else { return }
        rememberPage()
        let target = previousApp
        previousApp = nil
        searchFrame = nil
        ignoresMouseEvents = true
        if immediately || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            finishDismissal()
        } else {
            contentView?.animateLumen(opening: false)
            dismissal = Task { [weak self] in
                try? await Task.sleep(for: .seconds(LumenStyle.closeDuration))
                guard !Task.isCancelled else { return }
                self?.finishDismissal()
            }
        }
        if restoreFocus, NSApp.isActive, let target, !target.isTerminated { target.activate() }
    }

    private func finishDismissal() {
        orderOut(nil)
        contentView?.stopLumenMotion()
        if contentView === searchView {
            // Keep the layout and accessibility tree, but end editing and stop live updates.
            makeFirstResponder(nil)
            launcher.searchPaused = true
        } else {
            contentView = nil
        }
        if savedPage == nil { clearPage() }
        if case .clipboard = page { launcher.clipboard.closePanel() }
        page = .search
        dismissal = nil
    }

    private var actionsVisible: Bool {
        if case .passwords(let flow) = page { return flow.actions.isPresented }
        if case .brew = page { return launcher.brew.actions.isPresented }
        if case .processes = page { return launcher.processes.actions.isPresented }
        if case .uninstall(let flow) = page { return flow.actions.isPresented }
        return launcher.actions.isPresented
    }

    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let editor = firstResponder as? NSTextView
        if let editor, editor.isEditable {
            // AppKit reuses the field editor. Save the owner before it detaches.
            lastInput = editor.isFieldEditor ? editor.delegate as? NSTextField : editor
            lastSelection = editor.selectedRange()
        }
        let accepted = super.makeFirstResponder(responder)
        if (firstResponder as? NSTextView)?.isEditable == true {
            editingActions = actionsVisible
        } else if accepted, editor?.isEditable == true {
            Task { [weak self] in self?.restoreInputFocus() }
        }
        return accepted
    }

    override func becomeKey() {
        super.becomeKey()
        restoreInputFocus()
    }

    private func restoreInputFocus(for event: NSEvent? = nil) {
        if let editor = firstResponder as? NSTextView {
            if editor.hasMarkedText() { return }
            if editor.isEditable {
                if editingActions == actionsVisible { return }
            } else {
                // Let the user select and copy preview text until they type or paste.
                guard let event, event.specialKey == nil, !event.modifierFlags.contains(.control),
                      !event.modifierFlags.contains(.command) || event.charactersIgnoringModifiers == "v" else { return }
            }
        }
        guard isKeyWindow, isPresented, attachedSheet == nil, NSApp.modalWindow == nil,
              let contentView else { return }
        // A key can arrive before SwiftUI applies the new page's FocusState.
        contentView.layoutSubtreeIfNeeded()
        let main = searchVisible && !launcher.actions.isPresented
        guard let input = main ? launcher.field : Self.editableInput(in: contentView, excluding: launcher.field),
              input.window === self, !input.isHiddenOrHasHiddenAncestor,
              makeFirstResponder(input) else { return }
        if input === lastInput, let editor = firstResponder as? NSTextView,
           NSMaxRange(lastSelection) <= editor.string.utf16.count {
            editor.setSelectedRange(lastSelection)
        }
    }

    static func editableInput(in view: NSView, excluding covered: NSView?) -> NSView? {
        guard !view.isHidden, view !== covered else { return nil }
        if let field = view as? NSTextField, field.isEditable, field.isEnabled { return field }
        if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor { return text }
        for child in view.subviews {
            if let input = editableInput(in: child, excluding: covered) { return input }
        }
        return nil
    }

    override func resignKey() {
        super.resignKey()
        if ScreenshotController.shared.previousWindow !== self { dismissOnFocusLoss() }
    }

    func dismissOnFocusLoss() {
        if case .uninstall = page { return }
        if case .passwords(let flow) = page, flow.busy {
            flow.checkAuthorizationFocus()
            return
        }
        if isVisible { dismiss() }
    }

    private func handleTranslationReturn(_ event: NSEvent) -> Bool {
        guard let translationReturn, event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76 else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        guard modifiers.isEmpty || modifiers == .command else { return false }
        if !event.isARepeat { translationReturn(modifiers == .command) }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard dismissal == nil else { return false }
        if event.type == .keyDown { restoreInputFocus(for: event) }
        if (firstResponder as? NSTextView)?.hasMarkedText() == true { return super.performKeyEquivalent(with: event) }
        switch page {
        case .translation, .developer:
            if handleTranslationReturn(event) { return true }
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.keyCode == 13 {
                if !event.isARepeat { back() }
                return true
            }
            return handleEditing(event) || super.performKeyEquivalent(with: event)
        case .widgets:
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               [13, 36, 76].contains(event.keyCode) {
                if !event.isARepeat { back() }
                return true
            }
            return handleEditing(event) || super.performKeyEquivalent(with: event)
        case .uninstall(let flow):
            return flow.handleKeyEquivalent(event, back: back) || handleEditing(event) || super.performKeyEquivalent(with: event)
        case .passwords(let flow):
            return flow.handle(event) || handleEditing(event) || super.performKeyEquivalent(with: event)
        case .brew:
            return launcher.brew.handle(event, back: back) || handleEditing(event) || super.performKeyEquivalent(with: event)
        case .processes:
            return launcher.processes.handle(event, back: back) || handleEditing(event) || super.performKeyEquivalent(with: event)
        case .clipboard:
            return handleEditing(event) || handleClipboardKeyEquivalent(event) || super.performKeyEquivalent(with: event)
        case .search: break
        }
        if launcher.inlineCommand != nil && !launcher.actions.isPresented {
            if event.modifierFlags.contains(.command), event.keyCode == 36 || event.keyCode == 76 { return true }
            return handleEditing(event) || super.performKeyEquivalent(with: event)
        }
        if launcher.handleActionKey(event) { return true }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "k" {
            if !event.isARepeat, launcher.hits.indices.contains(launcher.selected) {
                launcher.showActions(for: launcher.hits[launcher.selected])
            }
            return true
        }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "," {
            launcher.showSettings()
            return true
        }
        if event.modifierFlags.contains(.command), event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat { launcher.open(reveal: true) }
            return true
        }
        return handleEditing(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        // Ignore only a second delivery of the same press, never two fast presses.
        if event.type == .keyDown, case .search = page, !event.isARepeat, event.timestamp > 0,
           event.modifierFlags.isDisjoint(with: [.control, .command, .option]), event.specialKey == nil {
            let press = (event.timestamp, event.keyCode)
            if let lastSearchKey, lastSearchKey == press { return }
            lastSearchKey = press
        }
        if event.type == .keyDown { restoreInputFocus(for: event) }
        if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            if let shortcut = Shortcut(event: event), launcher.handleScreenShortcut(shortcut, repeating: event.isARepeat) { return }
            if let shortcut = launcher.clipboard.shortcut, Shortcut(event: event) == shortcut {
                if !event.isARepeat { toggleClipboard() }
                return
            }
            if let shortcut = launcher.shortcut, Shortcut(event: event) == shortcut {
                if !event.isARepeat { toggleSearch() }
                return
            }
            guard dismissal == nil else { return }
            switch page {
            case .widgets, .translation, .developer:
                if case .translation = page, handleTranslationReturn(event) { return }
                if event.keyCode == 53 {
                    if !event.isARepeat { back() }
                } else { super.sendEvent(event) }
                return
            case .uninstall(let flow):
                if !flow.handleKeyDown(event, back: back) { super.sendEvent(event) }
                return
            case .passwords(let flow):
                if !flow.handle(event) { super.sendEvent(event) }
                return
            case .brew:
                if !launcher.brew.handle(event, back: back) { super.sendEvent(event) }
                return
            case .processes:
                if !launcher.processes.handle(event, back: back) { super.sendEvent(event) }
                return
            case .clipboard:
                if !handleClipboardKeyDown(event) { super.sendEvent(event) }
                return
            case .search: break
            }
            if let draft = launcher.inlineCommand, !launcher.actions.isPresented {
                switch event.keyCode {
                case 53,
                     51 where draft.input.isEmpty:
                    if !event.isARepeat { launcher.cancelInline() }
                case 36, 76:
                    if !event.isARepeat && !event.modifierFlags.contains(.command) { launcher.submitInline() }
                default: super.sendEvent(event)
                }
                return
            }
            if launcher.handleActionKey(event) { return }
            if launcher.actions.isPresented { super.sendEvent(event); return }
            if launcher.handleFilePreview(event, editor: launcher.field?.currentEditor() as? NSTextView) { return }
            switch event.keyCode {
            case 53: if !event.isARepeat { launcher.hide(restoreFocus: true) }
            case 125: launcher.move(1)
            case 126: launcher.move(-1)
            case 36, 76: if !event.isARepeat { launcher.open(reveal: event.modifierFlags.contains(.command)) }
            case 48:
                if event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty, let hit = launcher.inlineCandidate {
                    launcher.beginInline(hit, command: launcher.text)
                    return
                }
                launcher.selectScope(launcher.scope.next(backwards: event.modifierFlags.contains(.shift)))
            default: super.sendEvent(event)
            }
        } else {
            super.sendEvent(event)
        }
    }
}
