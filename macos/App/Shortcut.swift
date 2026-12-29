import SwiftUI
import Carbon.HIToolbox

extension NSWindow {
    // Menu bar apps have no Edit menu to route these commands to the field editor.
    func handleEditing(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let editor = firstResponder as? NSTextView,
              !editor.hasMarkedText(), let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if flags == [.command, .shift], key == "z" {
            if let manager = editor.undoManager, manager.canRedo { manager.redo() }
            return true
        }
        guard flags == .command else { return false }
        switch key {
        case "a": editor.selectAll(nil)
        case "c", "x":
            let field = editor.delegate as? NSTextField
            let type = field?.contentType ?? editor.contentType
            let action = key == "c" ? #selector(NSText.copy(_:)) : #selector(NSText.cut(_:))
            guard !(field is NSSecureTextField), type != .password, type != .newPassword,
                  editor.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: key)) else { return true }
            if key == "c" { editor.copy(nil) } else { editor.cut(nil) }
        case "v":
            if editor.isEditable { editor.pasteAsPlainText(nil) }
        case "z":
            if let manager = editor.undoManager, manager.canUndo { manager.undo() }
        default: return false
        }
        return true
    }
}

enum HotkeyState {
    case registered(Shortcut)
    case failed(String)

    var error: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

enum LauncherKey: UInt32, CaseIterable {
    case search = 1, clipboard, capture, imageTranslation, lockScreen, ocr, document, recording, assistant = 9

    var setting: String {
        switch self {
        case .search: "hotkey"
        case .clipboard: "clipboard_hotkey"
        case .capture: "capture_hotkey"
        case .imageTranslation: "image_translation_hotkey"
        case .lockScreen: "lock_screen_hotkey"
        case .ocr: "ocr_hotkey"
        case .document: "document_hotkey"
        case .recording: "recording_hotkey"
        case .assistant: "assistant_hotkey"
        }
    }

    func saved(in store: Store) throws -> Shortcut? {
        let raw = try store.get(setting)
        if self != .search && raw.isEmpty { return nil }
        guard let shortcut = Shortcut(rawValue: raw) else {
            throw LumenError(self == .search ? "请在菜单栏重新选择唤起快捷键。" : "快捷键配置无效，请重新录制。")
        }
        return shortcut
    }

    var fallback: Shortcut {
        switch self {
        case .search: .standard
        case .clipboard: .clipboardDefault
        case .capture: Shortcut(key: kVK_ANSI_S, flags: controlKey | optionKey)!
        case .imageTranslation: Shortcut(key: kVK_ANSI_T, flags: controlKey | optionKey)!
        case .lockScreen: Shortcut(key: kVK_ANSI_L, flags: cmdKey)!
        case .ocr: Shortcut(key: kVK_ANSI_O, flags: controlKey | cmdKey)!
        case .document: Shortcut(key: kVK_ANSI_D, flags: controlKey | cmdKey)!
        case .assistant: Shortcut(key: kVK_ANSI_A, flags: controlKey | optionKey)!
        case .recording: Shortcut(key: kVK_ANSI_R, flags: controlKey | cmdKey)!
        }
    }

    var displayTitle: String {
        switch self {
        case .search: "搜索窗口"
        case .clipboard: "剪贴板历史"
        case .capture: "截图"
        case .imageTranslation: "画框翻译"
        case .lockScreen: "锁定屏幕"
        case .ocr: "框选 OCR"
        case .document: "文档矫正"
        case .recording: "录屏"
        case .assistant: "桌面助手"
        }
    }

    var captureMode: CaptureMode? {
        switch self {
        case .capture: .screenshot
        case .imageTranslation: .translation
        case .ocr: .ocr
        case .document: .document
        case .search, .clipboard, .lockScreen, .recording, .assistant: nil
        }
    }
}

extension Hit {
    var captureKey: LauncherKey? {
        switch self {
        case .screenshot: .capture
        case .recording: .recording
        case .imageTranslation: .imageTranslation
        case .ocr: .ocr
        case .document: .document
        default: nil
        }
    }
}

struct Shortcut: Equatable, Sendable {
    let keyCode: UInt32
    let modifiers: UInt32
    static let standard = Shortcut(rawValue: "controlOption")!
    static let clipboardDefault = Shortcut(key: kVK_ANSI_V, flags: controlKey | optionKey)!
    var rawValue: String { "\(keyCode):\(modifiers)" }

    private static let modifierKeys: [(NSEvent.ModifierFlags, Int, String)] = [
        (.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
    ]
    private static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]
    private static let specialKeys = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥", kVK_Delete: "⌫",
        kVK_LeftArrow: "←", kVK_UpArrow: "↑", kVK_RightArrow: "→", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_ForwardDelete: "⌦",
        kVK_ANSI_KeypadDecimal: "Num .", kVK_ANSI_KeypadMultiply: "Num ×", kVK_ANSI_KeypadPlus: "Num +",
        kVK_ANSI_KeypadDivide: "Num ÷", kVK_ANSI_KeypadMinus: "Num −", kVK_ANSI_KeypadEquals: "Num =",
        kVK_ANSI_Keypad0: "Num 0", kVK_ANSI_Keypad1: "Num 1", kVK_ANSI_Keypad2: "Num 2",
        kVK_ANSI_Keypad3: "Num 3", kVK_ANSI_Keypad4: "Num 4", kVK_ANSI_Keypad5: "Num 5",
        kVK_ANSI_Keypad6: "Num 6", kVK_ANSI_Keypad7: "Num 7", kVK_ANSI_Keypad8: "Num 8",
        kVK_ANSI_Keypad9: "Num 9", kVK_JIS_KeypadComma: "Num ,", kVK_JIS_Yen: "¥", kVK_JIS_Underscore: "_"
    ]

    init?(rawValue: String) {
        switch rawValue {
        case "controlOption": self.init(key: kVK_Space, flags: controlKey | optionKey)
        case "option": self.init(key: kVK_Space, flags: optionKey)
        case "controlCommand": self.init(key: kVK_Space, flags: controlKey | cmdKey)
        case "commandShift": self.init(key: kVK_Space, flags: cmdKey | shiftKey)
        default:
            let parts = rawValue.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let key = Int(parts[0]), let flags = Int(parts[1]) else { return nil }
            self.init(key: key, flags: flags)
        }
    }

    init?(event: NSEvent) {
        var flags = 0
        for (flag, mask, _) in Self.modifierKeys where event.modifierFlags.contains(flag) { flags |= mask }
        self.init(key: Int(event.keyCode), flags: flags)
    }

    init?(key: Int, flags: Int) {
        let primary = controlKey | optionKey | cmdKey
        let function = Self.functionKeys.contains(key)
        guard flags & ~(primary | shiftKey) == 0,
              flags & primary != 0 || (flags == 0 && function),
              function || Self.specialKeys[key] != nil || (0...kVK_ANSI_Grave).contains(key)
        else { return nil }
        keyCode = UInt32(key)
        modifiers = UInt32(flags)
    }

    @MainActor var title: String {
        let prefix = Self.modifierKeys.compactMap { Int(modifiers) & $0.1 != 0 ? $0.2 : nil }.joined()
        let name = Self.keyName(Int(keyCode))
        return prefix.isEmpty ? name : "\(prefix) \(name)"
    }

    @MainActor static func keyName(_ key: Int) -> String {
        if let index = functionKeys.firstIndex(of: key) { return "F\(index + 1)" }
        return specialKeys[key] ?? printableKey(key)
    }

    @MainActor var isSystemShortcut: Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr,
              let entries = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        let fnNavKeys = Set(Self.functionKeys + [
            kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
            kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete
        ])
        let stripFnMask = fnNavKeys.contains(Int(keyCode))
        let ignoreMask = UInt32(kEventKeyModifierFnMask | kEventKeyModifierNumLockMask)
        return entries.contains {
            guard $0[kHISymbolicHotKeyEnabled as String] as? Bool == true,
                  $0[kHISymbolicHotKeyCode as String] as? UInt32 == keyCode,
                  let rawMods = $0[kHISymbolicHotKeyModifiers as String] as? UInt32 else { return false }
            let effectiveMods = stripFnMask ? (rawMods & ~ignoreMask) : rawMods
            return effectiveMods == modifiers
        }
    }

    @MainActor func register(id: UInt32) throws -> EventHotKeyRef {
        var ref: EventHotKeyRef?
        let hotKey = EventHotKeyID(signature: 0x4C554D4E, id: id)
        // macOS lists Look Up (⌃⌘D) even when it accepts an exclusive registration.
        let documentDefault = id == LauncherKey.document.rawValue && self == LauncherKey.document.fallback
        guard documentDefault || !isSystemShortcut,
              RegisterEventHotKey(keyCode, modifiers, hotKey, GetApplicationEventTarget(),
                                  UInt32(kEventHotKeyExclusive), &ref) == noErr, let ref else {
            throw LumenError("\(title) 已被占用或不可用，请使用其他快捷键。")
        }
        return ref
    }

    // Use the physical keyboard layout even when a Chinese input method is active.
    @MainActor private static func printableKey(_ keyCode: Int) -> String {
        let fallback = "Key \(keyCode)"
        guard let code = UInt16(exactly: keyCode),
              let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return fallback }
        defer { withExtendedLifetime(source) {} }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return fallback }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var dead: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                    OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, chars.count, &length, &chars)
        guard status == noErr, length > 0 else { return fallback }
        return String(utf16CodeUnits: chars, count: length).uppercased()
    }
}

struct ShortcutRecorder: View {
    let title: String?
    let onChange: (Shortcut) -> Void
    let onDoubleTap: ((UInt32) -> Void)?
    let label: String
    @State private var monitor: Any?
    @State private var warning: String?
    @State private var tap = ModifierTap()
    @FocusState private var focused: Bool
    private static var current: ShortcutRecorder?
    static var isRecording: Bool { current != nil }

    init(shortcut: Shortcut?, onChange: @escaping (Shortcut) -> Void, label: String = "唤起快捷键", defaultTitle: String? = nil) {
        title = shortcut?.title ?? defaultTitle
        self.onChange = onChange
        self.label = label
        onDoubleTap = nil
    }

    init(appShortcut: AppShortcut?, label: String, onChange: @escaping (AppShortcut) -> Void) {
        title = appShortcut?.title
        self.onChange = { onChange(.key($0)) }
        self.label = label
        onDoubleTap = { onChange(.doubleTap($0)) }
    }

    static func reportConflictIfRecording() -> Bool {
        guard let current else { return false }
        current.tap = ModifierTap()
        current.warning = "快捷键已占用"
        return true
    }

    var body: some View {
        let recording = monitor != nil
        let text = recording ? (warning ?? "请按下快捷键") : title ?? "录制快捷键"
        Button(action: start) {
            HStack(spacing: 9) {
                Image(systemName: recording ? "record.circle" : "keyboard")
                Text(text).font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(warning != nil ? Color.orange : recording ? .white : LumenStyle.ink)
            .frame(width: 144)
        }
        .buttonStyle(LumenButton(recording ? .primary : .secondary))
        .focused($focused)
        .help("点击录制快捷键，按 Esc 取消")
        .accessibilityLabel(label)
        .accessibilityValue(text)
        .accessibilityHint(onDoubleTap == nil ? "输入组合键，按 Escape 取消" : "输入组合键或连按两次修饰键，按 Escape 取消")
        .onChange(of: focused) { _, active in if !active { stop() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
        .onDisappear(perform: stop)
    }

    private func start() {
        Self.current?.stop()
        focused = true
        Self.current = self
        monitor = NSEvent.addLocalMonitorForEvents(matching: ModifierTap.events) { event in
            if event.type == .flagsChanged {
                if let onDoubleTap, let mask = tap.consume(event) {
                    stop()
                    onDoubleTap(mask)
                }
                return event
            }
            tap = ModifierTap()
            if event.type == .keyUp || event.type == .scrollWheel { return event }
            guard event.type == .keyDown else { stop(); return event }
            if event.keyCode == kVK_Escape { stop(); return nil }
            guard let choice = Shortcut(event: event) else { warning = "请搭配 ⌃、⌥ 或 ⌘"; return nil }
            stop()
            onChange(choice)
            return nil
        }
    }

    private func stop() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        tap = ModifierTap()
        warning = nil
        Self.current = nil
    }
}
