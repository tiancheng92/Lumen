import AppKit
import Carbon.HIToolbox

struct ModifierTap {
    static let events: NSEvent.EventTypeMask = [
        .flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel
    ]
    private var pressed: (key: Int, time: TimeInterval)?
    private var first: (mask: Int, time: TimeInterval)?

    mutating func consume(_ event: NSEvent) -> UInt32? {
        guard event.type == .flagsChanged else { self = Self(); return nil }
        let key = Int(event.keyCode)
        let flag: NSEvent.ModifierFlags, mask: Int
        switch key {
        case kVK_Control, kVK_RightControl: (flag, mask) = (.control, controlKey)
        case kVK_Option, kVK_RightOption: (flag, mask) = (.option, optionKey)
        case kVK_Command, kVK_RightCommand: (flag, mask) = (.command, cmdKey)
        case kVK_Shift, kVK_RightShift: (flag, mask) = (.shift, shiftKey)
        default: self = Self(); return nil
        }
        let flags = event.modifierFlags.intersection([.control, .option, .command, .shift, .function])
        if flags == flag, pressed == nil {
            pressed = (key, event.timestamp)
            return nil
        }
        // Wait for release so the second press can still become a normal shortcut.
        guard flags.isEmpty, let pressed, pressed.key == key,
              (0...0.25).contains(event.timestamp - pressed.time) else {
            self = Self()
            return nil
        }
        self.pressed = nil
        if let first, first.mask == mask, (0...0.4).contains(pressed.time - first.time) {
            self.first = nil
            return UInt32(mask)
        }
        first = (mask, pressed.time)
        return nil
    }
}
