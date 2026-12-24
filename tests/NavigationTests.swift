import AppKit
import Carbon.HIToolbox

@MainActor func testNavigation(_ launcher: Launcher) throws {
    precondition(Scope.allCases == [.all, .commands, .apps, .files])
    precondition(Scope.apps.rawValue == 1 && Scope.files.rawValue == 2)
    for scope in Scope.allCases {
        precondition(scope.next(backwards: false).next(backwards: true) == scope)
    }
    let commands = try Search.query("", scope: .commands, limit: 1, ticket: 0)
    precondition(commands.count == 17 + WindowCommand.allCases.count && commands.allSatisfy { $0.kind == .command })
    let savedKeyDisplay = try launcher.store.get("desktop_show_keys")
    precondition(savedKeyDisplay == "0" && !launcher.keyDisplay.enabled)
    precondition(Set(commands.map(\.path)).count == commands.count && !commands.contains(.calculation))
    precondition(commands.filter { $0 == .processes }.count == 1)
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
                              ("tr", .translate), ("gs", .google), ("卸载", .uninstall), ("切换", .switchApps),
                              ("1p", .passwords), ("密码", .passwords), ("1Password", .passwords),
                              ("锁屏", .lockScreen), ("Lock Screen", .lockScreen), ("suoping", .lockScreen),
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
    print("Command scope, aliases, tab order and persisted identifiers OK")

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
