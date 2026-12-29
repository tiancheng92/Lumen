import os
import SwiftUI

@MainActor @Observable
final class Launcher {
    let store: Store
    let assistant: AssistantEngine
    var toggleAssistant: () -> Void = {}
    let clipboard: ClipboardHistory
    let attendance: AttendanceReminder
    let widgets: Widgets
    let windows: WindowManager
    let appShortcuts: AppShortcuts
    private(set) var appSearchOptions: [String: AppSearchOptions]
    private(set) var commandOptions: [String: CommandOption]
    var commandHotkeys: [String: HotkeyState] = [:]
    var registerCommandHotkey: ((Shortcut?, Hit, () throws -> Void) throws -> Void)?
    var onCommandHotkey: ((Hit) -> Void)?
    let appSwitcher: AppSwitcher
    let keyDisplay: KeyDisplay
    let calculator: Calculator
    let passwordList = PasswordListCache()
    private(set) var passwordAccounts: [String]
    let brew = BrewFlow()
    let processes = ProcessFlow()
    let ipLookup = IPLookupFlow()
    let music: CloudMusicPlayer
    let wallpapers: Wallpapers
    let actions = ActionMenu()
    private let limit: Int
    let appRoots: [String]
    private var catalog: Search.Catalog?
    var appUsage: [String: Int] { catalog?.usage ?? [:] }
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
    private(set) var pending = false
    private var openAfterSearch: Bool?
    @ObservationIgnored private var switchingYunshu = false
    private var restarts: [NSRunningApplication: Task<Void, Never>] = [:]
    weak var panel: SearchPanel?
    weak var field: NSTextField?
    var showClipboard: () -> Void = {}
    var takeScreenshot: (CaptureMode) -> Void = { _ in }
    var toggleRecording: () -> Void = {}
    var toggleScreenAnnotate: (NSRunningApplication?) -> Void = { _ in }
    var recording: ScreenRecording?
    var recordingAction: String {
        guard let recording else { return "选择录屏范围…" }
        return recording.isStopping ? "正在保存录屏…" : "停止录屏"
    }
    var lockScreen: () -> Void = {}
    var restartApp: () -> Void = {}
    var quitApp: () -> Void = {}
    var showSettings: (SettingsPage?) -> Void = { _ in }
    private var lastActiveApp: NSRunningApplication?
    var windowTarget: NSRunningApplication? { panel?.previousApp ?? lastActiveApp }
    var showUninstall: (String?) -> Void = { _ in }
    var hotkeys: [LauncherKey: HotkeyState] = [:]
    private(set) var folders: IndexFolders
    private(set) var appearance: PanelAppearance
    static let resetDelays = [0, 15, 30, 60, 90, 180, 300, -1]
    private(set) var resetDelay: Int
    var scope: Scope
    var text = ""
    private(set) var inlineCommand: (hit: Hit, command: String, input: String)?
    var hits: [Hit] = []
    var selected = 0
    var previewedFile: Hit?
    var widgetStripReady = false
    var searchPaused = false
    var status = LumenStatus(count: 0, errors: 0, revision: 0, scanning: true)
    var message: String?

    init(store: Store, board: NSPasteboard = .general, sessionActive: Bool = true) throws {
        self.store = store
        assistant = AssistantEngine(store: store)
        attendance = AttendanceReminder(store: store)
        music = CloudMusicPlayer(store: store)
        widgets = try Widgets(store: store)
        wallpapers = Wallpapers(store: store, widgets: widgets)
        windows = try WindowManager(store: store)
        appShortcuts = try AppShortcuts(store: store)
        appSearchOptions = try store.appSearchOptions()
        let loadedCommandOptions = try store.commandOptions()
        commandOptions = loadedCommandOptions
        Search.updateCommandOptions(loadedCommandOptions)
        appSwitcher = try AppSwitcher(store: store)
        keyDisplay = try KeyDisplay(store: store)
        let accounts = try store.get("onepassword_accounts")
        passwordAccounts = (try? Self.parsePasswordAccounts(accounts)) ?? []
        let delay = Int(try store.get("pop_to_root_seconds")) ?? 0
        resetDelay = Self.resetDelays.contains(delay) ? delay : 0
        calculator = Calculator(store: store, board: board)
        appearance = try PanelAppearance(rawValue: store.get("panel_appearance")) ?? .standard
        clipboard = try ClipboardHistory(store: store, board: board, browsing: false, sessionActive: sessionActive)
        let limit = Int(try store.get("result_limit")) ?? 0
        guard (1...100).contains(limit), let raw = UInt8(try store.get("scope")),
              let scope = Scope(rawValue: raw) else { throw LumenError("请检查搜索范围或结果上限") }
        self.limit = limit
        self.scope = scope
        appRoots = try store.roots("application_roots")
        folders = try store.indexFolders()
        try Search.start(folders, in: store)
        assistant.tools.launcher = self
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
        suspendSearch()
        hits = []
        selected = 0
        if panel?.searchVisible == true { search(text) }
    }

    func setResetDelay(_ seconds: Int) throws {
        guard Self.resetDelays.contains(seconds) else { throw LumenError("无效的页面保留时间。") }
        guard seconds != resetDelay else { return }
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
        if let panel, panel.passwordFlow != nil { panel.dismiss(immediately: true) }
        Task { await PasswordSDK.shared.close() }
    }

    func show() { panel?.showLauncher() }

    func restoreShortcuts(_ register: (Shortcut, LauncherKey) throws -> Void,
                          restoreCommands: ((Shortcut, Hit) throws -> Void)? = nil) throws {
        func restore(_ action: LauncherKey) {
            if action == .assistant && !assistant.config.enabled { return }
            do {
                if let choice = try action.saved(in: store) { try register(choice, action) }
            } catch { hotkeys[action] = .failed(error.localizedDescription) }
        }
        // Keep binding priority, and restore every group (including custom commands) before throwing any search conflict.
        restore(.search)
        restore(.clipboard)
        windows.retry { [weak self] key in self?.shortcutOwner(for: key, registeredOnly: true) != nil }
        restore(.capture)
        appShortcuts.retry { [weak self] key in self?.shortcutOwner(for: key, registeredOnly: true) != nil }
        for action in LauncherKey.allCases where ![.search, .clipboard, .capture].contains(action) {
            restore(action)
        }
        if let restoreCommands {
            restoreCommandShortcuts(restoreCommands)
        }
        if let message = hotkeys[.search]?.error { throw LumenError(message) }
    }

    func binding(for action: LauncherKey) -> Shortcut? {
        guard case .registered(let shortcut) = hotkeys[action] else { return nil }
        return shortcut
    }

    func boundAction(for key: Shortcut) -> LauncherKey? {
        LauncherKey.allCases.first { binding(for: $0) == key }
    }

    func commandOption(for hit: Hit) -> CommandOption {
        commandOptions[hit.path] ?? .default
    }

    func primaryInlineTrigger(for hit: Hit) -> String? {
        guard let descriptor = CommandCatalog.descriptor(for: hit),
              let defaultTrigger = descriptor.defaultInlineTrigger else { return nil }
        let opt = commandOption(for: hit)
        guard opt.enabled && opt.inlineEnabled else { return nil }
        return opt.inlineTrigger.isEmpty ? defaultTrigger : opt.inlineTrigger
    }

    func commandShortcut(for hit: Hit) -> Shortcut? {
        if case .registered(let shortcut) = commandHotkeys[hit.path] { return shortcut }
        if registerCommandHotkey == nil { return commandOption(for: hit).shortcut }
        return nil
    }

    func shortcutOwner(for key: Shortcut, excludingAction: LauncherKey? = nil,
                       excludingCommand: String? = nil, excludingWindow: WindowCommand? = nil,
                       excludingApp: String? = nil, registeredOnly: Bool = false) -> String? {
        if !registeredOnly, assistant.config.enabled, assistant.config.interruptShortcut == key {
            return "桌面助手快速中断"
        }
        for action in LauncherKey.allCases where action != excludingAction {
            if binding(for: action) == key { return action.displayTitle }
            if !registeredOnly, hotkeys[action]?.error != nil, (try? action.saved(in: store)) == key {
                return action.displayTitle
            }
        }
        for command in WindowCommand.allCases where command != excludingWindow {
            if registeredOnly && !windows.isRegistered(command) { continue }
            if windows.shortcuts[command] == key { return command.title }
        }
        for hit in CommandCatalog.customHotkeyCommands where hit.path != excludingCommand {
            if case .registered(let existing) = commandHotkeys[hit.path], existing == key {
                return hit.title
            }
            if !registeredOnly, commandOption(for: hit).shortcut == key {
                return hit.title
            }
        }
        for (path, binding) in appShortcuts.bindings where path != excludingApp {
            if registeredOnly && !appShortcuts.isRegistered(path) { continue }
            if case .key(let existing) = binding, existing == key {
                return apps.first { $0.path == path }?.title
                    ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            }
        }
        return nil
    }

    func setWindowShortcut(_ shortcut: Shortcut?, for command: WindowCommand) throws {
        if let shortcut, let owner = shortcutOwner(for: shortcut, excludingWindow: command) {
            throw LumenError("\(shortcut.title) 已被「\(owner)」占用。")
        }
        try windows.bind(command, to: shortcut)
    }

    func restoreCommandShortcuts(_ register: (Shortcut, Hit) throws -> Void) {
        for hit in CommandCatalog.customHotkeyCommands {
            guard let shortcut = commandOption(for: hit).shortcut else { continue }
            do { try register(shortcut, hit) }
            catch { commandHotkeys[hit.path] = .failed(error.localizedDescription) }
        }
    }

    func setCommandOption(_ next: CommandOption, for hit: Hit) throws {
        let trigger = try CommandOption.validateInlineTrigger(next.inlineTrigger)
        let builtIn = CommandCatalog.descriptor(for: hit)?.builtInAliases ?? []
        var aliasesCustomized = next.aliasesCustomized
        var storedAliases = next.aliases
        if aliasesCustomized,
           storedAliases.map({ $0.lowercased() }) == builtIn.map({ $0.lowercased() }) {
            aliasesCustomized = false
            storedAliases = []
        }
        let normalized = CommandOption(
            aliases: aliasesCustomized ? storedAliases : [],
            aliasesCustomized: aliasesCustomized,
            inlineTrigger: trigger,
            inlineEnabled: next.inlineEnabled,
            shortcut: next.shortcut,
            enabled: next.enabled
        )
        let myTriggers = Search.activeInlineTriggers(for: hit, option: normalized)
        if !myTriggers.isEmpty {
            for desc in CommandCatalog.all where desc.hit.path != hit.path && desc.supportsInline {
                let other = commandOption(for: desc.hit)
                let otherTriggers = Search.activeInlineTriggers(for: desc.hit, option: other)
                let conflicts = myTriggers.intersection(otherTriggers)
                if let conflict = conflicts.sorted().first {
                    throw LumenError("内联触发词「\(conflict)」已被「\(desc.hit.title)」占用。")
                }
            }
        }
        guard normalized != commandOption(for: hit) else { return }
        try store.setCommandOption(hit.path, normalized)
        commandOptions[hit.path] = normalized.isDefault ? nil : normalized
        Search.updateCommandOptions(commandOptions)
        if panel?.searchVisible == true { resetSearchResults() }
    }

    func setCommandShortcut(_ shortcut: Shortcut?, for hit: Hit) throws {
        guard CommandCatalog.hotKeyID(for: hit) != nil else {
            throw LumenError("此命令的快捷键请通过对应分组设置。")
        }
        if let shortcut, let owner = shortcutOwner(for: shortcut, excludingCommand: hit.path) {
            throw LumenError("\(shortcut.title) 已被「\(owner)」占用。")
        }
        var next = commandOption(for: hit)
        next.shortcut = shortcut
        if let registerCommandHotkey {
            try registerCommandHotkey(shortcut, hit) {
                try setCommandOption(next, for: hit)
            }
        } else {
            try setCommandOption(next, for: hit)
            commandHotkeys[hit.path] = shortcut.map { .registered($0) }
        }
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

    func handleCommandShortcut(_ key: Shortcut, repeating: Bool) -> Bool {
        guard let path = commandHotkeys.first(where: {
            if case .registered(let existing) = $0.value { return existing == key }
            return false
        })?.key, let hit = CommandCatalog.descriptor(forPath: path)?.hit else { return false }
        guard !repeating, !ShortcutRecorder.reportConflictIfRecording() else { return true }
        onCommandHotkey?(hit)
        return true
    }

    func hide(restoreFocus: Bool = false) { panel?.dismiss(restoreFocus: restoreFocus) }

    func resumeSearch(preserving: Bool) {
        if !preserving {
            inlineCommand = nil
            ipLookup.reset()
        } else if let draft = inlineCommand, draft.hit == .ipLookup, ipLookup.info == nil {
            ipLookup.updateInline(draft.input, immediate: false)
        }
        status = lumen_status()
        refreshApps()
        search(preserving ? text : "", preserveSelection: preserving)
    }

    func clearSearchOverlays() {
        previewedFile = nil
        actions.dismiss()
        calculator.update("")
        ipLookup.cancel()
    }

    func suspendSearch() {
        ticket &+= 1
        lumen_request(ticket)
        pending = false
        openAfterSearch = nil
    }

    func resetSuspendedSearch() {
        inlineCommand = nil
        ipLookup.reset()
        selected = 0
        guard !text.isEmpty || scope != .all else { return }
        text = ""
        hits = []
        do { try setScope(.all) }
        catch { message = error.localizedDescription }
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
        if new.errors > 0, !new.scanning, status.scanning || new.errors != status.errors {
            LumenLog.index.error("Index completed with \(new.errors) errors")
        }
        status = new
        if panel?.searchVisible == true && changed && (scope == .all || scope == .files) && (!text.isEmpty || scope == .files || !new.scanning) {
            search(text, preserveSelection: true)
        }
    }

    func refreshApps() {
        if runningObserver == nil {
            let queue = DispatchQueue(label: "Lumen.runningApplications", qos: .userInitiated)
            let cache = OSAllocatedUnfairLock(initialState: [URL: String]())
            runningObserver = NSWorkspace.shared.observe(\.runningApplications, options: .initial) { [weak self] workspace, _ in
                let apps = workspace.runningApplications
                queue.async { [weak self] in
                    // Only resolve new bundles. Drop paths as soon as their last instance exits.
                    let urls = Set(apps.compactMap(\.bundleURL))
                    let paths = cache.withLock { resolved in
                        resolved = Dictionary(uniqueKeysWithValues: urls.map { ($0, resolved[$0] ?? $0.resolvingSymlinksInPath().path) })
                        return Set(resolved.values)
                    }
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
            Applications.invalidateIcons()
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
            openAfterSearch = nil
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

    func setScope(_ value: Scope) throws {
        guard value != scope else { return }
        try store.set("scope", String(value.rawValue))
        scope = value
    }

    func selectScope(_ value: Scope) {
        do {
            if scope != value {
                try setScope(value)
                search(text)
            }
            panel?.makeFirstResponder(field)
        } catch { message = error.localizedDescription }
    }

    func editField(_ value: String) {
        if inlineCommand != nil {
            inlineCommand?.input = value
            message = nil
            if inlineCommand?.hit == .ipLookup {
                ipLookup.updateInline(value, immediate: false)
            }
        } else if scope == .all || scope == .commands, let panel, panel.searchVisible,
                  let query = DeveloperTool.query(value), let input = query.input {
            text = query.tool.rawValue
            panel.present(DeveloperView(panel: panel, tool: query.tool, input: input))
        } else if scope == .all || scope == .commands, let word = Search.commandWord(in: value[...]), word.endIndex < value.endIndex,
                  let hit = Search.inlineHit(for: String(word)) {
            beginInline(hit, command: String(word), input: String(value[value.index(after: word.endIndex)...]))
        } else {
            search(value)
        }
    }

    var filePreviewCandidate: Hit? {
        guard !pending, !actions.isPresented, inlineCommand == nil,
              hits.indices.contains(selected), hits[selected].supportsFilePreview,
              scope == .files || (scope == .all && Search.inlineHit(for: text) == nil
                  && DeveloperTool.query(text) == nil && Search.processQuery(text) != "") else { return nil }
        return hits[selected]
    }

    var inlineCandidate: Hit? {
        guard scope == .all || scope == .commands, inlineCommand == nil else { return nil }
        if pending { return Search.inlineHit(for: text) }
        guard hits.indices.contains(selected) else { return nil }
        let hit = hits[selected]
        guard hit == .translate || hit == .google || hit == .ipLookup
            || hit == .tlsInspect || hit == .whoisLookup else { return nil }
        let opt = commandOption(for: hit)
        return opt.enabled && opt.inlineEnabled ? hit : nil
    }

    func beginInline(_ hit: Hit, command: String, input: String = "") {
        inlineCommand = (hit, command, input)
        search("")
        focusField()
        if hit == .ipLookup {
            ipLookup.updateInline(input, immediate: false)
        }
    }

    func cancelInline() {
        guard let draft = inlineCommand else { return }
        if draft.hit == .ipLookup { ipLookup.reset() }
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
            if let panel { panel.present(TranslationView(panel: panel, input: draft.input)) }
        } else if draft.hit == .ipLookup {
            ipLookup.submit(draft.input)
        } else if draft.hit == .tlsInspect {
            if let panel { panel.present(TLSInspectorView(panel: panel, input: draft.input)) }
        } else if draft.hit == .whoisLookup {
            if let panel { panel.present(WHOISView(panel: panel, input: draft.input)) }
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
                if calculating {
                    if rows.count == limit { rows.removeLast() }
                    rows.insert(.calculation, at: 0)
                }
                let path = preserveSelection && (selected != 0 || actions.isPresented || previewedFile != nil)
                    && hits.indices.contains(selected) ? hits[selected].path : nil
                selected = path.flatMap { path in rows.firstIndex { $0.path == path } } ?? 0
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
                openAfterSearch = nil
                message = error.localizedDescription
            }
        }
    }

    func move(_ delta: Int) {
        guard !hits.isEmpty else { return }
        selected = (selected + delta + hits.count) % hits.count
    }

    func showActions(for hit: Hit) {
        guard !pending, hit.kind != .command, let index = hits.firstIndex(of: hit) else { return }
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
        guard hit.kind == .app else {
            if hit.kind == .file && SubjectCutout.supportsFile(hit.url) {
                items.append(.init(title: "一键抠图去背景", icon: "wand.and.stars", startsGroup: true) { [weak self] in
                    guard let self, let panel = self.panel else { return }
                    panel.present(SubjectCutoutView(panel: panel, initialURL: hit.url, initialLabel: hit.title))
                })
            }
            return items
        }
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

    // Only Return may follow a pending search. A click belongs to the row that was displayed.
    func openResult(_ hit: Hit, at index: Int) {
        guard !pending, hits.indices.contains(index), hits[index] == hit else { return }
        selected = index
        open()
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
        do {
            guard let target, target != .current, !target.isTerminated else { throw LumenError(WindowAccess.noWindow) }
            try windows.run(command, pid: target.processIdentifier)
            wallpapers.environmentChanged()
            WindowHint.dismiss()
            hide()
            if NSApp.isActive { target.activate() }
        } catch {
            if panel?.searchVisible == true { message = error.localizedDescription }
            else if error is WindowAccess.PermissionDenied { showSettings(.windows) }
            else { WindowHint.show(error.localizedDescription) }
        }
    }

    func openCommand(_ hit: Hit) {
        guard hit.kind == .command else { return }
        open(hit, fromHotkey: true)
    }

    private func open(_ hit: Hit, reveal: Bool = false, fromHotkey: Bool = false) {
        if hit.kind == .command {
            if hit == .assistant { toggleAssistant() }
            else if hit == .translate, let panel { panel.present(TranslationView(panel: panel, input: "")) }
            else if hit == .google { beginInline(hit, command: text) }
            else if hit == .ipLookup, let panel { panel.present(IPLookupView(panel: panel, flow: ipLookup, input: "")) }
            else if hit == .tlsInspect, let panel { panel.present(TLSInspectorView(panel: panel, input: "")) }
            else if hit == .whoisLookup, let panel { panel.present(WHOISView(panel: panel, input: "")) }
            else if hit == .yunshu {
                guard !switchingYunshu else { return }
                panel?.dismiss(restoreFocus: true, immediately: true)
                switchingYunshu = true
                WindowHint.show("正在切换云枢内网…", symbol: "lock.icloud")
                Task {
                    defer { switchingYunshu = false }
                    do { WindowHint.show(try await Yunshu.toggle(), symbol: "checkmark.circle") }
                    catch is CancellationError { WindowHint.dismiss() }
                    catch { WindowHint.show(error.localizedDescription, symbol: "exclamationmark.triangle") }
                }
            }
            else if hit == .screenAnnotate {
                let target = panel?.focusReturnTarget
                panel?.dismiss(immediately: true)
                toggleScreenAnnotate(target)
            }
            else if hit == .redactClipboard, let panel { panel.present(PrivacyRedactView(panel: panel, input: "")) }
            else if hit == .subjectCutout, let panel { panel.present(SubjectCutoutView(panel: panel)) }
            else if hit == .cloudMusic, let panel { panel.present(CloudMusicView(panel: panel)) }
            else if hit == .wallpaper, let panel { panel.present(WallpaperView(panel: panel)) }
            else if hit == .bilibili, let panel { panel.present(BilibiliView(flow: BilibiliFlow(store: store), panel: panel)) }
            else if hit == .switchApps { appSwitcher.show() }
            else if hit == .lockScreen { lockScreen() }
            else if hit == .restartLumen { restartApp() }
            else if hit == .quitLumen { quitApp() }
            else if hit == .recording {
                toggleRecording()
                panel?.dismiss(restoreFocus: recording != nil, immediately: true)
            }
            else if hit == .keyDisplay {
                do {
                    try keyDisplay.setEnabled(!keyDisplay.enabled)
                    hide(restoreFocus: true)
                } catch { message = error.localizedDescription }
            }
            else if let mode = hit.captureKey?.captureMode {
                takeScreenshot(mode)
                panel?.dismiss(immediately: true)
            }
            else if hit == .uninstall { showUninstall(nil) }
            else if hit == .brew, let panel { panel.present(BrewView(flow: brew, panel: panel)) }
            else if let tool = hit.developerTool, let panel {
                let input = fromHotkey ? "" : (hit.detectedInput ?? DeveloperTool.query(text)?.input ?? "")
                panel.present(DeveloperView(panel: panel, tool: tool, input: input))
            }
            else if hit == .processes, let panel {
                panel.present(ProcessView(flow: processes, panel: panel, ignoreSearchText: fromHotkey))
            }
            else if hit == .passwords, passwordAccounts.isEmpty { showSettings(.passwords) }
            else if hit == .passwords, let panel { panel.present(PasswordView(flow: PasswordFlow(panel: panel), panel: panel)) }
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
