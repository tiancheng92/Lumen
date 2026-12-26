import AppKit
import Carbon.HIToolbox

@MainActor
func testActions(_ launcher: Launcher) throws {
    let menu = launcher.actions
    let store = launcher.store
    for action in LauncherKey.allCases {
        let saved = try store.get(action.setting)
        defer { try? store.set(action.setting, saved) }
        try store.set(action.setting, action.fallback.rawValue)
        expectEqual(try action.saved(in: store), action.fallback)
        try store.set(action.setting, "")
        if action != .search {
            expectEqual(try action.saved(in: store), nil)
        } else {
            do { _ = try action.saved(in: store); preconditionFailure("Empty search shortcut accepted") }
            catch is LumenError {}
        }
        try store.set(action.setting, "invalid")
        do { _ = try action.saved(in: store); preconditionFailure("Invalid shortcut accepted") }
        catch is LumenError {}
    }
    launcher.hotkeys[.clipboard] = .failed("conflict")
    precondition(launcher.binding(for: .clipboard) == nil && launcher.hotkeys[.clipboard]?.error == "conflict")
    launcher.hotkeys[.clipboard] = nil
    func event(_ code: Int, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                         isARepeat: false, keyCode: UInt16(code))!
    }
    func key(_ code: Int, _ flags: NSEvent.ModifierFlags = []) {
        precondition(launcher.handleActionKey(event(code, flags)))
    }
    // Parse restart and quit shortcuts without dispatching them.
    precondition(ActionMenu.shortcut(event(kVK_ANSI_R, .command)) == "⌘R")
    precondition(ActionMenu.shortcut(event(kVK_ANSI_R, [.command, .shift])) == nil)
    precondition(ActionMenu.shortcut(event(kVK_ANSI_R, .control)) == nil)
    precondition(ActionMenu.shortcut(event(kVK_ANSI_Q, [.control, .shift])) == "⌃⇧Q")
    precondition(ActionMenu.shortcut(event(kVK_ANSI_Q, [.control, .option, .shift])) == "⌃⌥⇧Q")
    precondition(ActionMenu.shortcut(event(kVK_ANSI_Q, [.control, .option])) == nil)
    let app = Hit(title: "示例", path: "/Applications/Example.app", kind: .app)
    let system = Hit(title: "访达", path: "/System/Library/CoreServices/Finder.app", kind: .app)
    let file = Hit(title: "说明", path: "/tmp/Readme", kind: .file)
    let commands: [Hit] = [.uninstall, .translate, .screenshot, .recording, .keyDisplay, .google, .imageTranslation, .ocr, .document, .lockScreen]
    launcher.hits = [system, app, file] + commands
    launcher.text = "示例"
    for command in commands {
        launcher.showActions(for: command)
        precondition(!menu.isPresented)
    }
    let capture = Shortcut(rawValue: try launcher.store.get(LauncherKey.capture.setting))
    precondition(capture == Shortcut(event: event(kVK_ANSI_S, [.control, .option])))
    precondition(capture != .standard && capture != .clipboardDefault)
    let recording = Shortcut(event: event(kVK_ANSI_R, [.control, .command]))!
    let savedRecording = try launcher.store.get(LauncherKey.recording.setting)
    precondition(Shortcut(rawValue: savedRecording) == recording && recording == LauncherKey.recording.fallback)
    precondition(LauncherKey.allCases.filter { $0.fallback == recording } == [.recording])
    precondition(WindowCommand.allCases.allSatisfy { $0.defaultShortcut != recording && $0.hotKeyID != LauncherKey.recording.rawValue })
    var recordingToggles = 0
    launcher.toggleRecording = { recordingToggles += 1 }
    launcher.hotkeys[.recording] = .registered(recording)
    precondition(launcher.handleScreenShortcut(recording, repeating: false) && recordingToggles == 1)
    precondition(launcher.handleScreenShortcut(recording, repeating: true) && recordingToggles == 1)
    precondition(launcher.handleScreenShortcut(recording, repeating: false) && recordingToggles == 2)
    launcher.hotkeys[.recording] = nil
    precondition(!launcher.handleScreenShortcut(recording, repeating: false) && recordingToggles == 2)
    precondition(Hit.recording.captureKey == .recording && LauncherKey.recording.captureMode == nil)
    launcher.selected = launcher.hits.firstIndex(of: .recording)!
    launcher.openResult(.screenshot, at: launcher.selected)
    launcher.openResult(.recording, at: launcher.hits.count)
    precondition(recordingToggles == 2)
    launcher.openResult(.recording, at: launcher.selected)
    precondition(recordingToggles == 3)
    launcher.toggleRecording = {}
    precondition(["截图", "jietu", "screenshot", "capture"].allSatisfy(Search.captureAliases.contains))
    let translate = Shortcut(rawValue: try launcher.store.get(LauncherKey.imageTranslation.setting))
    precondition(translate == Shortcut(event: event(kVK_ANSI_T, [.control, .option])))
    precondition(translate != capture && translate != .standard && translate != .clipboardDefault)
    let ocr = Shortcut(event: event(kVK_ANSI_O, [.control, .command]))!
    let savedOCR = try launcher.store.get(LauncherKey.ocr.setting)
    precondition(Shortcut(rawValue: savedOCR) == ocr && ocr == LauncherKey.ocr.fallback)
    precondition(LauncherKey.allCases.filter { $0.fallback == ocr } == [.ocr])
    precondition(LauncherKey(rawValue: LauncherKey.ocr.rawValue)?.captureMode == .ocr)
    let document = Shortcut(event: event(kVK_ANSI_D, [.control, .command]))!
    let savedDocument = try launcher.store.get(LauncherKey.document.setting)
    precondition(Shortcut(rawValue: savedDocument) == document && document == LauncherKey.document.fallback)
    precondition(LauncherKey.allCases.filter { $0.fallback == document } == [.document])
    precondition(WindowCommand.allCases.allSatisfy { $0.defaultShortcut != document && $0.hotKeyID != LauncherKey.document.rawValue })
    precondition(LauncherKey.capture.captureMode == .screenshot && LauncherKey.imageTranslation.captureMode == .translation)
    let lockKey = Shortcut(event: event(kVK_ANSI_L, .command))!
    let savedLock = try launcher.store.get(LauncherKey.lockScreen.setting)
    precondition(Shortcut(rawValue: savedLock) == lockKey && lockKey == LauncherKey.lockScreen.fallback)
    var locks = 0
    launcher.lockScreen = { locks += 1 }
    launcher.hotkeys[.lockScreen] = .registered(lockKey)
    precondition(launcher.handleScreenShortcut(lockKey, repeating: false) && locks == 1)
    precondition(launcher.handleScreenShortcut(lockKey, repeating: true) && locks == 1)
    launcher.hotkeys[.lockScreen] = nil
    precondition(!launcher.handleScreenShortcut(lockKey, repeating: false) && locks == 1)
    launcher.selected = launcher.hits.firstIndex(of: .lockScreen)!
    launcher.open()
    precondition(locks == 2)
    launcher.lockScreen = {}
    var requested: CaptureMode?
    launcher.takeScreenshot = { requested = $0 }
    launcher.hotkeys[.ocr] = .registered(ocr)
    precondition(launcher.boundAction(for: ocr) == .ocr)
    precondition(launcher.handleScreenShortcut(ocr, repeating: true) && requested == nil)
    precondition(launcher.handleScreenShortcut(ocr, repeating: false) && requested == .ocr)
    let customOCR = Shortcut(event: event(kVK_ANSI_O, [.option, .command]))!
    launcher.hotkeys[.ocr] = .registered(customOCR)
    requested = nil
    precondition(launcher.boundAction(for: ocr) == nil && !launcher.handleScreenShortcut(ocr, repeating: false))
    precondition(launcher.handleScreenShortcut(customOCR, repeating: false) && requested == .ocr)
    launcher.hotkeys[.ocr] = nil
    launcher.hotkeys[.document] = .registered(document)
    requested = nil
    precondition(launcher.boundAction(for: document) == .document)
    precondition(launcher.handleScreenShortcut(document, repeating: true) && requested == nil)
    precondition(launcher.handleScreenShortcut(document, repeating: false) && requested == .document)
    launcher.hotkeys[.document] = nil
    precondition(!launcher.handleScreenShortcut(document, repeating: false))
    for (hit, mode) in [(Hit.screenshot, CaptureMode.screenshot), (.imageTranslation, .translation),
                        (.ocr, .ocr), (.document, .document)] {
        precondition(hit.captureKey?.captureMode == mode)
        requested = nil
        launcher.selected = launcher.hits.firstIndex(of: hit)!
        launcher.open()
        precondition(requested == mode)
    }
    launcher.takeScreenshot = { _ in }
    let panel = SearchPanel(launcher)
    let pin = NSPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    pin.level = .floating
    precondition(CaptureSource.isTarget(CGWindowID(panel.windowNumber), layer: panel.level.rawValue))
    precondition(!CaptureSource.isTarget(CGWindowID(pin.windowNumber), layer: pin.level.rawValue))
    precondition(CaptureSource.isTarget(CGWindowID(pin.windowNumber), layer: 0))
    for hit in [system, file] {
        launcher.showActions(for: hit)
        let keys = ["↵", "⌘↵", "⌘I"] + (hit.kind == .app ? ["⌥⌘I", "⇧⌘F"] : [])
        precondition(menu.results.map(\.keys) == keys)
        key(kVK_Escape)
    }
    let photo = Hit(title: "sample.png", path: "/tmp/sample.png", kind: .file)
    launcher.hits.append(photo)
    launcher.showActions(for: photo)
    precondition(menu.results.contains { $0.title == "一键抠图去背景" })
    key(kVK_Escape)
    launcher.hits.removeLast()
    var preview: String?
    launcher.showUninstall = { preview = $0 }
    launcher.showActions(for: app)
    precondition(launcher.selected == 1 && menu.title == app.title && menu.results.count == 6)
    precondition(!menu.results.contains { ["⌘R", "⌃⇧Q", "⌃⌥⇧Q"].contains($0.keys) })
    key(kVK_ANSI_F, [.shift, .command])
    precondition(launcher.favoritePaths == [app.path] && !menu.isPresented)
    launcher.showActions(for: app)
    precondition(menu.results.contains { $0.title == "从收藏中移除" })
    key(kVK_Escape)
    key(kVK_ANSI_F, [.shift, .command])
    let paths = try launcher.store.favoritePaths()
    precondition(paths.isEmpty && launcher.favoritePaths.isEmpty)
    launcher.showActions(for: app)
    key(kVK_UpArrow)
    precondition(menu.index == 5 && menu.results[5].destructive)
    key(kVK_DownArrow)
    precondition(menu.index == 0)
    menu.query = "不存在"
    key(kVK_Return)
    precondition(menu.results.isEmpty && menu.isPresented && preview == nil)
    key(kVK_Escape)
    precondition(menu.query.isEmpty && menu.isPresented)
    menu.query = "卸载"
    launcher.hits = [app, system]
    key(kVK_Return)
    precondition(preview == app.path && !menu.isPresented && launcher.text == "示例")
    print("Action filtering, keyboard selection, protected apps and target snapshot OK")
}
