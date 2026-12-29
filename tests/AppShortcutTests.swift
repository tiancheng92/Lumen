import Carbon.HIToolbox
import AppKit

@MainActor private func testShortcutRestore(_ store: Store) throws {
    try store.set("file_roots", "")
    for command in WindowCommand.allCases { try store.set(command.setting, "") }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let launcher = try Launcher(store: store, board: board, sessionActive: false)
    let original = try store.get(LauncherKey.search.setting)
    for raw in [original, "invalid"] {
        try store.set(LauncherKey.search.setting, raw)
        launcher.hotkeys.removeAll()
        var attempts: [LauncherKey] = []
        do {
            try launcher.restoreShortcuts { key, action in
                attempts.append(action)
                if action == .search { throw LumenError("conflict") }
                launcher.hotkeys[action] = .registered(key)
            }
            preconditionFailure("Missing search shortcut error")
        } catch let error as LumenError {
            expectEqual(launcher.hotkeys[.search]?.error, error.message)
        }
        expectEqual(attempts, LauncherKey.allCases.filter { $0 != .assistant && (raw == original || $0 != .search) })
        precondition(launcher.binding(for: .assistant) == nil)
        for action in LauncherKey.allCases where action != .search && action != .assistant {
            expectEqual(launcher.binding(for: action), action.fallback)
        }
        expectEqual(try store.get(LauncherKey.search.setting), raw)
    }
}

@MainActor func testAppShortcuts(directory: URL) throws {
    let store = try Store(directory: directory)
    let manager = try AppShortcuts(store: store)
    let first = "/Applications/测试.app", second = "/Applications/Other.app"
    let control = AppShortcut.doubleTap(UInt32(controlKey))
    precondition(manager.bindings.isEmpty)
    for value in AppShortcut.modifiers.map({ AppShortcut.doubleTap($0.mask) }) + [.key(.standard)] {
        precondition(AppShortcut(rawValue: value.rawValue) == value)
    }
    precondition(AppShortcut(rawValue: "double:0") == nil)
    try manager.bind(first, to: control)
    try manager.bind(second, to: .doubleTap(UInt32(optionKey)))
    do {
        try manager.bind(second, to: control)
        preconditionFailure("A double tap cannot belong to two applications")
    } catch is LumenError {}
    let restored = try AppShortcuts(store: Store(directory: directory))
    precondition(restored.bindings == manager.bindings && restored.bindings[first] == control)
    precondition(restored.bindings[second] == .doubleTap(UInt32(optionKey)))
    var triggered: [String] = []
    restored.onTrigger = { triggered.append($0) }
    func pressControl(_ time: TimeInterval) {
        for (offset, flags) in [(0.0, NSEvent.ModifierFlags.control), (0.05, [])] {
            restored.handleModifierEvent(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
                timestamp: time + offset, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: UInt16(kVK_Control))!)
        }
    }
    pressControl(0)
    restored.resetTap()
    pressControl(0.15)
    precondition(triggered.isEmpty)
    pressControl(0.30)
    precondition(triggered == [first])
    restored.onTrigger = nil
    try restored.bind(first, to: nil)
    try restored.bind(second, to: control)
    let updated = try store.appShortcuts()
    precondition(updated == [second: control])
    try restored.bind(second, to: nil)
    try testShortcutRestore(store)
    print("App shortcuts, modifier taps, conflicts and SQLite persistence OK")
}
