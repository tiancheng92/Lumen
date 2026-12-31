import AppKit
import Carbon.HIToolbox

@MainActor func testNavigation(_ launcher: Launcher) throws {
    precondition(Scope.allCases == [.all, .commands, .apps, .files])
    precondition(Scope.apps.rawValue == 1 && Scope.files.rawValue == 2)
    for scope in Scope.allCases {
        precondition(scope.next(backwards: false).next(backwards: true) == scope)
    }
    let commands = try Search.query("", scope: .commands, limit: 1, ticket: 0)
    precondition(commands.count == 32 + WindowCommand.allCases.count && commands.allSatisfy { $0.kind == .command })
    let savedKeyDisplay = try launcher.store.get("desktop_show_keys")
    precondition(savedKeyDisplay == "0" && !launcher.keyDisplay.enabled)
    precondition(Set(commands.map(\.path)).count == commands.count && !commands.contains(.calculation))
    precondition(commands.filter { $0 == .processes }.count == 1)
    for term in ["资源监控", "monitor", "zyjk", "cpu", "gpu", "功耗", "网络流量"] {
        let matches = try Search.query(term, scope: .commands, limit: 1, ticket: 0)
        precondition(matches.first == .resources, term)
    }
    precondition(commands.filter { $0 == .document }.count == 1)
    lumen_request(0)
    for command in commands {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(command.title, scope: scope, limit: 1, ticket: 0)
            precondition(results == [command], "\(scope) · \(command.title)")
        }
    }
    for term in ["huakuangfanyi", "image translation"] {
        let results = try Search.query(term, scope: .all, limit: 1, ticket: 0)
        precondition(results == [.imageTranslation])
    }
    for term in ["网易云", "yy", "YY", "wyy", "WYYY", "wangyiyun", "NetEase", "NetEase Cloud Music"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.cloudMusic], term)
        }
    }
    for term in ["B站", "b 站视频", "bz", "bzhan", "bl", "BL", "Bili", "BILI BILI", "哔哩哔哩"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.bilibili], term)
        }
    }
    for term in ["ip", "IP", "IP 地域查询", "ip查询", "ip地域", "ip归属", "本机ip", "公网ip", "出口ip", "内网ip", "myip", "iplookup"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.ipLookup], "\(scope) · \(term)")
        }
    }
    for term in ["tls", "TLS", "ssl", "SSL", "证书", "证书查询", "cert", "HTTPS 证书速查", "ssl证书", "zhengshu"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.tlsInspect], "\(scope) · \(term)")
        }
    }
    for term in ["whois", "WHOIS", "WHOIS 查询", "域名查询", "域名信息", "域名注册", "yuming"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.whoisLookup], "\(scope) · \(term)")
        }
    }
    for term in ["动态壁纸", "wp", "壁纸", "wallpaper", "创意工坊", "bizhi"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.wallpaper], term)
        }
    }
    for term in ["云枢", "内网", "内网连接", "Yunshu", "ys", "neiwang"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.yunshu], "\(scope) · \(term)")
        }
    }
    precondition(Yunshu.Action.match(["网络区域：", "立即连接"]) == .connect)
    precondition(Yunshu.Action.match(["网络区域：", "断开连接"]) == .disconnect)
    precondition(Yunshu.Action.match(["有线网络", "立即连接"]) == nil)
    precondition(Yunshu.Action.match(["网络区域：", "连接中…"]) == nil)
    precondition(Yunshu.Action.match(["网络区域：", "立即连接", "断开连接"]) == nil)
    for term in ["domain", "DOMAIN", "dm", "dom", "doma", "dmn"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 10, ticket: 0)
            precondition(Array(results.prefix(2)) == [.tlsInspect, .whoisLookup], "\(scope) · \(term)")
        }
    }
    // Single-letter commands immediately appear in both `.all` and `.commands`
    for (letter, expected) in [("w", Hit.whoisLookup), ("d", .tlsInspect), ("d", .whoisLookup), ("t", .tlsInspect), ("i", .ipLookup), ("q", .quitLumen)] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(letter, scope: scope, limit: 10, ticket: 0)
            precondition(results.contains(expected), "Single-letter mismatch \(scope) · \(letter): \(results.map(\.title))")
        }
    }
    // Letter-level subsequence, single CJK character, and prefix matching work in both `.all` and `.commands`
    for (term, expected) in [
        ("ws", Hit.whoisLookup), ("who", .whoisLookup), ("whoi", .whoisLookup), ("whs", .whoisLookup),
        ("cer", .tlsInspect), ("crt", .tlsInspect), ("证", .tlsInspect), ("证查", .tlsInspect),
        ("域", .whoisLookup),
        ("rd", .redactClipboard), ("red", .redactClipboard), ("rdc", .redactClipboard), ("脱", .redactClipboard), ("隐敏", .redactClipboard),
        ("ct", .subjectCutout), ("cut", .subjectCutout), ("rmb", .subjectCutout), ("抠", .subjectCutout),
        ("dra", .screenAnnotate), ("ann", .screenAnnotate), ("las", .screenAnnotate), ("画", .screenAnnotate), ("桌画", .screenAnnotate),
        ("res", .restartLumen), ("qt", .quitLumen), ("qui", .quitLumen), ("bil", .bilibili), ("wang", .cloudMusic),
        ("clm", .cloudMusic), ("网乐", .cloudMusic),
        ("proc", .processes), ("jw", DeveloperTool.jwt.hit), ("cro", DeveloperTool.cron.hit),
        ("jso", DeveloperTool.json.hit), ("bas", DeveloperTool.base64.hit),
        ("scr", .screenshot)
    ] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 10, ticket: 0)
            precondition(results.first == expected, "Fuzzy mismatch \(scope) · \(term): \(results.map(\.title))")
        }
    }
    for term in ["桌面画笔", "屏幕画笔", "动态画笔", "激光笔", "画笔", "annotate", "draw", "whiteboard", "laser", "huabi"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.screenAnnotate], "\(scope) · \(term)")
        }
    }
    for term in ["脱敏", "隐私脱敏", "剪贴板隐私脱敏", "redact", "sanitize", "tuomin"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.redactClipboard], "\(scope) · \(term)")
        }
    }
    for term in ["抠图", "一键抠图", "去背景", "cutout", "removebg", "rmbg", "koutu"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.subjectCutout], "\(scope) · \(term)")
        }
    }
    for term in ["重启 Lumen", "重启", "重新启动", "chongqi", "restart", "Restart Lumen", "relaunch"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.restartLumen], "\(scope) · \(term)")
        }
    }
    for term in ["退出 Lumen", "退出", "关闭 Lumen", "tuichu", "quit", "Quit Lumen", "exit"] {
        for scope in [Scope.commands, .all] {
            let results = try Search.query(term, scope: scope, limit: 1, ticket: 0)
            precondition(results == [.quitLumen], "\(scope) · \(term)")
        }
    }
    for scope in Scope.allCases {
        let results = try Search.query("\0ignored", scope: scope, limit: 10, ticket: 0)
        precondition(results.isEmpty)
    }
    for query in ["文档矫正", "文档校正", "扫描", "透视矫正", "透视校正", "scan", "Scan", "SCAN", "Document Scan", "saomiao"] {
        let results = try Search.query(query, scope: .commands, limit: 10, ticket: 0)
        precondition(results == [.document], query)
    }
    for alias in ["进程与端口", "进程", "进程管理", "端口", "端口号", "ps", "process", "processes",
                  "port", "ports", "kill", "jincheng", "duankou"] {
        precondition(Search.processQuery(alias) == "", alias)
        let results = try Search.query(alias, scope: .commands, limit: 10, ticket: 0)
        precondition(results == [.processes], alias)
    }
    for (input, filter) in [("port 3000", ":3000"), ("端口 8080", ":8080"), ("端口号 443", ":443"),
                            ("  PORTS\t  80  ", ":80"), ("ps node", "node"), ("ps 42", "pid:42"),
                            ("kill 123", "pid:123"), ("进程 1234", "pid:1234"), ("ps :3000", ":3000"),
                            ("Ps  Web  Helper ", "Web  Helper"), ("kill pid:42", "pid:42")] {
        precondition(Search.processQuery(input) == filter, input)
        let results = try Search.query(input, scope: .commands, limit: 10, ticket: 0)
        precondition(results == [.processes], input)
    }
    for input in ["", "3000", "1+2", "port3000", "端口号443", "killall", "processName", "psql", "gs port 80"] {
        precondition(Search.processQuery(input) == nil, input)
    }
    for (query, expected) in [("截图", Hit.screenshot), ("JieTu", .screenshot), ("截图翻译", .imageTranslation),
                              ("录屏", .recording), ("屏幕录制", .recording), ("luping", .recording),
                              ("Record", .recording), ("Screen Recording", .recording),
                              ("按键显示", .keyDisplay), ("显示按键", .keyDisplay), ("键盘显示", .keyDisplay),
                              ("KeyCast", .keyDisplay), ("anjianxianshi", .keyDisplay),
                              ("OCR", .ocr), ("框选 OCR", .ocr), ("文字识别", .ocr),
                              ("tr", .translate), ("gs", .google), ("ip", .ipLookup), ("tls", .tlsInspect), ("whois", .whoisLookup), ("画笔", .screenAnnotate), ("jwt", DeveloperTool.jwt.hit), ("cron", DeveloperTool.cron.hit), ("卸载", .uninstall), ("切换", .switchApps),
                              ("1p", .passwords), ("密码", .passwords), ("1Password", .passwords),
                              ("锁屏", .lockScreen), ("Lock Screen", .lockScreen), ("suoping", .lockScreen),
                              ("重启", .restartLumen), ("restart", .restartLumen), ("退出", .quitLumen), ("quit", .quitLumen),
                              ("Brew Services", .brew), ("left half", WindowCommand.left.hit)] {
        let results = try Search.query(query, scope: .commands, limit: 1, ticket: 0)
        precondition(results == [expected], query)
    }
    let windows = try Search.query("窗口管理", scope: .commands, limit: 10, ticket: 0)
    precondition(windows == WindowCommand.allCases.map(\.hit))
    for term in ["截", "翻 译", "窗口", "半", "s", "左", "code", "b"] {
        let matches = try Search.query(term, scope: .commands, limit: commands.count, ticket: 0)
        for limit in [0, 1, 3] {
            let limited = try Search.query(term, scope: .commands, limit: limit, ticket: 0)
            precondition(limited == Array(matches.prefix(limit)), term)
        }
    }
    let unmatched = try Search.query("1+2", scope: .commands, limit: 10, ticket: 0)
    precondition(unmatched.isEmpty)
    launcher.selectScope(.commands)
    let stored = try launcher.store.get("scope")
    precondition(Scope(rawValue: UInt8(stored)!) == .commands)
    launcher.editField("tr 你好")
    precondition(launcher.inlineCommand?.hit == .translate && launcher.inlineCommand?.input == "你好")
    launcher.cancelInline()
    launcher.selectScope(.all)
    let savedRestart = launcher.restartApp
    let savedQuit = launcher.quitApp
    defer {
        launcher.restartApp = savedRestart
        launcher.quitApp = savedQuit
    }
    var lifecycleEvents: [String] = []
    launcher.restartApp = { lifecycleEvents.append("restart") }
    launcher.quitApp = { lifecycleEvents.append("quit") }
    launcher.suspendSearch()
    launcher.hits = [.restartLumen, .quitLumen]
    launcher.openResult(.restartLumen, at: 0)
    launcher.openResult(.quitLumen, at: 1)
    precondition(lifecycleEvents == ["restart", "quit"])
    precondition(AppRelaunch.parentPID(in: ["Lumen"]) == nil)
    precondition(AppRelaunch.parentPID(in: ["Lumen", AppRelaunch.flag]) == nil)
    precondition(AppRelaunch.parentPID(in: ["Lumen", AppRelaunch.flag, "0"]) == nil)
    precondition(AppRelaunch.parentPID(in: ["Lumen", AppRelaunch.flag, "-1"]) == nil)
    precondition(AppRelaunch.parentPID(in: ["Lumen", AppRelaunch.flag, String(getpid())]) == nil)
    precondition(AppRelaunch.parentPID(in: ["Lumen", AppRelaunch.flag, "abc"]) == nil)
    let sleeper = Process()
    sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sleeper.arguments = ["0.1"]
    try sleeper.run()
    let childPID = sleeper.processIdentifier
    precondition(AppRelaunch.parentPID(in: ["Lumen", AppRelaunch.flag, String(childPID)]) == childPID)
    let start = ContinuousClock.now
    AppRelaunch.waitForParent(arguments: ["Lumen", AppRelaunch.flag, String(childPID)], timeout: 2)
    let waited = ContinuousClock.now - start
    sleeper.waitUntilExit()
    precondition(waited >= .milliseconds(50) && waited < .seconds(2))
    let reapedStart = ContinuousClock.now
    AppRelaunch.waitForParent(arguments: ["Lumen", AppRelaunch.flag, String(childPID)], timeout: 2)
    precondition(ContinuousClock.now - reapedStart < .milliseconds(250))
    // Main-view row metadata exposes shortcuts & aliases in `.all` scope too (not only `.commands`)
    launcher.selectScope(.all)
    let tlsMeta = launcher.rowMetadata(for: .tlsInspect)
    precondition(tlsMeta.shortcutKey == "tls" && tlsMeta.aliasHint == "ssl · domain")
    let whoisMeta = launcher.rowMetadata(for: .whoisLookup)
    precondition(whoisMeta.shortcutKey == "whois" && whoisMeta.aliasHint == "domain")
    let yunshuMeta = launcher.rowMetadata(for: .yunshu)
    precondition(yunshuMeta.shortcutKey == nil && yunshuMeta.aliasHint == "ys · yunshu")
    let drawMeta = launcher.rowMetadata(for: .screenAnnotate)
    precondition(drawMeta.aliasHint == "draw · laser")
    let windowMeta = launcher.rowMetadata(for: WindowCommand.left.hit)
    precondition(windowMeta.aliasHint == "Left Half" && windowMeta.shortcutKey != nil)
    let fakeApp = Hit(title: "Sample", path: "/Applications/Sample.app", kind: .app)
    try launcher.setAppSearchOptions(fakeApp.path, AppSearchOptions(aliases: "终端, term"))
    let appMeta = launcher.rowMetadata(for: fakeApp)
    precondition(appMeta.aliasHint == "终端 · term")
    try launcher.setAppSearchOptions(fakeApp.path, AppSearchOptions())

    // Every built-in command must be managed in CommandCatalog with unique non-colliding hotkey IDs
    precondition(Set(CommandCatalog.all.map(\.hit.path)) == Set(commands.map(\.path)))
    precondition(CommandCatalog.all.count == commands.count)
    let launcherIDs = Set(LauncherKey.allCases.map(\.rawValue))
    let windowIDs = Set(WindowCommand.allCases.map(\.hotKeyID))
    let customIDs = CommandCatalog.customHotkeyCommands.compactMap { CommandCatalog.hotKeyID(for: $0) }
    precondition(customIDs.count == CommandCatalog.customHotkeyCommands.count && Set(customIDs).count == customIDs.count)
    precondition(Set(customIDs).isDisjoint(with: launcherIDs) && Set(customIDs).isDisjoint(with: windowIDs))
    let yunshu = CommandCatalog.descriptor(for: .yunshu)!
    precondition(yunshu.category == .networkDev && !yunshu.supportsInline)
    precondition(CommandCatalog.hit(forHotKeyID: yunshu.customHotKeyID!) == .yunshu)

    // Custom command aliases, inline triggers, disable toggles, shortcuts, conflicts & SQLite persistence
    defer {
        for hit in [Hit.tlsInspect, .whoisLookup, .google, .bilibili, .cloudMusic, .screenAnnotate, .switchApps,
                    DeveloperTool.jwt.hit, DeveloperTool.cron.hit, DeveloperTool.timestamp.hit] {
            try? launcher.setCommandOption(.default, for: hit)
        }
        launcher.commandHotkeys.removeAll()
        launcher.onCommandHotkey = nil
        Search.updateCommandOptions([:])
    }
    let tlsBuiltIn = CommandCatalog.descriptor(for: .tlsInspect)!.builtInAliases
    precondition(launcher.commandOption(for: .tlsInspect).effectiveAliases(builtIn: tlsBuiltIn) == tlsBuiltIn)
    // Editing based on built-in aliases: remove "domain" and add "查证书", plus custom inline trigger "sc"
    let editedTLS = tlsBuiltIn.filter { $0 != "domain" } + ["查证书"]
    try launcher.setCommandOption(CommandOption(aliases: editedTLS, inlineTrigger: "sc", inlineEnabled: true, shortcut: nil, enabled: true), for: .tlsInspect)
    precondition(Search.inlineHit(for: "sc") == .tlsInspect)
    let inlineMatches = try Search.query("SC", scope: .commands, limit: 5, ticket: 0)
    precondition(inlineMatches.first == .tlsInspect && inlineMatches.filter { $0 == .tlsInspect }.count == 1)
    // Custom inline trigger replaces old built-in inline triggers ("tls", "ssl")
    precondition(Search.inlineHit(for: "tls") == nil && Search.inlineHit(for: "ssl") == nil)
    precondition(launcher.primaryInlineTrigger(for: .tlsInspect) == "sc")
    let customAliasHits = try Search.query("查证", scope: .all, limit: 5, ticket: 0)
    precondition(customAliasHits.first == .tlsInspect)
    // Removed built-in alias "domain" no longer matches .tlsInspect, while .whoisLookup still matches it
    let domainAfterRemoval = try Search.query("domain", scope: .commands, limit: 5, ticket: 0)
    precondition(domainAfterRemoval == [.whoisLookup])
    let customTLSMeta = launcher.rowMetadata(for: .tlsInspect)
    precondition(customTLSMeta.shortcutKey == "sc" && customTLSMeta.aliasHint?.hasPrefix("查证书") == true)
    // Duplicate inline trigger must be rejected
    do {
        try launcher.setCommandOption(CommandOption(inlineTrigger: "sc"), for: .whoisLookup)
        preconditionFailure("Expected duplicate inline trigger conflict")
    } catch is LumenError {}
    // Disabling inline turns off inline trigger without disabling the command
    try launcher.setCommandOption(CommandOption(inlineEnabled: false), for: .whoisLookup)
    precondition(Search.inlineHit(for: "whois") == nil && launcher.primaryInlineTrigger(for: .whoisLookup) == nil)
    // Disabling a command hides it from both `.all` and `.commands`
    try launcher.setCommandOption(CommandOption(enabled: false), for: .bilibili)
    let commandsWithoutBili = try Search.query("", scope: .commands, limit: 100, ticket: 0)
    precondition(!commandsWithoutBili.contains(.bilibili))
    let allWithoutBili = try Search.query("bilibili", scope: .all, limit: 10, ticket: 0)
    precondition(allWithoutBili.allSatisfy { $0 != .bilibili })
    // Custom command shortcut persists in SQLite, detects cross-group conflicts, and forwards foreground events
    let drawKey = Shortcut(key: kVK_ANSI_P, flags: controlKey | optionKey)!
    try launcher.setCommandShortcut(drawKey, for: .screenAnnotate)
    precondition(launcher.rowMetadata(for: .screenAnnotate).shortcutKey == drawKey.title)
    precondition(launcher.shortcutOwner(for: drawKey) == Hit.screenAnnotate.title)
    precondition(!launcher.commandOption(for: .screenAnnotate).hasBehaviorCustomization)
    var triggeredCommand: Hit?
    launcher.onCommandHotkey = { triggeredCommand = $0 }
    precondition(launcher.handleCommandShortcut(drawKey, repeating: true) && triggeredCommand == nil)
    precondition(launcher.handleCommandShortcut(drawKey, repeating: false) && triggeredCommand == .screenAnnotate)
    launcher.onCommandHotkey = nil
    do {
        try launcher.setCommandShortcut(drawKey, for: DeveloperTool.jwt.hit)
        preconditionFailure("Expected shortcut conflict")
    } catch is LumenError {}
    do {
        try launcher.setWindowShortcut(drawKey, for: .maximize)
        preconditionFailure("Expected cross-group window shortcut conflict")
    } catch is LumenError {}
    // App shortcut owner check excludes the app by path (safe for localized display titles)
    let appTestPath = "/System/Applications/Calculator.app"
    let appTestKey = Shortcut(key: kVK_ANSI_Y, flags: controlKey | optionKey)!
    try launcher.appShortcuts.bind(appTestPath, to: .key(appTestKey))
    defer { try? launcher.appShortcuts.bind(appTestPath, to: nil) }
    precondition(launcher.shortcutOwner(for: appTestKey, excludingApp: appTestPath) == nil)
    precondition(launcher.shortcutOwner(for: appTestKey) != nil)
    // Custom shortcut on .switchApps takes precedence in rowMetadata
    let switchKey = Shortcut(key: kVK_ANSI_B, flags: controlKey | optionKey)!
    try launcher.setCommandShortcut(switchKey, for: .switchApps)
    precondition(launcher.rowMetadata(for: .switchApps).shortcutKey == switchKey.title)
    try launcher.setCommandShortcut(nil, for: .switchApps)
    let reloadedOptions = try Store(directory: URL(fileURLWithPath: launcher.store.directory)).commandOptions()
    precondition(reloadedOptions[Hit.tlsInspect.path]?.inlineTrigger == "sc")
    precondition(reloadedOptions[Hit.tlsInspect.path]?.aliases == editedTLS)
    precondition(reloadedOptions[Hit.tlsInspect.path]?.aliasesCustomized == true)
    precondition(reloadedOptions[Hit.screenAnnotate.path]?.shortcut == drawKey)
    precondition(reloadedOptions[Hit.bilibili.path]?.enabled == false)
    // Removing a built-in alias from a developer tool stops matching that alias while keeping remaining ones
    try launcher.setCommandOption(CommandOption(aliases: ["cron"], aliasesCustomized: true), for: DeveloperTool.cron.hit)
    precondition(DeveloperTool.query("crontab") == nil && DeveloperTool.query("cron")?.tool == .cron)
    // Custom inline trigger on a developer tool replaces old default inline trigger
    try launcher.setCommandOption(CommandOption(inlineTrigger: "dt"), for: DeveloperTool.timestamp.hit)
    precondition(DeveloperTool.query("ts now") == nil && DeveloperTool.query("dt now")?.tool == .timestamp)
    // Saving back the exact built-in aliases resets aliasesCustomized to false and restores matching
    try launcher.setCommandOption(CommandOption(aliases: tlsBuiltIn.map { $0.uppercased() }), for: .tlsInspect)
    precondition(launcher.commandOption(for: .tlsInspect).aliasesCustomized == false)
    let domainRestored = try Search.query("domain", scope: .commands, limit: 5, ticket: 0)
    precondition(domainRestored.contains(.tlsInspect) && domainRestored.contains(.whoisLookup))
    // Secondary built-in inline alias conflict is detected (TLS owns "ssl" at default)
    do {
        try launcher.setCommandOption(CommandOption(inlineTrigger: "ssl"), for: .google)
        preconditionFailure("Expected secondary inline trigger conflict on ssl")
    } catch is LumenError {}
    // Removing "ssl" from TLS aliases stops both inlineHit("ssl") and command search for "ssl"
    try launcher.setCommandOption(CommandOption(aliases: tlsBuiltIn.filter { $0 != "ssl" }, aliasesCustomized: true), for: .tlsInspect)
    precondition(Search.inlineHit(for: "ssl") == nil)
    let sslAfterRemoval = try Search.query("ssl", scope: .commands, limit: 10, ticket: 0)
    precondition(!sslAfterRemoval.contains(.tlsInspect))
    // Re-enabling WHOIS inline while TLS claims "whois" must be rejected
    try launcher.setCommandOption(CommandOption(inlineTrigger: "whois"), for: .tlsInspect)
    do {
        try launcher.setCommandOption(.default, for: .whoisLookup)
        preconditionFailure("Expected re-enable inline trigger conflict on whois")
    } catch is LumenError {}
    // Explicitly clearing all aliases hides hidden built-in aliases too (matches title only)
    try launcher.setCommandOption(CommandOption(aliases: [], aliasesCustomized: true), for: .cloudMusic)
    let hiddenCloudMusic = try Search.query("cloudmusic", scope: .commands, limit: 10, ticket: 0)
    precondition(!hiddenCloudMusic.contains(.cloudMusic))
    let titleCloudMusic = try Search.query("网易云音乐", scope: .commands, limit: 10, ticket: 0)
    precondition(titleCloudMusic.first == .cloudMusic)
    // Explicitly clearing all aliases persists aliasesCustomized == true with empty effectiveAliases
    try launcher.setCommandOption(CommandOption(aliases: [], aliasesCustomized: true), for: .tlsInspect)
    let clearedReloaded = try Store(directory: URL(fileURLWithPath: launcher.store.directory)).commandOptions()
    precondition(clearedReloaded[Hit.tlsInspect.path]?.aliasesCustomized == true)
    precondition(clearedReloaded[Hit.tlsInspect.path]?.hasBehaviorCustomization == true)
    precondition(clearedReloaded[Hit.tlsInspect.path]?.effectiveAliases(builtIn: tlsBuiltIn).isEmpty == true)
    // Ranking, acronyms, Base64 non-hijacking ("Kill"), .apps non-hijacking, WYSIWYG custom aliases, and port custom trigger
    let killHits = try Search.query("Kill", scope: .all, limit: 5, ticket: 0)
    precondition(killHits.first == .processes)
    let wordHits = try Search.query("word", scope: .commands, limit: 5, ticket: 0)
    precondition(wordHits.first == .passwords)
    let actHits = try Search.query("act", scope: .commands, limit: 5, ticket: 0)
    precondition(actHits.first == .redactClipboard)
    let ssHits = try Search.query("ss", scope: .commands, limit: 5, ticket: 0)
    precondition(ssHits.contains(.screenshot))
    let scHits = try Search.query("sc", scope: .commands, limit: 5, ticket: 0)
    precondition(scHits.contains(.subjectCutout))
    launcher.selectScope(.apps)
    launcher.editField("ip 1.1.1.1")
    precondition(launcher.inlineCommand == nil && launcher.text == "ip 1.1.1.1")
    launcher.editField("")
    launcher.selectScope(.all)
    // Customizing .translate aliases to ["t"] removes hidden "fanyi" from search and inline triggers
    try launcher.setCommandOption(CommandOption(aliases: ["t"], aliasesCustomized: true), for: .translate)
    precondition(Search.inlineHit(for: "fanyi") == nil)
    let fanyiHits = try Search.query("fanyi", scope: .commands, limit: 5, ticket: 0)
    precondition(!fanyiHits.contains(.translate))
    // Custom .processes inline trigger "port" preserves port-prefix semantics
    try launcher.setCommandOption(CommandOption(inlineTrigger: "port"), for: .processes)
    precondition(Search.processQuery("port 8080") == ":8080")
    // Startup restoreShortcuts still restores custom command hotkeys even if .search fails
    let startupCmdKey = Shortcut(key: kVK_ANSI_M, flags: controlKey | optionKey)!
    try launcher.setCommandShortcut(startupCmdKey, for: .cloudMusic)
    launcher.commandHotkeys.removeAll()
    var restoredCommands: [Hit] = []
    do {
        try launcher.restoreShortcuts(
            { _, action in if action == .search { throw LumenError("simulated conflict") } },
            restoreCommands: { _, hit in restoredCommands.append(hit) }
        )
        preconditionFailure("Expected search shortcut conflict to propagate")
    } catch is LumenError {}
    precondition(restoredCommands.contains(.cloudMusic))
    launcher.hotkeys[.search] = nil
    try launcher.setCommandOption(.default, for: .translate)
    try launcher.setCommandOption(.default, for: .processes)
    try launcher.setCommandShortcut(nil, for: .cloudMusic)
    // Clearing non-search LauncherKey is allowed
    let savedOCR = try launcher.store.get(LauncherKey.ocr.setting)
    try launcher.store.set(LauncherKey.ocr.setting, "")
    let clearedOCR = try LauncherKey.ocr.saved(in: launcher.store)
    precondition(clearedOCR == nil)
    try launcher.store.set(LauncherKey.ocr.setting, savedOCR)
    // Resetting removes row from SQLite
    try launcher.setCommandOption(.default, for: .tlsInspect)
    try launcher.setCommandOption(.default, for: .whoisLookup)
    try launcher.setCommandOption(.default, for: .bilibili)
    try launcher.setCommandOption(.default, for: .cloudMusic)
    try launcher.setCommandOption(.default, for: DeveloperTool.cron.hit)
    try launcher.setCommandOption(.default, for: DeveloperTool.timestamp.hit)
    try launcher.setCommandShortcut(nil, for: .screenAnnotate)
    try launcher.appShortcuts.bind(appTestPath, to: nil)
    let remainingOptions = try launcher.store.commandOptions()
    precondition(remainingOptions.isEmpty)
    print("Command scope, aliases, tab order, app lifecycle and persisted identifiers OK")

    precondition(launcher.resetDelay == 90 && launcher.appSwitcher.enabled && !launcher.appSwitcher.active)
    precondition(launcher.appSwitcher.style == .ring)
    for delay in [0, -1, 30, 90] {
        try launcher.setResetDelay(delay)
        let saved = try launcher.store.get("pop_to_root_seconds")
        precondition(Int(saved) == delay)
    }
    do {
        try launcher.setResetDelay(-2)
        preconditionFailure("Invalid timeout")
    } catch is LumenError {}
    precondition(launcher.resetDelay == 90)
    try launcher.appSwitcher.setEnabled(false)
    try launcher.appSwitcher.setStyle(.row)
    let saved = try AppSwitcher(store: launcher.store)
    precondition(!saved.enabled && !saved.active && saved.style == .row)

    let query = "你好 C++ & a=b #1 %2F/? 🐈"
    let url = Search.googleURL(query)!
    for prefix in ["gs ", "GS    ", "gS　", "gs\t"] {
        launcher.editField(prefix + query + "  ")
        precondition(launcher.inlineCommand?.hit == .google && launcher.text.isEmpty)
        precondition(Search.googleURL(launcher.inlineCommand!.input) == url)
        launcher.editField("tr hello")
        precondition(launcher.inlineCommand?.hit == .google && launcher.inlineCommand?.input == "tr hello")
        launcher.cancelInline()
        precondition(launcher.inlineCommand == nil && launcher.text == String(prefix.prefix(2)))
    }
    precondition(url.scheme == "https" && url.host == "www.google.com" && url.path == "/search" && url.fragment == nil)
    precondition(!url.absoluteString.contains("+") && URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "q", value: query)])
    for text in ["gs", "gsearch cats", "gs.xlsx", "notes gs cats", "g s cats"] {
        launcher.editField(text)
        precondition(launcher.inlineCommand == nil && launcher.text == text)
    }
    launcher.editField("gs    ")
    launcher.submitInline()
    precondition(launcher.inlineCommand?.hit == .google && Search.googleURL("　 \t") == nil && Search.googleURL("") == nil)
    launcher.cancelInline()
    launcher.scope = .files
    launcher.editField("gs notes")
    precondition(launcher.inlineCommand == nil && launcher.inlineCandidate == nil && launcher.text == "gs notes")
    launcher.scope = .all
    launcher.editField("1+2")
    precondition(launcher.hits.first == .calculation)
    launcher.editField("gs 1+2")
    precondition(launcher.calculator.result == nil && launcher.inlineCommand?.input == "1+2" && launcher.text.isEmpty)
    launcher.cancelInline()

    var keys = SwitchKeys()
    for flags: CGEventFlags in [[], .maskShift, .maskControl, [.maskCommand, .maskAlternate], [.maskCommand, .maskControl]] {
        precondition(keys.handle(.keyDown, key: kVK_Tab, flags: flags) == (nil, false))
    }
    func press(_ key: Int, _ expected: SwitchKeys.Action, _ flags: CGEventFlags = .maskCommand) {
        precondition(keys.handle(.keyDown, key: key, flags: flags) == (expected, true))
        precondition(keys.handle(.keyUp, key: key, flags: flags) == (nil, true))
    }
    press(kVK_Tab, .step(1))
    press(kVK_Tab, .step(-1), [.maskCommand, .maskShift])
    precondition(keys.handle(.flagsChanged, key: kVK_Shift, flags: .maskCommand) == (nil, false))
    press(kVK_RightArrow, .step(1))
    press(kVK_UpArrow, .window(-1))
    press(kVK_DownArrow, .window(1))
    press(kVK_PageUp, .page(-1))
    press(kVK_PageDown, .page(1))
    press(kVK_Escape, .cancel)
    precondition(keys.handle(.flagsChanged, key: kVK_Command, flags: []) == (nil, false))
    press(kVK_Tab, .step(-1), [.maskCommand, .maskShift])
    precondition(keys.handle(.flagsChanged, key: kVK_RightCommand, flags: .maskShift) == (.accept, false))
    precondition(keys.handle(.keyDown, key: kVK_Escape, flags: []) == (nil, false))
    press(kVK_Tab, .step(1))
    precondition(keys.handle(.keyDown, key: kVK_ANSI_C, flags: .maskCommand) == (.cancel, false))
    precondition(keys.handle(.keyUp, key: kVK_ANSI_C, flags: []) == (nil, false))
    testSwitchRing()
    let groups = SwitchApp.grouped([.current, .current])
    precondition(groups.count == 1 && groups[0].members.count == 2 && groups[0].primary == .current)
    precondition(SwitchTab.displayTitle("阅读 - 内存用量 - 47.1 MB") == "阅读")
    precondition(SwitchTab.displayTitle("Memory usage - 4 GB") == "Memory usage - 4 GB")
    precondition(SwitchTab.displayTitle("Shell - Memory usage - 2 GB") == "Shell")
    precondition(SwitchCommand.zedKey("转到文件", character: "P", modifiers: 0) == kVK_ANSI_P)
    precondition(SwitchCommand.zedKey("命令面板", character: "p", modifiers: 1) == kVK_ANSI_P)
    precondition(SwitchCommand.zedKey("项目内查找", character: "F", modifiers: 1) == kVK_ANSI_F)
    precondition(SwitchCommand.zedKey("命令面板", character: "P", modifiers: 0) == nil)
    precondition(SwitchCommand.zedKey("转到文件", character: "Q", modifiers: 0) == nil)
    precondition(SwitchCommand.list(for: "unknown", pid: getpid()).isEmpty)
    precondition(SwitchPage(count: 0, index: 0).indices.isEmpty)
    for count in [1, 7, 8, 9, 11, 16, 17, 115] {
        var seen = [Int]()
        var page = SwitchPage(count: count, index: 0)
        for n in 0..<page.total {
            precondition(page.number == n && page.indices.count <= 8)
            seen += page.indices
            let next = SwitchPage(count: count, index: page.turn(1))
            precondition(next.turn(-1) == page.indices.lowerBound)
            page = next
        }
        precondition(page.number == 0 && seen == Array(0..<count))
        for index in 0..<count { precondition(SwitchPage(count: count, index: index).indices.contains(index)) }
    }
    let area = CGSize(width: 1440, height: 820)
    for count in [1, 6, 10, 11, 20, 21, 35, 100] {
        let layout = PreviewLayout(count: count, area: area)
        precondition(layout.rows == (count + 9) / 10)
        let rows = (0..<layout.rows).map(layout.indices)
        precondition(rows.flatMap(Array.init) == Array(0..<count))
        precondition(rows.first!.count - rows.last!.count <= 1)
        precondition(layout.size.width <= area.width && layout.size.height <= area.height)
        precondition(layout.width >= 132 && layout.thumbnail.width == layout.width - 24)
    }
    print("Page timeout, Google query isolation, URL encoding and app switching keys OK")
}

private func testSwitchRing() {
    for area in [CGRect(x: -1440, y: 25, width: 1440, height: 860), CGRect(x: 0, y: -500, width: 680, height: 500)] {
        for point in [CGPoint(x: area.minX, y: area.minY), CGPoint(x: area.maxX, y: area.maxY)] {
            let frame = SwitchRing.frame(in: area, pointer: point)
            precondition(area.contains(frame))
            for count in [1, 2, 6, 13, 24] {
                let ring = SwitchRing(diameter: frame.width, count: count)
                precondition(ring.app(at: ring.point(0, distance: 0)) == nil)
                for index in 0..<count {
                    let icon = ring.point(ring.angle(index), distance: ring.radius * 0.7)
                    precondition(ring.app(at: icon) == index)
                    for total in [1, 3, 8] {
                        let sector = ring.sector(total - 1, total: total, selected: index)
                        precondition(sector.path.contains(sector.center) && ring.app(at: sector.center) == nil)
                        precondition(!sector.path.contains(icon))
                    }
                }
            }
        }
    }
}
