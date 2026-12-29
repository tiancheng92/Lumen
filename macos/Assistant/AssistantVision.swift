import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit

enum AssistantVision {
    enum Scope: String, Decodable, Sendable { case focused_window, active_display }
    struct Region: Decodable {
        let x, y: CGFloat
        let width, height: CGFloat?
    }
    struct Arguments: Decodable {
        let scope: Scope?
        let app_name, label, button, target_desc, text, key: String?
        let style: AssistantOverlay.Style?
        let target: Region?
        let x, y: CGFloat?
        let clicks, delta_x, delta_y: Int?
        let submit: Bool?
        let modifiers: [String]?
    }

    struct PermissionDenied: Error {}
    struct Frame: Sendable {
        let target: AssistantAX.Target
        let scope: Scope
        let windowID: CGWindowID
        let windowRect: CGRect
        let transform: AssistantCoordinateTransform
        let image: CGImage
        let diff: AssistantFrameDiff

        func encode() async throws -> Data {
            try await AssistantAX.background {
                guard image.width <= 2048, image.height <= 2048,
                      let encoded = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.9])
                else { throw LumenError("无法处理窗口截图。") }
                return encoded
            }
        }

        func crop(at point: CGPoint) -> CGImage? {
            let pixel = transform.pixel(point)
            let size = CGSize(width: 224, height: 72)
            let rect = CGRect(x: pixel.x - size.width / 2, y: pixel.y - size.height / 2, width: size.width, height: size.height)
            return image.cropping(to: rect.intersection(CGRect(origin: .zero, size: transform.imageSize)).integral)
        }

        func localText(at point: CGPoint) async throws -> String {
            guard let patch = crop(at: point) else { throw AssistantAX.stale }
            return try await AssistantAX.background {
                try Task.checkCancellation()
                return try ClipRecognition.lines(patch, automatic: true).map(\.text).joined(separator: " ")
            }
        }

        func checkWindow(at point: CGPoint? = nil) throws {
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]],
                  let first = windows.first(where: {
                      ($0[kCGWindowOwnerPID as String] as? pid_t) == target.pid && ($0[kCGWindowLayer as String] as? Int) == 0
                  }), first[kCGWindowNumber as String] as? CGWindowID == windowID,
                  let bounds = first[kCGWindowBounds as String] as? NSDictionary, let current = CGRect(dictionaryRepresentation: bounds),
                  AssistantCoordinateTransform.unchanged(windowRect, current) else { throw AssistantAX.stale }
            if let point {
                guard current.contains(point) else { throw AssistantAX.stale }
                for window in windows {
                    guard (window[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
                          let info = window[kCGWindowBounds as String] as? NSDictionary,
                          CGRect(dictionaryRepresentation: info)?.contains(point) == true else { continue }
                    if window[kCGWindowNumber as String] as? CGWindowID == windowID { return }
                    if window[kCGWindowOwnerPID as String] as? pid_t == getpid() { continue }
                    throw AssistantAX.stale
                }
                throw AssistantAX.stale
            }
        }
    }

    static func excluded(pid: pid_t?, bundle: String?) -> Bool {
        guard let pid, let bundle, !bundle.isEmpty else { return true }
        return pid == getpid() || AssistantSafety.sensitive.contains(bundle)
    }

    @MainActor static func capture(_ target: AssistantAX.Target, scope: Scope, launcher: Launcher?) async throws -> Frame {
        func check() throws {
            try AssistantSafety.checkContextAllowed(targetBundleID: target.bundle, launcher: launcher)
            guard CGPreflightScreenCaptureAccess() else { throw PermissionDenied() }
        }
        try check()
        let content = try await CaptureSource.shareableContent()
        try check()
        guard let window = CaptureSource.orderedWindows(content.windows).first(where: {
            $0.windowLayer == 0 && $0.owningApplication?.processID == target.pid
        }), window.owningApplication?.bundleIdentifier == target.bundle,
           let height = NSScreen.screens.first?.frame.height else { throw AssistantAX.stale }
        let filter: SCContentFilter
        let bounds: CGRect
        switch scope {
        case .focused_window:
            filter = SCContentFilter(desktopIndependentWindow: window)
            bounds = window.frame
        case .active_display:
            let pointer = NSEvent.mouseLocation
            let point = CGPoint(x: pointer.x, y: height - pointer.y)
            guard let display = content.displays.first(where: { $0.frame.contains(point) }) else { throw AssistantAX.stale }
            let hidden = content.windows.filter {
                excluded(pid: $0.owningApplication?.processID, bundle: $0.owningApplication?.bundleIdentifier)
            }
            filter = SCContentFilter(display: display, excludingWindows: hidden)
            bounds = display.frame
        }
        try check()
        let image = try await CaptureSource.capture(filter, fitting: CGSize(width: 2048, height: 2048))
        try check()
        let size = CGSize(width: image.width, height: image.height)
        guard !bounds.isEmpty, max(image.width, image.height) <= 2048,
              abs(size.width * bounds.height - size.height * bounds.width) <= max(bounds.width, bounds.height) * 2
        else { throw LumenError("屏幕比例已变化，请重新观察。") }
        let transform = AssistantCoordinateTransform(quartzRect: bounds, pixels: size, primaryHeight: height)
        let frame = try Frame(target: target, scope: scope, windowID: window.windowID, windowRect: window.frame,
                              transform: transform, image: image, diff: AssistantFrameDiff(image))
        try frame.checkWindow()
        return frame
    }

    struct ShortcutInput {
        let code: CGKeyCode
        let flags: CGEventFlags
        let title: String
        let high: Bool

        @MainActor init(key: String, modifiers: [String]) throws {
            let special = ["return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
                           "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
                           "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow]
            let names: [String: CGEventFlags] = ["cmd": .maskCommand, "ctrl": .maskControl, "opt": .maskAlternate, "shift": .maskShift]
            let key = key.lowercased()
            guard !key.isEmpty, let raw = special[key] ?? (0...50).first(where: { Shortcut.keyName($0).lowercased() == key }),
                  modifiers.count <= 4, modifiers.allSatisfy({ names[$0] != nil }) else { throw AssistantTools.invalid }
            flags = modifiers.reduce(CGEventFlags()) { $0.union(names[$1]!) }
            code = CGKeyCode(raw)
            title = (modifiers + [key]).joined(separator: " + ")
            high = [kVK_Return, kVK_Delete, kVK_ForwardDelete].contains(raw) ||
                flags.contains(.maskControl) || flags.contains(.maskCommand) && !["a", "f", "l", "z"].contains(key)
        }
    }

    static func post(_ event: CGEvent, to pid: pid_t) {
        event.setIntegerValueField(.eventSourceUserData, value: AssistantGuard.marker)
        event.postToPid(pid)
    }

    static func key(_ code: CGKeyCode, flags: CGEventFlags, text: String? = nil, to pid: pid_t) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { throw AssistantAX.stale }
        for event in [down, up] {
            event.flags = flags
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            post(event, to: pid)
        }
    }

    static func click(_ point: CGPoint, right: Bool, count: Int, to pid: pid_t) throws {
        let button: CGMouseButton = right ? .right : .left
        guard let down = CGEvent(mouseEventSource: nil, mouseType: right ? .rightMouseDown : .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: button),
              let up = CGEvent(mouseEventSource: nil, mouseType: right ? .rightMouseUp : .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: button) else { throw AssistantAX.stale }
        for i in 1...count {
            for event in [down, up] {
                event.flags = []
                event.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                post(event, to: pid)
            }
        }
    }
}

extension AssistantTools {
    func prepareVision(_ call: AssistantToolCall, mode: AssistantMode) async throws -> AssistantAction {
        let args = try Self.arguments(AssistantVision.Arguments.self, for: call)
        if call.name == "vision_capture" {
            guard let scope = args.scope else { throw Self.invalid }
            let target = try target(named: args.app_name)
            return AssistantAction(title: "观察画面", target: target.name) { [self] in
                try check(target.bundle)
                let frame = try await AssistantVision.capture(target, scope: scope, launcher: launcher)
                try check(target.bundle)
                let data = try await frame.encode()
                try check(target.bundle)
                ax.reset()
                lastFrame = frame
                return .image("已观察 \(target.name)，宽 \(frame.image.width)，高 \(frame.image.height)。", data)
            }
        }
        guard let frame = lastFrame else { throw LumenError("需要先观察当前窗口，才能进行视觉定位。") }
        let target = frame.target
        let transform = frame.transform
        try checkFront(target)
        try frame.checkWindow()
        if call.name == "guide_annotate" {
            guard mode == .guide, let region = args.target, let style = args.style,
                  let label = args.label, !label.isEmpty, label.count <= 80,
                  (0...1000).contains(region.width ?? 0), (0...1000).contains(region.height ?? 0) else { throw Self.invalid }
            let point = try transform.checkedPoint(CGPoint(x: region.x, y: region.y))
            let size = CGSize(width: max(26, (region.width ?? 0) * transform.quartzRect.width / 1000),
                              height: max(26, (region.height ?? 0) * transform.quartzRect.height / 1000))
            return AssistantAction(title: "标注位置") { [self] in
                try checkFront(target)
                try frame.checkWindow()
                overlay.annotate(.init(point: transform.appKit(point), size: size, style: style, label: label))
                return .observation("已标注目标位置。")
            }
        }
        guard mode == .act, AXIsProcessTrusted() else { throw WindowAccess.PermissionDenied() }
        let title: String
        let detail: String
        var risk: RiskTier
        var point: CGPoint?
        let send: @MainActor () throws -> Void
        switch call.name {
        case "vision_click", "vision_scroll":
            guard let x = args.x, let y = args.y else { throw Self.invalid }
            let location = try transform.checkedPoint(CGPoint(x: x, y: y))
            try frame.checkWindow(at: location)
            point = location
            if call.name == "vision_click" {
                guard let button = args.button, ["left", "right"].contains(button),
                      let clicks = args.clicks, (1...2).contains(clicks), let label = args.target_desc, !label.isEmpty
                else { throw Self.invalid }
                let text = (try? await frame.localText(at: location)) ?? ""
                try checkFront(target)
                title = clicks == 2 ? "双击" : button == "right" ? "右键点击" : "点击"
                detail = "\(label) · (\(Int(location.x)), \(Int(location.y)))" + (text.isEmpty ? "" : "\n附近文字 · " + text)
                risk = try AssistantSafety.controlRisk(bundle: target.bundle, label: label, context: text)
                if text.isEmpty || target.bundle == "com.apple.systempreferences" { risk = .high }
                send = { try AssistantVision.click(location, right: button == "right", count: clicks, to: target.pid) }
            } else {
                guard let dx = args.delta_x, let dy = args.delta_y, (-2000...2000).contains(dx), (-2000...2000).contains(dy),
                      dx != 0 || dy != 0 else { throw Self.invalid }
                title = "滚动画面"
                detail = "横向 \(dx) · 纵向 \(dy) 像素"
                risk = .reversible
                send = {
                    guard let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                               wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else { throw Self.invalid }
                    scroll.location = location
                    AssistantVision.post(scroll, to: target.pid)
                }
            }
        case "vision_type_text":
            guard let text = args.text, !text.isEmpty, text.utf8.count <= 4096,
                  text.rangeOfCharacter(from: .controlCharacters) == nil else { throw Self.invalid }
            title = args.submit == true ? "输入并提交" : "输入文字"
            detail = text
            risk = args.submit == true || AssistantSafety.terminal(target.bundle) ? .high : .reversible
            send = { [self] in
                var chunk = ""
                for char in text {
                    if chunk.utf16.count + String(char).utf16.count > 20 {
                        try checkFront(target)
                        try AssistantVision.key(0, flags: [], text: chunk, to: target.pid)
                        chunk = ""
                    }
                    chunk.append(char)
                }
                try checkFront(target)
                try AssistantVision.key(0, flags: [], text: chunk, to: target.pid)
                if args.submit == true {
                    try checkFront(target)
                    try AssistantVision.key(CGKeyCode(kVK_Return), flags: [], to: target.pid)
                }
            }
        case "vision_hotkey":
            guard let key = args.key, let modifiers = args.modifiers else { throw Self.invalid }
            let input = try AssistantVision.ShortcutInput(key: key, modifiers: modifiers)
            title = "发送快捷键"
            detail = input.title
            risk = input.high || AssistantSafety.terminal(target.bundle) ? .high : .reversible
            send = { try AssistantVision.key(input.code, flags: input.flags, to: target.pid) }
        default: throw Self.invalid
        }
        if target.bundle == "com.apple.systempreferences" { throw LumenError("请使用辅助功能控件操作系统设置，权限变更须手动完成。") }
        return AssistantAction(title: title, target: target.name, detail: detail, risk: risk,
                               reason: "此操作可能涉及提交、终端输入或无法可靠识别的控件。") { [self] in
            try checkFront(target)
            if call.name == "vision_click", let point { try await overlay.preview(transform.appKit(point)) }
            try checkFront(target)
            let fresh = try await AssistantVision.capture(target, scope: frame.scope, launcher: launcher)
            try checkFront(target)
            guard fresh.windowID == frame.windowID, fresh.transform.quartzRect == transform.quartzRect else {
                throw AssistantAX.stale
            }
            if let point, let old = frame.crop(at: point), let new = fresh.crop(at: point) {
                guard try AssistantFrameDiff(old).mad(AssistantFrameDiff(new)) < 4 else { throw AssistantAX.stale }
            }
            try frame.checkWindow(at: point)
            try checkFront(target)
            guard AXIsProcessTrusted() else { throw WindowAccess.PermissionDenied() }
            try send()
            if call.name == "vision_click" { overlay.clicked() }
            lastFrame = nil
            ax.reset()
            return .verify { try await self.verifyVision(frame) }
        }
    }

    private func verifyVision(_ previous: AssistantVision.Frame) async throws -> AssistantVerification {
        let deadline = ContinuousClock.now + .milliseconds(1500)
        try await Task.sleep(for: .milliseconds(150))
        var last: AssistantVision.Frame?
        while true {
            try checkFront(previous.target)
            let frame = try await AssistantVision.capture(previous.target, scope: previous.scope, launcher: launcher)
            try checkFront(previous.target)
            if .now >= deadline || last.map({ $0.diff.mad(frame.diff) < 1.5 }) == true {
                let data = try await frame.encode()
                try checkFront(previous.target)
                lastFrame = frame
                let mad = previous.diff.mad(frame.diff)
                return AssistantVerification(text: "操作后的画面。", before: previous.diff.fingerprint,
                    after: mad < 1 ? previous.diff.fingerprint : frame.diff.fingerprint, image: data)
            }
            last = frame
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}
