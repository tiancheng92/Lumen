import AppKit

enum AssistantResult {
    case observation(String)
    case image(String, Data)
    case verify(@MainActor () async throws -> AssistantVerification)
    case answer(String, String?)
    case question(String)
    case handoff
}

struct AssistantAction {
    let title: String
    var target: String?
    var detail = ""
    var risk: RiskTier = .readOnly
    var reason = ""
    let perform: @MainActor () async throws -> AssistantResult
}

extension AssistantToolSchema {
    static func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:],
                     required: [String] = []) -> Self {
        let object: [String: Any] = ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
        // The schema consists solely of static JSON literals.
        return Self(name: name, description: description, parametersJSON: try! JSONSerialization.data(withJSONObject: object))
    }
}

@MainActor
class AssistantTools {
    weak var launcher: Launcher?
    weak var engine: AssistantEngine?
    let sink: any AssistantEventSink
    var ax = AssistantAX()
    var lastFrame: AssistantVision.Frame?
    var displayFingerprints = [CGDirectDisplayID: AssistantFrameDiff]()
    enum Sample: Sendable {
        case guide(AssistantVision.Frame, Data)
        case desktop(windows: String?, snapshot: AssistantAX.Snapshot?)
    }
    struct PrefetchContext: Equatable {
        let epoch: UInt64
        let mode: AssistantMode
        let focus: Focus
        let expires: ContinuousClock.Instant
    }
    private(set) var prefetched: (context: PrefetchContext, sample: Sample)?
    private var prefetchJob: (context: PrefetchContext, task: Task<Sample?, Never>)?
    private var prefetchExpiry: Task<Void, Never>?
    let overlay = AssistantOverlay()
    init(sink: any AssistantEventSink = LiveAssistantEventSink()) { self.sink = sink }

    func checkSession(_ epoch: UInt64?) throws {
        guard epoch == engine?.sessionEpoch else { throw CancellationError() }
        try check()
    }

    func checkFront(_ target: AssistantAX.Target) throws {
        try check(target.bundle)
        guard let app = front, app.processIdentifier == target.pid, app.bundleIdentifier == target.bundle else {
            throw AssistantAX.stale
        }
    }

    func inspect(_ frame: AssistantVision.Frame, at point: CGPoint?) throws -> AssistantVision.Hit? {
        try checkFront(frame.target)
        guard AXIsProcessTrusted() else { throw WindowAccess.PermissionDenied() }
        let hit = try frame.checkWindow(at: point)
        if let hit { try check(hit.bundle) }
        if frame.target.bundle == "com.apple.systempreferences" || hit?.bundle == "com.apple.systempreferences" {
            throw LumenError("请使用辅助功能控件操作系统设置，权限变更须手动完成。")
        }
        return hit
    }

    func localText(_ frame: AssistantVision.Frame, at point: CGPoint) async throws -> String {
        try await frame.localText(at: point)
    }

    func recapture(_ frame: AssistantVision.Frame) async throws -> AssistantVision.Frame {
        try await AssistantVision.capture(frame.target, scope: frame.scope, launcher: launcher, displayID: frame.displayID)
    }

    func previewVision(_ point: CGPoint) async throws { try await overlay.preview(point) }

    func annotate(_ mark: AssistantOverlay.Mark, frame: AssistantVision.Frame) throws {
        try frame.checkWindow()
        overlay.annotate(mark)
    }

    static let positions: [String: WindowCommand] = ["left": .left, "right": .right, "top": .top, "bottom": .bottom,
        "top_left": .topLeft, "top_right": .topRight, "bottom_left": .bottomLeft, "bottom_right": .bottomRight, "maximize": .maximize]
    private static let commands: [String: Hit] = ["screenshot": .screenshot, "image_translation": .imageTranslation,
        "ocr": .ocr, "document": .document, "recording": .recording, "brew_services": .brew, "translate": .translate,
        "ip_lookup": .ipLookup, "tls_inspect": .tlsInspect, "whois_lookup": .whoisLookup, "yunshu": .yunshu,
        "cloud_music": .cloudMusic, "screen_annotate": .screenAnnotate, "lock_screen": .lockScreen]
    nonisolated static let invalid = LumenError("助手收到无效或不允许的工具参数，已停止执行。")
    static let progressTitles = [
        "finish_task": "汇总结果", "ask_user": "核对指令", "list_windows": "查看窗口", "run_lumen_command": "调用 Lumen",
        "open_app": "打开应用", "arrange_window": "排列窗口", "ax_snapshot": "读取控件", "ax_press": "按下控件",
        "ax_set_value": "修改控件", "ax_menu_click": "选择菜单项", "guide_annotate": "标注位置",
        "vision_capture": "观察画面", "vision_click": "点击", "vision_scroll": "滚动画面", "vision_drag": "拖拽",
        "vision_type_text": "输入文字", "vision_hotkey": "发送快捷键", "vision_sequence": "连续操作"
    ]

    static func schemas(for mode: AssistantMode) -> [AssistantToolSchema] {
        let string = ["type": "string"]
        var tools: [AssistantToolSchema] = [
            .tool("finish_task", "任务完成，汇报实际结果", ["summary": string, "answer": string], required: ["summary"])
        ]
        tools.append(.tool("ax_snapshot", "读取焦点窗口控件树，旧编号立即失效", ["app_name": string]))
        if mode != .guide {
            let names = mode == .act ? commands.keys.sorted() + ["clipboard_search", "process_lookup"] : ["process_lookup"]
            tools += [
                .tool("list_windows", "列出可见窗口、屏幕和位置"),
                .tool("run_lumen_command", "调用 Lumen 功能或查询进程和端口",
                      ["command": ["type": "string", "enum": names] as [String: Any], "query": string], required: ["command"])
            ]
        }
        if mode == .act {
            tools += [
                .tool("ax_press", "按下最新快照中的控件，完整复制标签", ["node_id": ["type": "integer"], "expected_label": string],
                      required: ["node_id", "expected_label"]),
                .tool("ax_set_value", "设置可写控件的值", ["node_id": ["type": "integer"],
                      "value": ["type": ["string", "boolean", "number"]]], required: ["node_id", "value"]),
                .tool("ax_menu_click", "按完整路径选择前台应用菜单项", ["app_name": string,
                      "menu_path": ["type": "array", "items": string] as [String: Any]], required: ["menu_path"]),
                .tool("open_app", "打开或激活应用", ["app_name": string], required: ["app_name"]),
                .tool("arrange_window", "直接打开并排列指定应用窗口，省略应用时排列当前窗口",
                      ["app_name": string, "position": ["type": "string", "enum": positions.keys.sorted()] as [String: Any]],
                      required: ["position"]),
                .tool("ask_user", "请用户补充必要信息", ["question": string], required: ["question"])
            ]
        }
        let number: [String: Any] = ["type": "number", "minimum": 0, "maximum": 1000]
        let integer = ["type": "integer"]
        tools.append(.tool("vision_capture", "优先前台窗口。active_display 可按 list_windows 的屏幕编号单独截屏，默认目标窗口所在屏。",
            ["scope": ["type": "string", "enum": ["focused_window", "active_display"]] as [String: Any],
             "display_index": ["type": "integer", "minimum": 1] as [String: Any],
             "app_name": string], required: ["scope"]))
        if mode == .guide {
            let region: [String: Any] = ["type": "object", "properties": ["x": number, "y": number, "width": number, "height": number],
                                          "required": ["x", "y"]]
            tools.append(.tool("guide_annotate", "在最新截图目标中心标注，不点击。完成时传 done=true 和简短指引 summary。",
                ["target": region, "label": string, "done": ["type": "boolean"], "summary": string,
                "style": ["type": "string", "enum": ["ring", "box", "arrow"]] as [String: Any]],
                required: ["target", "style", "label"]))
        }
        if mode == .act {
            let clicks: [String: Any] = ["type": "integer", "enum": [1, 2]]
            let button: [String: Any] = ["type": "string", "enum": ["left", "right"]]
            let modifiers: [String: Any] = ["type": "array",
                "items": ["type": "string", "enum": ["cmd", "opt", "ctrl", "shift"]] as [String: Any]]
            let step: [String: Any] = [
                "action": ["type": "string", "enum": AssistantVision.stepFields.keys.sorted()] as [String: Any],
                "x": number, "y": number, "to_x": number, "to_y": number, "button": button, "clicks": clicks,
                "target_desc": string, "delta_x": integer, "delta_y": integer, "text": string, "submit": ["type": "boolean"],
                "key": string, "modifiers": modifiers, "ms": ["type": "integer", "minimum": 50, "maximum": 500] as [String: Any]
            ]
            let item: [String: Any] = ["type": "object", "properties": step, "required": ["action"], "additionalProperties": false]
            let steps: [String: Any] = ["type": "array", "minItems": 1, "maxItems": 8, "items": item]
            tools += [
                .tool("vision_sequence", "同一静止画面上连续操作，最多 8 步。点击和拖拽需 target_desc，拖拽从 x,y 到 to_x,to_y。",
                    ["steps": steps], required: ["steps"]),
                .tool("vision_click", "点击最新截图中的控件中心", ["x": number, "y": number, "target_desc": string,
                    "clicks": clicks, "button": button],
                    required: ["x", "y", "target_desc", "clicks", "button"]),
                .tool("vision_drag", "在最新截图内从起点拖到终点", ["from_x": number, "from_y": number,
                    "to_x": number, "to_y": number, "target_desc": string],
                    required: ["from_x", "from_y", "to_x", "to_y", "target_desc"]),
                .tool("vision_scroll", "在截图中的位置滚动像素", ["x": number, "y": number, "delta_x": integer,
                    "delta_y": integer], required: ["x", "y", "delta_x", "delta_y"]),
                .tool("vision_type_text", "在已聚焦的控件输入单行文字", ["text": string, "submit": ["type": "boolean"]], required: ["text"]),
                .tool("vision_hotkey", "按下快捷键", ["key": string, "modifiers": modifiers],
                    required: ["key", "modifiers"])
            ]
        }
        return tools
    }

    struct Arguments: Decodable {
        let app_name, position, command, query, summary, answer, question: String?
    }

    static func arguments<T: Decodable>(_ type: T.Type, for call: AssistantToolCall) throws -> T {
        guard let args = try? JSONDecoder().decode(type, from: Data(call.argumentsJSON.utf8)) else { throw invalid }
        return args
    }

    static func matches(_ query: String, apps: [AppEntry], options: [String: AppSearchOptions]) -> [AppEntry] {
        func normalize(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
                .lowercased().filter { !$0.isWhitespace }
        }
        let term = normalize(query)
        guard !term.isEmpty else { return [] }
        var exact: [AppEntry] = [], partial: [AppEntry] = []
        for app in apps where options[app.path]?.searchable != false {
            let english = URL(fileURLWithPath: app.path).deletingPathExtension().lastPathComponent
            let names = ([app.title, english] + app.aliases + (options[app.path]?.aliases ?? [])).map(normalize)
            if names.contains(term) { exact.append(app) }
            else if names.contains(where: { $0.contains(term) }) { partial.append(app) }
        }
        return exact.isEmpty ? partial : exact
    }

    var front: NSRunningApplication? {
        let current = NSWorkspace.shared.frontmostApplication
        return current == .current ? launcher?.windowTarget : current
    }

    func target(named name: String?) throws -> AssistantAX.Target {
        guard let launcher else { throw Self.invalid }
        var app = front
        if let name {
            let choices = Self.matches(name, apps: launcher.apps, options: launcher.appSearchOptions)
            guard choices.count == 1, let match = choices.first else { throw LumenError("无法唯一确定目标应用。") }
            let url = URL(fileURLWithPath: match.path).resolvingSymlinksInPath()
            app = NSWorkspace.shared.runningApplications.first { $0.bundleURL?.resolvingSymlinksInPath() == url }
        }
        guard let app, !app.isTerminated, app != .current, let bundle = app.bundleIdentifier else {
            throw LumenError("请先打开目标应用。")
        }
        try check(bundle)
        return AssistantAX.Target(pid: app.processIdentifier, bundle: bundle, name: app.localizedName ?? bundle)
    }

    func check(_ target: String? = nil) throws {
        try AssistantSafety.checkContextAllowed(targetBundleID: target ?? front?.bundleIdentifier, launcher: launcher)
    }

    func catalog() throws -> String {
        try check()
        guard let launcher else { throw Self.invalid }
        return AssistantPromptBuilder.catalog(launcher.apps, options: launcher.appSearchOptions,
                                              running: launcher.runningPaths, usage: launcher.appUsage)
    }

    func context() throws -> String {
        try check()
        guard let current = front else { return "" }
        let title = windows(pid: current.processIdentifier).first ?? ""
        return "\(current.localizedName ?? "") \(title.prefix(96))"
    }

    private func windows(pid: pid_t? = nil) -> [String] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let screens = NSScreen.screens
        let height = screens.first?.frame.height ?? 0
        return rows.compactMap { row in
            guard let rect = AssistantVision.visibleRect(row, mainOnly: true),
                  let owner = row[kCGWindowOwnerPID as String] as? pid_t, owner != getpid(), pid == nil || pid == owner,
                  let app = NSRunningApplication(processIdentifier: owner), let bundle = app.bundleIdentifier,
                  !AssistantSafety.sensitive.contains(bundle) else { return nil }
            let index = screens.firstIndex { $0.frame.contains(CGPoint(x: rect.midX, y: height - rect.midY)) }
            let title = (row[kCGWindowName as String] as? String ?? "").prefix(120)
            return "\(app.localizedName ?? "") \(bundle) \(title) 屏幕\((index ?? -1) + 1) \(rect.integral)"
        }
    }

    static func waitForActivation(timeout: Duration = .milliseconds(1500),
                                  status: () throws -> (ready: Bool, front: String)) async throws -> String {
        let deadline = ContinuousClock.now + timeout
        while true {
            try Task.checkCancellation()
            let state = try status()
            if state.ready { return "已打开应用" }
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero { return "应用已启动，当前前台为 " + state.front }
            try await Task.sleep(for: min(.milliseconds(80), remaining))
        }
    }

    func prepare(_ call: AssistantToolCall, mode: AssistantMode, canObserve: Bool) async throws -> AssistantAction {
        try check()
        guard let launcher else { throw Self.invalid }
        if call.name.hasPrefix("vision_") || call.name == "guide_annotate" {
            return try await prepareVision(call, mode: mode, canObserve: canObserve)
        }
        if call.name.hasPrefix("ax_") { return try await prepareAX(call, mode: mode) }
        let args = try Self.arguments(Arguments.self, for: call)
        switch call.name {
        case "finish_task":
            guard let summary = args.summary, !summary.isEmpty else { throw Self.invalid }
            return AssistantAction(title: "汇总结果") { .answer(summary, args.answer) }
        case "ask_user" where mode == .act:
            guard let question = args.question, !question.isEmpty else { throw Self.invalid }
            return AssistantAction(title: "需要补充信息") { .question(question) }
        case "list_windows" where mode != .guide:
            return AssistantAction(title: "查看窗口") { [self] in
                try check()
                return .observation(try await takePrefetchedWindows() ?? windowList())
            }
        case "run_lumen_command" where mode != .guide:
            let query = args.query ?? ""
            if args.command == "process_lookup" {
                return AssistantAction(title: "查询进程和端口") {
                    let entries = try await ProcessInspector.snapshot()
                    return .observation(Self.processSummary(entries, query: query))
                }
            }
            guard mode == .act, let command = args.command else { throw Self.invalid }
            if command == "clipboard_search" {
                return AssistantAction(title: "搜索剪贴板历史", target: "Lumen", detail: query, risk: .reversible) {
                    launcher.showClipboard()
                    launcher.clipboard.query = query
                    return .handoff
                }
            }
            guard let hit = Self.commands[command] else { throw Self.invalid }
            let high = hit == .lockScreen || hit == .yunshu
            return AssistantAction(title: hit.title, target: "Lumen", detail: query, risk: high ? .high : .reversible,
                                   reason: hit == .lockScreen ? "将立即锁定这台 Mac" : "将切换内网连接") {
                if let panel = launcher.panel, !query.isEmpty {
                    switch hit {
                    case .translate: panel.present(TranslationView(panel: panel, input: query))
                    case .ipLookup: panel.present(IPLookupView(panel: panel, flow: launcher.ipLookup, input: query))
                    case .tlsInspect: panel.present(TLSInspectorView(panel: panel, input: query))
                    case .whoisLookup: panel.present(WHOISView(panel: panel, input: query))
                    default: launcher.openCommand(hit)
                    }
                } else { launcher.openCommand(hit) }
                return .handoff
            }
        case "open_app", "arrange_window":
            guard mode == .act else { throw Self.invalid }
            let layout = args.position.flatMap { Self.positions[$0] }
            let arrange = call.name == "arrange_window"
            guard arrange ? layout != nil : args.app_name != nil && layout == nil else { throw Self.invalid }
            var selected: AppEntry?
            if let name = args.app_name {
                let matches = Self.matches(name, apps: launcher.apps, options: launcher.appSearchOptions)
                guard matches.count == 1 else {
                    let candidates = (matches.isEmpty ? launcher.apps : matches).prefix(8).map(\.title).joined(separator: ", ")
                    return AssistantAction(title: "核对应用名称") { .observation("未执行。请核对应用名或询问用户，候选：\(candidates)") }
                }
                selected = matches[0]
                try check(Bundle(url: URL(fileURLWithPath: matches[0].path))?.bundleIdentifier)
            }
            let active = front
            let epoch = engine?.sessionEpoch
            if arrange && !AXIsProcessTrusted() { throw WindowAccess.PermissionDenied() }
            return AssistantAction(title: layout?.title ?? "打开应用", target: selected?.title ?? active?.localizedName,
                                   risk: .reversible) { [self] in
                ax.reset()
                lastFrame = nil
                try checkSession(epoch)
                let app: NSRunningApplication
                if let selected {
                    let url = URL(fileURLWithPath: selected.path)
                    guard let id = Bundle(url: url)?.bundleIdentifier, id != Bundle.main.bundleIdentifier else { throw Self.invalid }
                    try check(id)
                    app = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
                } else if let active, active == front { app = active }
                else { throw LumenError("目标窗口已切换，请重新选择。") }
                try check(app.bundleIdentifier)
                try checkSession(epoch)
                guard let layout else {
                    let status = try await Self.waitForActivation {
                        try self.checkSession(epoch)
                        try self.check(app.bundleIdentifier)
                        let front = self.front
                        let ready = app == front && (app.activationPolicy != .regular || self.focus()?.window != nil)
                        return (ready, front?.localizedName ?? "未知应用")
                    }
                    try checkSession(epoch)
                    return .observation(status)
                }
                let deadline = ContinuousClock.now + .milliseconds(2500)
                while app != front || (try? WindowAccess(pid: app.processIdentifier)) == nil {
                    guard !app.isTerminated, .now < deadline else { throw LumenError("目标应用没有可排列的窗口。") }
                    try await Task.sleep(for: .milliseconds(100))
                    try checkSession(epoch)
                    try check(app.bundleIdentifier)
                }
                try check(app.bundleIdentifier)
                let pid = app.processIdentifier
                let before = try WindowAccess(pid: pid).frame
                try check(app.bundleIdentifier)
                guard app == front else { throw AssistantAX.stale }
                try checkSession(epoch)
                try launcher.windows.run(layout, pid: pid, cycleOnRepeat: false)
                return .verify {
                    try await Task.sleep(for: .milliseconds(220))
                    try self.checkSession(epoch)
                    try self.check(app.bundleIdentifier)
                    guard !app.isTerminated else { throw AssistantAX.stale }
                    let after = try WindowAccess(pid: pid).frame
                    return AssistantVerification(text: "窗口位置 \(after.integral) 目标 \(layout.title)",
                        before: NSStringFromRect(before).hashValue, after: NSStringFromRect(after).hashValue)
                }
            }
        default: throw Self.invalid
        }
    }

    private static func processSummary(_ entries: [ProcessEntry], query: String) -> String {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = term.split { ",，、 ".contains($0) }
        let port = Int(term)
        let rows = entries.filter { row in
            if let port { return row.ports?.contains { $0.number == port } == true }
            return names.isEmpty || names.contains { row.name.localizedCaseInsensitiveContains(String($0)) }
        }.sorted { $0.stat.kilobytes > $1.stat.kilobytes }
        return rows.isEmpty ? "未找到可见的匹配进程" : rows.prefix(16).map {
            "\($0.name) PID=\($0.pid) CPU=\($0.cpuUsage) 内存=\($0.memoryUsage)"
        }.joined(separator: "\n")
    }

    struct Focus: Equatable {
        let pid: pid_t
        let window: CGWindowID?
    }

    func focus() -> Focus? {
        guard launcher?.clipboard.sessionActive == true, let app = front else { return nil }
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let first = AssistantVision.firstWindow(pid: app.processIdentifier, rows: rows)
        return Focus(pid: app.processIdentifier, window: first?.id)
    }

    private func windowList() -> String { windows().prefix(40).joined(separator: "\n") }

    var canReadAX: Bool { AXIsProcessTrusted() }

    func canSample(_ mode: AssistantMode) -> Bool {
        switch mode {
        case .guide: CGPreflightScreenCaptureAccess()
        case .act: canReadAX || CGPreflightScreenCaptureAccess()
        case .ask: false
        }
    }

    private func focusedImage(_ target: AssistantAX.Target) async throws -> (AssistantVision.Frame, Data) {
        let epoch = engine?.sessionEpoch
        try checkFront(target)
        let frame = try await AssistantVision.capture(target, scope: .focused_window, launcher: launcher)
        try checkSession(epoch)
        try checkFront(target)
        let data = try await frame.encode()
        try checkSession(epoch)
        try checkFront(target)
        return (frame, data)
    }

    func sample(_ mode: AssistantMode) async throws -> Sample? {
        let epoch = engine?.sessionEpoch
        let target = try target(named: nil)
        if mode == .guide {
            let (frame, data) = try await focusedImage(target)
            return .guide(frame, data)
        }
        guard mode == .act else { return nil }
        try checkFront(target)
        let rows = windowList()
        let snapshot = canReadAX ? try? await readAX(target) : nil
        try checkSession(epoch)
        try checkFront(target)
        return .desktop(windows: rows, snapshot: snapshot)
    }

    private func isPrefetchCurrent(_ context: PrefetchContext) -> Bool {
        !Task.isCancelled && context.epoch == engine?.sessionEpoch && context.mode == engine?.mode && .now < context.expires
            && canSample(context.mode) && context.focus == focus() && (try? check()) != nil
    }

    func prefetch(mode: AssistantMode, epoch: UInt64, now: ContinuousClock.Instant = .now) {
        guard epoch == engine?.sessionEpoch, mode == engine?.mode else { return }
        clearPrefetch()
        guard canSample(mode), let current = focus(), current.window != nil else { return }
        let context = PrefetchContext(epoch: epoch, mode: mode, focus: current, expires: now + .seconds(6))
        let task = Task<Sample?, Never> {
            let result = isPrefetchCurrent(context) ? try? await sample(mode) : nil
            guard !Task.isCancelled else { return nil }
            prefetchJob = nil
            guard let result, isPrefetchCurrent(context) else { clearPrefetch(); return nil }
            prefetched = (context, result)
            return result
        }
        prefetchJob = (context, task)
        prefetchExpiry = Task {
            repeat {
                try? await Task.sleep(until: min(context.expires, .now + .milliseconds(200)))
            } while isPrefetchCurrent(context)
            if !Task.isCancelled { clearPrefetch() }
        }
    }

    func clearPrefetch() {
        prefetchJob?.task.cancel()
        prefetchJob = nil
        prefetchExpiry?.cancel()
        prefetchExpiry = nil
        prefetched = nil
    }

    private func awaitPrefetch(for mode: AssistantMode) async throws -> Sample? {
        try Task.checkCancellation()
        if let job = prefetchJob {
            guard job.context.mode == mode, isPrefetchCurrent(job.context) else { clearPrefetch(); return nil }
            _ = await job.task.value
            try checkSession(job.context.epoch)
            guard prefetched?.context == job.context else { return nil }
        }
        guard let prefetched else { return nil }
        guard prefetched.context.mode == mode, isPrefetchCurrent(prefetched.context) else { clearPrefetch(); return nil }
        return prefetched.sample
    }

    func takePrefetchedWindows() async throws -> String? {
        guard case .desktop(let rows?, let snapshot) = try await awaitPrefetch(for: .act) else { return nil }
        if let snapshot { prefetched?.sample = .desktop(windows: nil, snapshot: snapshot) }
        else { clearPrefetch() }
        return rows
    }

    func takePrefetchedSnapshot(for target: AssistantAX.Target) async throws -> AssistantAX.Snapshot? {
        guard case .desktop(let rows, let snapshot?) = try await awaitPrefetch(for: .act) else { return nil }
        guard canReadAX else { clearPrefetch(); return nil }
        guard snapshot.target == target else { return nil }
        if let rows { prefetched?.sample = .desktop(windows: rows, snapshot: nil) }
        else { clearPrefetch() }
        return snapshot
    }

    func initialGuideFrame() async throws -> Data? {
        let epoch = engine?.sessionEpoch
        try checkSession(epoch)
        guard canSample(.guide), let current = focus(), current.window != nil else { clearPrefetch(); return nil }
        let observation: Sample?
        if let cached = try await awaitPrefetch(for: .guide) {
            observation = cached
            clearPrefetch()
        } else { observation = try? await sample(.guide) }
        try checkSession(epoch)
        guard case .guide(let frame, let data) = observation, canSample(.guide), current == focus(),
              frame.target.pid == current.pid, frame.windowID == current.window else { return nil }
        try checkFront(frame.target)
        lastFrame = frame
        return data
    }

    func fallback() async throws -> Data? {
        guard let target = ax.latest?.target, CGPreflightScreenCaptureAccess() else { return nil }
        let (frame, data) = try await focusedImage(target)
        ax.reset()
        lastFrame = frame
        return data
    }

    func releaseObservation() {
        clearPrefetch()
        ax.reset()
        lastFrame = nil
        displayFingerprints.removeAll()
    }

    func reset() {
        releaseObservation()
        overlay.clear()
    }
}
