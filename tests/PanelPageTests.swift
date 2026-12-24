import AppKit
import Carbon.HIToolbox

@MainActor func testPanelPages(_ launcher: Launcher) async throws {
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
    panel.sendEvent(key(kVK_Escape))
    precondition(panel.searchVisible && processes.task == nil)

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
    print("Settings stay open independently after search and clipboard dismissal OK")
    print("Subpage routing, editor restoration, shortcuts, authorization focus and protected moves OK")
}
