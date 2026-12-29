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
        let x, y, from_x, from_y, to_x, to_y: CGFloat?
        let display_index: Int?
        let clicks, delta_x, delta_y, ms: Int?
        let submit, done: Bool?
        let summary: String?
        let modifiers: [String]?
    }

    static let stepFields: [String: Set<String>] = [
        "click": ["x", "y", "button", "clicks", "target_desc"],
        "drag": ["x", "y", "to_x", "to_y", "target_desc"],
        "scroll": ["x", "y", "delta_x", "delta_y", "target_desc"],
        "type_text": ["text", "submit"], "hotkey": ["key", "modifiers"], "wait": ["ms"]
    ]

    static func sequenceSteps(_ call: AssistantToolCall) throws -> [(String, Arguments)] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8)) as? [String: Any],
              object.count == 1, let steps = object["steps"] as? [[String: Any]], (1...8).contains(steps.count)
        else { throw AssistantTools.invalid }
        return try steps.map { raw in
            var step = raw
            guard let name = step.removeValue(forKey: "action") as? String, let allowed = stepFields[name],
                  allowed.isSuperset(of: step.keys), !step.values.contains(where: { $0 is NSNull })
            else { throw AssistantTools.invalid }
            switch name {
            case "drag":
                step["from_x"] = step.removeValue(forKey: "x")
                step["from_y"] = step.removeValue(forKey: "y")
            case "click":
                step["button"] = step["button"] ?? "left"
                step["clicks"] = step["clicks"] ?? 1
            case "scroll":
                step["delta_x"] = step["delta_x"] ?? 0
                step["delta_y"] = step["delta_y"] ?? 0
            case "hotkey": step["modifiers"] = step["modifiers"] ?? [String]()
            default: break
            }
            let data = try JSONSerialization.data(withJSONObject: step)
            guard let args = try? JSONDecoder().decode(Arguments.self, from: data) else { throw AssistantTools.invalid }
            return ("vision_" + name, args)
        }
    }

    struct PermissionDenied: Error {}
    struct Frame: Sendable {
        var target: AssistantAX.Target
        let scope: Scope
        let windowID: CGWindowID
        let transform: AssistantCoordinateTransform
        let image: CGImage
        let diff: AssistantFrameDiff
        var displayID: CGDirectDisplayID?
        var capturedAt = ContinuousClock.now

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

        @MainActor @discardableResult func checkWindow(at point: CGPoint? = nil) throws -> Hit? {
            if scope == .active_display {
                guard let displayID, CGDisplayIsActive(displayID) != 0,
                      CGDisplayBounds(displayID) == transform.quartzRect else { throw AssistantAX.stale }
            }
            let rows = try AssistantVision.windows()
            return try AssistantVision.hit(scope: scope, point: point, bounds: transform.quartzRect, target: target,
                                           windowID: windowID, rows: rows) { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        }
    }

    struct Hit: Equatable {
        let pid: pid_t
        let window: CGWindowID
        let bundle: String
    }

    private static func windows() throws -> [[String: Any]] {
        guard let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        else { throw AssistantAX.stale }
        return rows
    }

    static func visibleRect(_ row: [String: Any], mainOnly: Bool = false) -> CGRect? {
        guard !mainOnly || row[kCGWindowLayer as String] as? Int == 0,
              (row[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
              let value = row[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: value), !rect.isEmpty else { return nil }
        return rect
    }

    static func firstWindow(pid: pid_t, rows: [[String: Any]]) -> (id: CGWindowID, rect: CGRect)? {
        for row in rows where row[kCGWindowOwnerPID as String] as? pid_t == pid {
            guard let rect = visibleRect(row, mainOnly: true) else { continue }
            guard let id = row[kCGWindowNumber as String] as? CGWindowID else { return nil }
            return (id, rect)
        }
        return nil
    }

    static func hit(scope: Scope, point: CGPoint?, bounds: CGRect, target: AssistantAX.Target,
                    windowID: CGWindowID?, rows: [[String: Any]], bundle: (pid_t) -> String?) throws -> Hit? {
        var expected = windowID
        if scope == .focused_window {
            guard let first = firstWindow(pid: target.pid, rows: rows), expected == nil || first.id == expected,
                  AssistantCoordinateTransform.unchanged(bounds, first.rect),
                  point.map(first.rect.contains) != false else { throw AssistantAX.stale }
            expected = first.id
        }
        guard let point else { return nil }
        guard bounds.contains(point) else { throw AssistantAX.stale }
        for row in rows {
            guard visibleRect(row)?.contains(point) == true else { continue }
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t else { throw AssistantAX.stale }
            if pid == getpid() { continue }
            let owner = bundle(pid)
            if scope == .active_display, owner == nil, (row[kCGWindowLayer as String] as? Int ?? 0) < 0 { continue }
            guard let id = row[kCGWindowNumber as String] as? CGWindowID,
                  scope == .active_display || (id == expected && pid == target.pid),
                  let owner, !excluded(pid: pid, bundle: owner) else { throw AssistantAX.stale }
            return Hit(pid: pid, window: id, bundle: owner)
        }
        guard scope == .active_display else { throw AssistantAX.stale }
        return nil
    }

    @MainActor static func checkAXPoint(_ point: CGPoint, in snapshot: AssistantAX.Snapshot) throws {
        _ = try hit(scope: .focused_window, point: point, bounds: snapshot.bounds, target: snapshot.target,
                    windowID: nil, rows: windows()) { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
    }

    static func selectDisplay(index: Int?, screens: [CGDirectDisplayID?],
                              displays: [(id: CGDirectDisplayID, frame: CGRect)], window: CGRect,
                              pointer: CGPoint) throws -> CGDirectDisplayID {
        if let index {
            guard index > 0, index <= screens.count, let id = screens[index - 1],
                  displays.contains(where: { $0.id == id }) else { throw AssistantTools.invalid }
            return id
        }
        let center = CGPoint(x: window.midX, y: window.midY)
        guard let display = displays.first(where: { $0.frame.contains(center) }) ??
                            displays.first(where: { $0.frame.contains(pointer) }) else { throw AssistantAX.stale }
        return display.id
    }

    static func excluded(pid: pid_t?, bundle: String?) -> Bool {
        guard let pid, let bundle, !bundle.isEmpty else { return true }
        return pid == getpid() || AssistantSafety.sensitive.contains(bundle)
    }

    @MainActor static func capture(_ target: AssistantAX.Target, scope: Scope, launcher: Launcher?,
                                   displayIndex: Int? = nil, displayID: CGDirectDisplayID? = nil) async throws -> Frame {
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
        var selected: CGDirectDisplayID?
        switch scope {
        case .focused_window:
            filter = SCContentFilter(desktopIndependentWindow: window)
            bounds = window.frame
        case .active_display:
            let pointer = NSEvent.mouseLocation
            let point = CGPoint(x: pointer.x, y: height - pointer.y)
            let ids = NSScreen.screens.map { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
            let id = try displayID ?? selectDisplay(index: displayIndex, screens: ids,
                displays: content.displays.map { ($0.displayID, $0.frame) }, window: window.frame, pointer: point)
            guard let display = content.displays.first(where: { $0.displayID == id }) else { throw AssistantAX.stale }
            selected = id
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
        let frame = try Frame(target: target, scope: scope, windowID: window.windowID,
                              transform: transform, image: image, diff: AssistantFrameDiff(image), displayID: selected)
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

    static func pointerRisk(bundle: String, label: String, text: String) throws -> RiskTier {
        guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, label.count <= 240 else {
            throw AssistantTools.invalid
        }
        guard bundle != "com.apple.systempreferences" else { throw AssistantAX.stale }
        return try AssistantSafety.controlRisk(bundle: bundle, label: label, context: text)
    }
}

extension AssistantTools {
    func prepareVision(_ call: AssistantToolCall, mode: AssistantMode, canObserve: Bool) async throws -> AssistantAction {
        let args = try Self.arguments(AssistantVision.Arguments.self, for: call)
        let epoch = engine?.sessionEpoch
        if call.name == "vision_capture" {
            guard canObserve, let scope = args.scope, args.display_index.map({ $0 > 0 && scope == .active_display }) != false
            else { throw Self.invalid }
            let target = try target(named: args.app_name)
            return AssistantAction(title: "观察画面", target: target.name) { [self] in
                try check(target.bundle)
                let frame = try await AssistantVision.capture(target, scope: scope, launcher: launcher, displayIndex: args.display_index)
                try checkSession(epoch)
                try check(target.bundle)
                let data = try await frame.encode()
                try checkSession(epoch)
                try check(target.bundle)
                ax.reset()
                lastFrame = frame
                return .image("已观察 \(target.name)，宽 \(frame.image.width)，高 \(frame.image.height)。" + displayNote(frame), data)
            }
        }
        guard let frame = lastFrame else { throw LumenError("需要先观察当前窗口，才能进行视觉定位。") }
        let target = frame.target
        let transform = frame.transform
        if call.name == "guide_annotate" {
            try checkFront(target)
            guard mode == .guide, let region = args.target, let style = args.style,
                  let label = args.label, !label.isEmpty, label.count <= 80,
                  (0...1000).contains(region.width ?? 0), (0...1000).contains(region.height ?? 0) else { throw Self.invalid }
            let point = try transform.checkedPoint(CGPoint(x: region.x, y: region.y))
            let size = CGSize(width: max(26, (region.width ?? 0) * transform.quartzRect.width / 1000),
                              height: max(26, (region.height ?? 0) * transform.quartzRect.height / 1000))
            return AssistantAction(title: "标注位置") { [self] in
                try checkFront(target)
                try checkSession(epoch)
                try annotate(.init(point: transform.appKit(point), size: size, style: style, label: label), frame: frame)
                if args.done == true {
                    let summary = args.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return .answer(summary.isEmpty ? label : summary, nil)
                }
                return .observation("已标注目标位置。")
            }
        }
        guard mode == .act else { throw Self.invalid }
        let sequence = call.name == "vision_sequence"
        let steps = try sequence ? AssistantVision.sequenceSteps(call) : [(call.name, args)]
        var actions = [VisualInput]()
        var typed = ""
        for (name, step) in steps {
            try checkSession(epoch)
            actions.append(try await prepareInput(name, args: step, frame: frame))
            try checkSession(epoch)
            if name == "vision_type_text", let text = step.text { typed += text }
        }
        if sequence, actions.count > 1 {
            func sameWindow(_ hit: AssistantVision.Hit?) -> Bool {
                hit?.pid == target.pid && hit?.window == frame.windowID
            }
            for action in actions where action.point != nil {
                guard sameWindow(action.hit), action.end == nil || sameWindow(action.destination) else {
                    throw LumenError("跨窗口连续操作请拆分为单步执行，以便重新核对焦点与安全边界。")
                }
            }
        }
        guard let first = actions.first else { throw Self.invalid }
        let sensitive = AssistantSafety.secureNode([typed])
        let high = sensitive || actions.contains { $0.risk == .high } || AssistantSafety.highRisk(typed)
        let risk: RiskTier = high ? .high : (actions.contains { $0.risk == .reversible } ? .reversible : .readOnly)
        let title = sequence ? "连续操作 · \(actions.count) 步" : first.title
        let preview = steps.first?.0 == "vision_scroll" ? nil : first.point
        let detail = sequence ? actions.enumerated().map { "\($0.offset + 1). \($0.element.title) \($0.element.detail)" }
            .joined(separator: "\n") : first.detail
        let reason = sensitive ? "输入内容包含可能敏感的关键词，请核对目标输入框后再确认" : "此操作可能涉及提交、终端输入或不可撤销的操作。"
        return AssistantAction(title: title, target: target.name, detail: detail, risk: risk, reason: reason) { [self] in
            try checkSession(epoch)
            if let point = preview {
                try await previewVision(transform.appKit(point))
                try checkSession(epoch)
            }
            try await validateFrame(frame, actions: actions, epoch: epoch, canObserve: canObserve)
            for (index, action) in actions.enumerated() {
                if index > 0, !action.isWait, !actions[index - 1].isWait { try await Task.sleep(for: .milliseconds(60)) }
                try checkSession(epoch)
                try await send(action, frame: frame, epoch: epoch)
                if index == 0, overlay.cursor != nil, preview != nil { overlay.clicked() }
            }
            return finishVision(frame, canObserve: canObserve, hit: actions.last?.destination ?? actions.last?.hit)
        }
    }

    func displayNote(_ frame: AssistantVision.Frame) -> String {
        guard let id = frame.displayID else { return "" }
        let previous = displayFingerprints.updateValue(frame.diff, forKey: id)
        return previous.map { $0.mad(frame.diff) < 0.8 } == true ? "该屏幕画面较上次无明显变化。" : ""
    }

    struct VisualInput {
        let title: String
        let detail: String
        let risk: RiskTier
        var point: CGPoint?
        var end: CGPoint?
        var hit: AssistantVision.Hit?
        var destination: AssistantVision.Hit?
        var isWait = false
        var points: [CGPoint] { [point, end].compactMap { $0 } }
        let send: @MainActor (AssistantInput) async throws -> Void
    }

    func prepareInput(_ name: String, args: AssistantVision.Arguments, frame: AssistantVision.Frame) async throws -> VisualInput {
        let target = frame.target
        let epoch = engine?.sessionEpoch
        func point(_ x: CGFloat?, _ y: CGFloat?) throws -> CGPoint {
            guard let x, let y else { throw Self.invalid }
            return try frame.transform.checkedPoint(CGPoint(x: x, y: y))
        }
        switch name {
        case "vision_wait":
            _ = try inspect(frame, at: nil)
            guard let ms = args.ms, (50...500).contains(ms) else { throw Self.invalid }
            return VisualInput(title: "等待", detail: "\(ms) 毫秒", risk: .readOnly, isWait: true) { input in
                try input.validate(nil)
                try await Task.sleep(for: .milliseconds(ms))
            }
        case "vision_click", "vision_drag", "vision_scroll":
            let drag = name == "vision_drag"
            let start = try drag ? point(args.from_x, args.from_y) : point(args.x, args.y)
            let end = try drag ? point(args.to_x, args.to_y) : nil
            let hit = try inspect(frame, at: start)
            let destination = try end.flatMap { try inspect(frame, at: $0) }
            if frame.scope == .active_display, let end {
                for point in AssistantInput.dragPoints(from: start, to: end).dropLast() {
                    _ = try inspect(frame, at: point)
                }
            }
            let label = args.target_desc ?? (name == "vision_scroll" ? "滚动" : "")
            var text = try await localText(frame, at: start)
            try checkSession(epoch)
            if let end {
                let drop = try await localText(frame, at: end)
                try checkSession(epoch)
                if !drop.isEmpty { text += " " + drop }
            }
            let risk = try AssistantVision.pointerRisk(bundle: hit?.bundle ?? target.bundle, label: label, text: text)
            var detail = "\(label) · (\(Int(start.x)), \(Int(start.y)))"
            if let hit, hit.pid != target.pid { detail += " · " + hit.bundle }
            if !text.isEmpty { detail += "\n附近文字 · " + text }
            if name == "vision_scroll" {
                guard let dx = args.delta_x, let dy = args.delta_y, (-2000...2000).contains(dx), (-2000...2000).contains(dy),
                      dx != 0 || dy != 0 else { throw Self.invalid }
                return VisualInput(title: "滚动画面", detail: "横向 \(dx) · 纵向 \(dy) 像素 · " + detail, risk: risk,
                                   point: start, hit: hit) { try await $0.scroll(start, dx: dx, dy: dy) }
            }
            if let end {
                detail += " → (\(Int(end.x)), \(Int(end.y)))"
                if let destination, destination.pid != target.pid { detail += " · " + destination.bundle }
                return VisualInput(title: "拖拽", detail: detail, risk: risk,
                                   point: start, end: end, hit: hit, destination: destination) {
                    try await $0.drag(from: start, to: end)
                }
            }
            guard let button = args.button, ["left", "right"].contains(button),
                  let clicks = args.clicks, (1...2).contains(clicks) else { throw Self.invalid }
            let title = (button == "right" ? "右键" : "") + (clicks == 2 ? "双击" : "点击")
            return VisualInput(title: title, detail: detail, risk: risk, point: start, hit: hit) {
                try await $0.click(start, right: button == "right", count: clicks)
            }
        case "vision_type_text":
            _ = try inspect(frame, at: nil)
            guard let text = args.text, !text.isEmpty, text.utf8.count <= 4096,
                  text.rangeOfCharacter(from: .controlCharacters) == nil else { throw Self.invalid }
            let submit = args.submit == true
            let risk: RiskTier = submit || AssistantSafety.terminal(target.bundle) || AssistantSafety.highRisk(text)
                || AssistantSafety.secureNode([text]) ? .high : .reversible
            return VisualInput(title: submit ? "输入并提交" : "输入文字", detail: text, risk: risk) {
                try await $0.type(text, submit: submit, to: target.pid)
            }
        case "vision_hotkey":
            _ = try inspect(frame, at: nil)
            guard let key = args.key, let modifiers = args.modifiers else { throw Self.invalid }
            let keypress = try AssistantVision.ShortcutInput(key: key, modifiers: modifiers)
            let risk: RiskTier = keypress.high || AssistantSafety.terminal(target.bundle) ? .high : .reversible
            return VisualInput(title: "发送快捷键", detail: keypress.title, risk: risk) {
                try $0.key(keypress.code, flags: keypress.flags, to: target.pid)
            }
        default: throw Self.invalid
        }
    }

    private func validateHit(_ point: CGPoint?, action: VisualInput, frame: AssistantVision.Frame) throws {
        let current = try inspect(frame, at: point)
        if let point, point == action.point && current != action.hit || point == action.end && current != action.destination {
            throw AssistantAX.stale
        }
    }

    func validateFrame(_ frame: AssistantVision.Frame, actions: [VisualInput], epoch: UInt64?, canObserve: Bool) async throws {
        try checkSession(epoch)
        _ = try inspect(frame, at: nil)
        for action in actions {
            for point in action.points { try validateHit(point, action: action, frame: frame) }
        }
        let points = actions.flatMap(\.points)
        guard canObserve, !points.isEmpty, frame.capturedAt.duration(to: .now) > .milliseconds(1500) else { return }
        let fresh = try await recapture(frame)
        try checkSession(epoch)
        guard fresh.windowID == frame.windowID, fresh.displayID == frame.displayID,
              AssistantCoordinateTransform.unchanged(frame.transform.quartzRect, fresh.transform.quartzRect) else {
            throw AssistantAX.stale
        }
        for point in points {
            guard let old = frame.crop(at: point), let new = fresh.crop(at: point),
                  try AssistantFrameDiff(old).mad(AssistantFrameDiff(new)) < 4 else { throw AssistantAX.stale }
        }
    }

    func send(_ action: VisualInput, frame: AssistantVision.Frame, epoch: UInt64?) async throws {
        let input = AssistantInput(sink: sink) { [self] point in
            try checkSession(epoch)
            try validateHit(point, action: action, frame: frame)
        }
        try await action.send(input)
        try checkSession(epoch)
    }

    func finishVision(_ frame: AssistantVision.Frame, canObserve: Bool, hit: AssistantVision.Hit?) -> AssistantResult {
        lastFrame = nil
        ax.reset()
        guard canObserve else { return .observation("已发出操作，已达看屏推理上限，未截图验证。请汇总实际结果。") }
        let epoch = engine?.sessionEpoch
        return .verify { try await self.verifyVision(frame, hit: hit, epoch: epoch) }
    }

    private func verifyVision(_ previous: AssistantVision.Frame, hit: AssistantVision.Hit?, epoch: UInt64?) async throws -> AssistantVerification {
        let deadline = ContinuousClock.now + .milliseconds(1200)
        var delay = Duration.milliseconds(140)
        var changed: AssistantFrameDiff?
        while true {
            try await Task.sleep(until: min(deadline, .now + delay))
            try checkSession(epoch)
            var source = previous
            if previous.scope == .active_display, let hit, hit.pid != previous.target.pid,
               let app = front, app.processIdentifier == hit.pid, app.bundleIdentifier == hit.bundle {
                source.target = .init(pid: hit.pid, bundle: hit.bundle, name: app.localizedName ?? hit.bundle)
            }
            try checkFront(source.target)
            let frame = try await recapture(source)
            try checkSession(epoch)
            try checkFront(source.target)
            let mad = previous.diff.mad(frame.diff)
            if .now >= deadline || changed.map({ $0.mad(frame.diff) < 1.5 }) == true {
                let data = try await frame.encode()
                try checkSession(epoch)
                try checkFront(source.target)
                lastFrame = frame
                return AssistantVerification(text: "操作后的画面。" + displayNote(frame), before: previous.diff.fingerprint,
                    after: mad < 1 ? previous.diff.fingerprint : frame.diff.fingerprint, image: data)
            }
            changed = mad >= 2 ? frame.diff : nil
            delay = .milliseconds(changed == nil ? 180 : 140)
        }
    }
}
