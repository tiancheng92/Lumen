import AppKit
import Carbon.HIToolbox

@MainActor func testPanelPages(_ launcher: Launcher, board: NSPasteboard) async throws {
    let panel = SearchPanel(launcher)
    panel.alphaValue = 0
    panel.ignoresMouseEvents = true
    defer { panel.dismiss(immediately: true) }

    func key(_ code: Int, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: panel.windowNumber, context: nil, characters: "",
                         charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code))!
    }

    try launcher.setResetDelay(90)
    panel.showLauncher()
    let frame = panel.frame
    launcher.openCommand(.wallpaper)
    expectEqual(panel.title, "Lumen · 动态壁纸")
    let wallpaperFrame = panel.frame
    panel.dismissOnFocusLoss()
    precondition(panel.isPresented && !panel.searchVisible && panel.frame == wallpaperFrame)
    panel.sendEvent(key(kVK_Escape))
    precondition(panel.searchVisible && panel.frame == frame)
    panel.dismiss(immediately: true)
    launcher.openCommand(.wallpaper)
    panel.dismissOnFocusLoss()
    precondition(panel.isPresented && !panel.canGoBackToSearch)
    panel.sendEvent(key(kVK_Escape))
    precondition(!panel.isPresented)
    panel.dismiss(immediately: true)
    panel.showLauncher()
    panel.present(CloudMusicView(panel: panel))
    expectEqual(panel.title, "Lumen · 网易云音乐")
    precondition(launcher.music.visible && !launcher.music.busy && !launcher.music.connected)
    panel.dismiss(immediately: true)
    precondition(!launcher.music.visible)
    panel.showLauncher()
    precondition(launcher.music.visible)
    panel.sendEvent(key(kVK_Escape))
    precondition(panel.searchVisible && !launcher.music.visible && panel.frame == frame)
    let videos = BilibiliFlow(store: launcher.store, client: BilibiliClient { request in
        let list = #"{"code":0,"data":{"list":[{"bvid":"BV0000000001","title":"甲"},{"bvid":"BV0000000002","title":"乙"}]}}"#
        return (Data(list.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    })
    var opened: URL?
    panel.present(BilibiliView(flow: videos, panel: panel) { opened = $0; return true })
    await videos.task?.value
    expectEqual(panel.title, "Lumen · B 站视频")
    panel.sendEvent(key(kVK_DownArrow))
    panel.sendEvent(key(kVK_Return))
    expectEqual(opened?.absoluteString, "https://www.bilibili.com/video/BV0000000002/")
    precondition(!panel.isPresented)
    panel.dismiss(immediately: true)
    panel.showLauncher()
    precondition(videos.index == 1 && videos.task == nil)
    panel.sendEvent(key(kVK_Tab))
    precondition(videos.tab == .recommended)
    panel.sendEvent(key(kVK_Escape))
    precondition(panel.searchVisible && videos.task == nil)
    panel.showWidgets()
    expectEqual(panel.title, "Lumen · 管理小组件")
    precondition(panel.performKeyEquivalent(with: key(kVK_Return, .command)))
    precondition(panel.searchVisible && panel.frame == frame)

    panel.present(DeveloperView(panel: panel, tool: .json, input: "{}"))
    let editor = SearchPanel.editableInput(in: panel.contentView!, excluding: launcher.field)
    precondition(editor != nil)
    panel.dismiss(immediately: true)
    panel.showLauncher()
    precondition(SearchPanel.editableInput(in: panel.contentView!, excluding: launcher.field) === editor)
    precondition(panel.performKeyEquivalent(with: key(kVK_ANSI_W, .command)) && panel.searchVisible)

    for command in [Hit.tlsInspect, .whoisLookup] {
        launcher.openCommand(command)
        expectEqual(panel.title, "Lumen · " + command.title)
        precondition(SearchPanel.editableInput(in: panel.contentView!, excluding: launcher.field) != nil)
        panel.sendEvent(key(kVK_Escape))
        precondition(panel.searchVisible && panel.frame == frame)
    }

    panel.present(PrivacyRedactView(panel: panel, input: "private fixture"))
    panel.dismiss(immediately: true)
    panel.showLauncher()
    precondition(panel.searchVisible)

    let history = launcher.clipboard
    board.clearContents()
    let prefix = String(repeating: "a ", count: 160)
    precondition(board.setString(prefix + "hello@example.org", forType: .string))
    let clip = Clip.read(from: board, source: "Fixture", bundleID: nil)!
    try await history.recordAndWait(clip)
    let summary = ClipSummary(clip)
    precondition(summary.truncated)
    board.clearContents()
    panel.toggleClipboard()
    panel.redact(summary, copy: true)
    board.clearContents()
    precondition(board.setString("newer copy", forType: .string))
    await history.redactionTask?.value
    precondition(board.string(forType: .string) == "newer copy" && history.error != nil)
    panel.redact(summary, copy: true)
    await history.redactionTask?.value
    precondition(board.string(forType: .string) == prefix + "[EMAIL]" && history.error == nil)
    panel.dismiss(immediately: true)
    panel.showLauncher()

    panel.present(TranslationView(panel: panel, input: ""))
    var returns: [Bool] = []
    panel.translationReturn = { returns.append($0) }
    panel.sendEvent(key(kVK_Return))
    precondition(panel.performKeyEquivalent(with: key(kVK_Return, .command)))
    expectEqual(returns, [false, true])
    panel.sendEvent(key(kVK_Escape))
    precondition(panel.searchVisible)

    let uninstall = UninstallFlow(roots: [])
    uninstall.page = .moving
    panel.present(UninstallView(flow: uninstall, panel: panel))
    panel.dismissOnFocusLoss()
    panel.dismiss(immediately: true)
    panel.toggleClipboard()
    expectEqual(panel.title, "Lumen · 卸载应用")
    precondition(panel.isPresented)
    uninstall.page = .confirm
    panel.sendEvent(key(kVK_Escape))
    precondition(uninstall.page == .files && !panel.searchVisible)
    panel.sendEvent(key(kVK_Escape))
    precondition(panel.searchVisible)

    launcher.text = "port 1234"
    let processes = ProcessFlow { [] }
    panel.present(ProcessView(flow: processes, panel: panel))
    precondition(processes.filter == .ports && processes.query == ":1234")
    precondition(SearchPanel.editableInput(in: panel.contentView!, excluding: launcher.field) != nil)
    panel.sendEvent(key(kVK_Escape))
    precondition(panel.searchVisible && processes.task == nil)

    launcher.openCommand(.resources)
    expectEqual(panel.title, "Lumen · 资源监控")
    precondition(SearchPanel.editableInput(in: panel.contentView!, excluding: launcher.field) != nil)
    panel.dismissOnFocusLoss()
    precondition(panel.isPresented && launcher.resources.task != nil)
    panel.sendEvent(key(kVK_Escape))
    precondition(panel.searchVisible && launcher.resources.task == nil && panel.frame == frame)

    let brew = BrewFlow(brew: BrewServices(executable: URL(fileURLWithPath: "/usr/bin/false")))
    panel.present(BrewView(flow: brew, panel: panel))
    precondition(SearchPanel.editableInput(in: panel.contentView!, excluding: launcher.field) != nil)
    panel.sendEvent(key(kVK_Escape))
    precondition(panel.searchVisible && brew.task == nil)

    let client = OnePassword(accounts: ["test"], run: { _ in
        try await Task.sleep(for: .seconds(10))
        preconditionFailure("Mock request was not cancelled")
    })
    let passwords = PasswordFlow(panel: panel, client: client)
    panel.present(PasswordView(flow: passwords, panel: panel))
    panel.dismissOnFocusLoss()
    precondition(panel.passwordFlow === passwords && panel.isPresented)
    panel.dismiss(immediately: true)
    precondition(passwords.task == nil && panel.passwordFlow == nil)
    panel.showLauncher()
    precondition(panel.searchVisible)
    let settings = SettingsWindow(launcher: launcher) { _, _ in preconditionFailure("Unexpected registration") }
    settings.alphaValue = 0
    settings.ignoresMouseEvents = true
    defer { settings.close() }
    for page in [nil, SettingsPage.clipboard] {
        if page == .clipboard { panel.toggleClipboard() }
        settings.show(page)
        let deadline = ContinuousClock.now + .seconds(2)
        while panel.isVisible && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!panel.isVisible && settings.isVisible && settings.parent == nil)
        precondition(settings.level == .normal && !settings.hidesOnDeactivate)
    }
    do {
        try await AppRelaunch.launchReplacement(bundleURL: URL(fileURLWithPath: "/tmp/LumenNotAnApp"))
        preconditionFailure("Non-app bundle should not relaunch")
    } catch is LumenError {}
    print("Settings stay open independently after search and clipboard dismissal OK")
    print("Subpage routing, editor restoration, shortcuts, authorization focus and protected moves OK")
}
