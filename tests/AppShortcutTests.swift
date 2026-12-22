import Carbon.HIToolbox
import AppKit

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
    print("App shortcuts, modifier taps, conflicts and SQLite persistence OK")
}
