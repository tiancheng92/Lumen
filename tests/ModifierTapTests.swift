import AppKit
import Carbon.HIToolbox

@MainActor func testModifierTap() {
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
