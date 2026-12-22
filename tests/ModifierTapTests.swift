import AppKit
import Carbon.HIToolbox

@MainActor private func testKeycapRun() {
    var run = KeycapRun()
    let a = Set([kVK_ANSI_A])
    let b = Set([kVK_ANSI_B])
    let cmdA: Set<Int> = [kVK_Command, kVK_ANSI_A]
    run.press(a, at: 0)
    run.release([], at: 0.05)
    run.press(a, at: 0.1)
    run.press(a, at: 0.15) // auto-repeat
    run.release([], at: 0.2)
    run.press([kVK_Command], at: 0.3)
    run.press(cmdA, at: 0.35)
    run.release([kVK_Command], at: 0.4)
    run.press(cmdA, at: 0.45)
    run.release([], at: 0.5)
    run.press([kVK_Command], at: 0.55)
    run.press(cmdA, at: 0.6)
    run.press(cmdA, at: 0.65)
    run.release([], at: 0.7)
    run.press([kVK_Space], at: 0.8)
    precondition(run.entries.map(\.codes) == [a, cmdA, [kVK_Space]])
    precondition(run.entries.map(\.count) == [3, 4, 1])

    // A, B, A must stay in order even while the first two fade concurrently.
    run = KeycapRun()
    run.press(a, at: 0)
    run.release([], at: 1)
    run.press(b, at: 1.1)
    run.release([], at: 1.125)
    run.press(a, at: 1.2)
    precondition(run.nextChange(after: 1.2, animated: true) == 2.5)
    precondition(run.nextChange(after: 2.5, animated: true) == 2.625)
    run.advance(to: 2.7)
    precondition(run.entries.map(\.codes) == [a, b, a])
    run.advance(to: 2.73)
    precondition(run.entries.map(\.codes) == [b, a])
    run.advance(to: 5)
    precondition(run.entries.map(\.codes) == [a] && run.entries[0].count == 1)
    run.press(a.union(b), at: 5.1)
    run.release(b, at: 5.2)
    run.advance(to: 6.69, animated: false)
    precondition(run.entries.map(\.codes) == [a.union(b)])
    run.advance(to: 6.71, animated: false)
    precondition(run.entries.map(\.codes) == [b])
    run.release([], at: 7)
    run.advance(to: 8.5, animated: false)
    precondition(run.entries.isEmpty)

    let caps = KeycapView()
    let single = caps.configure(a, count: 1)
    let multiple = caps.configure(a, count: 100)
    precondition(multiple.width > single.width && multiple.height == single.height && caps.caps.count == 1)

    // Drawing the second group must not erase the first in a composite of the entire panel.
    let area = CGRect(x: 0, y: 0, width: 800, height: 600)
    let panel = KeycapPanel(avoiding: area)
    panel.show(a, in: area)
    panel.release([], in: area)
    panel.show(b, in: area)
    let row = panel.contentView!
    precondition(row.bounds.width == 2 * single.width + KeycapImage.gap)
    let bitmap = row.bitmapImageRepForCachingDisplay(in: row.bounds)!
    row.cacheDisplay(in: row.bounds, to: bitmap)
    for x in [bitmap.pixelsWide / 4, 3 * bitmap.pixelsWide / 4] {
        precondition(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)!.alphaComponent > 0.9)
    }
    panel.clear()
    precondition(row.subviews.isEmpty)
}

@MainActor func testModifierTap() {
    testKeycapRun()
    var keys = KeyboardState()
    keys.update(.flagsChanged, key: kVK_RightCommand, flags: .command)
    keys.update(.keyDown, key: kVK_Space, flags: [.command, .shift])
    precondition(keys.held == [kVK_RightCommand, kVK_Shift, kVK_Space])
    precondition(KeycapView.legends(keys.held).map(\.name) == ["Shift", "Command", "空格 Space"])
    keys.update(.keyUp, key: kVK_Space, flags: .command)
    precondition(keys.held == [kVK_RightCommand])
    keys.update(.flagsChanged, key: kVK_RightCommand, flags: [])
    keys.update(.keyDown, key: kVK_LeftArrow, flags: .function)
    precondition(keys.held == [kVK_LeftArrow] && KeycapView.legends(keys.held).first?.symbol == "←")
    keys.update(.keyUp, key: kVK_LeftArrow, flags: [])
    precondition(keys.held.isEmpty)
    keys.update(.flagsChanged, key: kVK_Function, flags: .function)
    precondition(keys.held == [kVK_Function])
    precondition(KeycapView.legends([kVK_Delete]).first?.name == "删除 Delete")
    precondition(KeycapView.legends([kVK_Return]).first?.name == "回车 Return")
    precondition(!KeyDisplay.canShow(for: 11, bundle: nil, recordingApp: 22))
    precondition(KeyDisplay.canShow(for: 22, bundle: nil, recordingApp: 22))
    precondition(!KeyDisplay.canShow(for: 11, bundle: PasswordFill.bundle, recordingApp: nil))
    precondition(!KeyDisplay.canShow(for: 11, bundle: "com.apple.Passwords", recordingApp: 11))
    func key(_ code: Int, _ flags: NSEvent.ModifierFlags, _ time: TimeInterval, _ type: NSEvent.EventType = .flagsChanged) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: time, windowNumber: 0,
                         context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code))!
    }
    func triggers(_ events: [NSEvent]) -> [UInt32] {
        var tap = ModifierTap()
        return events.compactMap { tap.consume($0) }
    }
    let modifiers: [(Int, Int, NSEvent.ModifierFlags, Int)] = [
        (kVK_Control, kVK_RightControl, .control, controlKey), (kVK_Option, kVK_RightOption, .option, optionKey),
        (kVK_Command, kVK_RightCommand, .command, cmdKey), (kVK_Shift, kVK_RightShift, .shift, shiftKey)
    ]
    for (left, right, flag, mask) in modifiers {
        let pair = [key(left, flag, 0), key(left, [], 0.06), key(right, flag, 0.2), key(right, [], 0.26)]
        precondition(triggers(Array(pair.dropLast())).isEmpty)
        precondition(triggers(pair + [key(left, flag, 0.3), key(left, [], 0.36)]) == [UInt32(mask)])
    }
    let first = [key(kVK_Control, .control, 0), key(kVK_Control, [], 0.06)]
    let down = key(kVK_Control, .control, 0.2), up = key(kVK_Control, [], 0.3)
    let click = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: .control, timestamp: 0.23,
                                   windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    for interruption in [click, key(kVK_Space, .control, 0.23, .keyDown), key(kVK_Space, .control, 0.23, .keyUp),
                         key(kVK_Shift, [.control, .shift], 0.23)] {
        precondition(triggers(first + [down, interruption, up]).isEmpty)
    }
    precondition(triggers(first + [key(kVK_Option, .option, 0.1), key(kVK_Option, [], 0.15), down, up]).isEmpty)
    precondition(triggers(first + [down, key(kVK_Control, [], 1)]).isEmpty)
    precondition(triggers(first + [key(kVK_Control, .control, 1), key(kVK_Control, [], 1.1)]).isEmpty)
}
