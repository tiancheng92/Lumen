import AppKit
import Carbon

struct AssistantAX: Sendable {
    enum Value: Decodable, Sendable {
        case string(String), number(Double), flag(Bool)
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let flag = try? container.decode(Bool.self) { self = .flag(flag) }
            else if let number = try? container.decode(Double.self), number.isFinite { self = .number(number) }
            else { self = .string(try container.decode(String.self)) }
        }
        var text: String {
            switch self {
            case .flag(let flag): flag ? "开启" : "关闭"
            case .number(let number): String(number)
            case .string(let text): text
            }
        }
        func object(for role: String) throws -> CFTypeRef {
            switch (role, self) {
            case ("AXCheckBox", .flag(let flag)): return NSNumber(value: flag)
            case ("AXCheckBox", .number(let number)) where number == 0 || number == 1: return NSNumber(value: number)
            case ("AXSlider", .number(let number)): return NSNumber(value: number)
            case ("AXTextField", .string(let text)), ("AXTextArea", .string(let text)):
                guard !text.contains("\0"), text.utf8.count <= 4096 else { throw AssistantAX.stale }
                return text as NSString
            default: throw AssistantAX.stale
            }
        }
    }

    struct Arguments: Decodable {
        let app_name: String?
        let node_id: Int?
        let expected_label: String?
        let value: Value?
        let menu_path: [String]?
    }

    struct Target: Equatable, Sendable {
        let pid: pid_t
        let bundle: String
        let name: String
    }

    struct Node: Equatable, Sendable {
        let path: [Int]
        let role: String
        let label: String
        let context: String
        let frame: CGRect
        let enabled: Bool
        let value: String
    }

    struct Snapshot: Sendable {
        let target: Target
        let window: CFHashCode
        let title: String
        let bounds: CGRect
        var nodes = [Node]()
        var truncated = false

        var fingerprint: Int {
            var hash = Hasher()
            hash.combine(window)
            hash.combine(title)
            for node in nodes {
                hash.combine(node.role)
                hash.combine(node.label)
                hash.combine(node.value)
                hash.combine(node.enabled)
            }
            return hash.finalize()
        }
    }

    static let stale = LumenError("目标控件或窗口已变化，操作已取消。请重新观察。")
    private(set) var observationVersion = 0
    private(set) var latest: Snapshot?
    private var handles = [Int: Node]()

    mutating func reset() {
        handles.removeAll()
        latest = nil
    }

    mutating func replace(with snapshot: Snapshot) -> String {
        reset()
        observationVersion += 1
        latest = snapshot
        func rect(_ f: CGRect) -> String { String(format: "(%.0f,%.0f,%.0f,%.0f)", f.minX, f.minY, f.width, f.height) }
        var lines = ["App: \(snapshot.target.name) | Window: \(snapshot.title) \(rect(snapshot.bounds))"]
        for (offset, node) in snapshot.nodes.prefix(Self.maxNodes).enumerated() {
            let id = (observationVersion - 1) * 1000 + offset + 1
            handles[id] = node
            let value = node.value.isEmpty ? "" : " value=\(node.value)"
            lines.append("[#\(id)] \(node.role) \"\(node.label)\"\(value)\(node.enabled ? "" : " disabled") \(rect(node.frame))")
        }
        if snapshot.truncated { lines.append("[已达到观察预算，结果已截断]") }
        return lines.joined(separator: "\n")
    }

    func resolve(_ id: Int, label: String?) throws -> Node {
        guard let node = handles[id], node.enabled, label == nil || label == node.label else { throw Self.stale }
        return node
    }

    static func background<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: operation)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    static func snapshot(_ target: Target) async throws -> Snapshot {
        try await background { try Reader(target).snapshot() }
    }

    static func perform(_ node: Node, in snapshot: Snapshot, value: Value?) async throws -> CGPoint? {
        try await background { try Reader(snapshot.target).perform(node, in: snapshot, value: value) }
    }

    static func menu(_ target: Target, path: [String]) async throws {
        try await background { try Reader(target).menu(path) }
    }

    private static let roles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXTextField",
            "AXTextArea", "AXSlider", "AXTab", "AXMenuItem", "AXRow", "AXLink", "AXDisclosureTriangle", "AXStaticText"]

    static let maxPhysicalDepth = 24
    static let maxSemanticDepth = 10
    static let maxNodes = 250
    static let metadataKeys = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                               kAXHelpAttribute, kAXPlaceholderValueAttribute, kAXIdentifierAttribute, "AXHidden"]
    static func metadata(_ values: [AnyObject]) -> (role: String, label: String)? {
        guard values.count == metadataKeys.count, let role = values[0] as? String, values[7] as? Bool != true,
              !AssistantSafety.secureNode(values.prefix(7).compactMap { $0 as? String }) else { return nil }
        let label = values[2...5].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        return (role, String(label.prefix(120)))
    }

    static func timeout(_ remaining: Duration) -> Float {
        let parts = remaining.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        return max(0.02, min(0.15, Float(seconds)))
    }

    static func scan<Element>(_ root: Element, into result: inout Snapshot, deadline: ContinuousClock.Instant,
                              metadata: (Element) -> (role: String, label: String)?, frame: (Element) -> CGRect?,
                              children: (Element) -> [Element], state: (Element, String) -> (Bool, String)) {
        func walk(_ element: Element, path: [Int], depth: Int, context: String) {
            guard path.count <= maxPhysicalDepth, result.nodes.count < maxNodes, .now < deadline, !Task.isCancelled
            else { result.truncated = true; return }
            guard let info = metadata(element) else { return }
            let box = frame(element)
            if let box, !box.isEmpty, !box.intersects(result.bounds) { return }
            let interactive = roles.contains(info.role)
            let nextDepth = depth + (!path.isEmpty && (interactive || !info.label.isEmpty) ? 1 : 0)
            guard nextDepth <= maxSemanticDepth else { result.truncated = true; return }
            if interactive, let box, !box.isEmpty {
                let (enabled, value) = state(element, info.role)
                if !info.label.isEmpty || info.role != "AXStaticText" || !value.isEmpty {
                    result.nodes.append(Node(path: path, role: info.role, label: info.label, context: context,
                                             frame: box, enabled: enabled, value: value))
                }
            }
            if info.role == "AXStaticText" { return }
            let parent = info.label.isEmpty ? context : String((context + " " + info.label).suffix(240))
            for (i, child) in children(element).enumerated() {
                if .now >= deadline || result.nodes.count >= maxNodes || Task.isCancelled { result.truncated = true; break }
                walk(child, path: path + [i], depth: nextDepth, context: parent)
            }
        }
        walk(root, path: [], depth: 0, context: "")
    }

    // AX objects stay on the worker. Only a path and the observed identity cross the actor boundary.
    private struct Reader {
        let target: Target
        let app: AXUIElement
        let deadline = ContinuousClock.now + .milliseconds(450)
        init(_ target: Target) throws {
            self.target = target
            app = AXUIElementCreateApplication(target.pid)
            guard AXIsProcessTrusted() else { throw WindowAccess.PermissionDenied() }
            try check()
        }

        func check() throws {
            try AssistantSafety.validate(targetBundleID: target.bundle, secureInput: IsSecureEventInputEnabled(),
                                         active: SessionActivity.current.active, protectedField: false)
        }

        func ready(_ element: AXUIElement) -> Bool {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero, !Task.isCancelled, !IsSecureEventInputEnabled() else { return false }
            AXUIElementSetMessagingTimeout(element, AssistantAX.timeout(remaining))
            return true
        }

        func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            guard ready(element) else { return nil }
            var result: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success ? result : nil
        }

        func ref(_ element: AXUIElement, _ key: String) -> AXUIElement? {
            guard let value = attribute(element, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }

        func frame(_ element: AXUIElement) -> CGRect? {
            guard let raw = attribute(element, "AXFrame"), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var rect = CGRect.zero
            guard AXValueGetValue(raw as! AXValue, .cgRect, &rect), !rect.isEmpty,
                  rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite else { return nil }
            return rect
        }

        func children(_ element: AXUIElement) -> [AXUIElement] {
            guard ready(element) else { return [] }
            var array: CFArray?
            guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, 512, &array) == .success else { return [] }
            return array as? [AXUIElement] ?? []
        }

        func window() throws -> AXUIElement {
            guard let window = ref(app, kAXFocusedWindowAttribute),
                  attribute(window, kAXMinimizedAttribute) as? Bool != true else { throw Self.noWindow }
            return window
        }
        static let noWindow = LumenError("未找到可读取的前台窗口。")

        func metadata(_ element: AXUIElement) -> (role: String, label: String)? {
            guard ready(element) else { return nil }
            var result: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, metadataKeys as CFArray, [], &result) == .success,
                  let values = result as? [AnyObject] else { return nil }
            return AssistantAX.metadata(values)
        }

        func nodeValue(_ element: AXUIElement, role: String) -> String {
            guard ["AXCheckBox", "AXRadioButton", "AXTextField", "AXTextArea", "AXSlider", "AXStaticText",
                   "AXRow", "AXPopUpButton", "AXTab"].contains(role) else { return "" }
            let key = role == "AXRow" || role == "AXTab" ? kAXSelectedAttribute : kAXValueAttribute
            let raw = attribute(element, key)
            if let text = raw as? String { return String(text.prefix(120)) }
            if let number = raw as? NSNumber { return number.stringValue }
            return ""
        }

        func snapshot() throws -> Snapshot {
            let focused = try window()
            guard let bounds = frame(focused), let info = metadata(focused) else { throw Self.noWindow }
            var result = Snapshot(target: target, window: CFHash(focused), title: info.label, bounds: bounds)
            AssistantAX.scan(focused, into: &result, deadline: deadline, metadata: metadata, frame: frame, children: children) {
                (attribute($0, kAXEnabledAttribute) as? Bool ?? false, nodeValue($0, role: $1))
            }
            try check()
            return result
        }

        func checkFront() throws {
            try check()
            guard attribute(app, kAXFrontmostAttribute) as? Bool == true else { throw stale }
        }

        func perform(_ node: Node, in snapshot: Snapshot, value: Value?) throws -> CGPoint? {
            let focused = try window()
            guard CFHash(focused) == snapshot.window, let bounds = frame(focused),
                  AssistantCoordinateTransform.unchanged(snapshot.bounds, bounds),
                  metadata(focused)?.label == snapshot.title else { throw stale }
            var element = focused
            for index in node.path {
                guard metadata(element) != nil else { throw stale }
                let next = children(element)
                guard next.indices.contains(index) else { throw stale }
                element = next[index]
            }
            guard let info = metadata(element), info.role == node.role, info.label == node.label,
                  let box = frame(element), AssistantCoordinateTransform.unchanged(node.frame, box),
                  attribute(element, kAXEnabledAttribute) as? Bool == true,
                  nodeValue(element, role: node.role) == node.value else { throw stale }
            try checkFront()
            if let value {
                let object = try value.object(for: node.role)
                var writable = DarwinBoolean(false)
                guard ready(element), AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable) == .success,
                      writable.boolValue else { throw LumenError("此控件的值不可写。") }
                try checkFront()
                guard ready(element), AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, object) == .success
                else { throw LumenError("未能更改控件的值。") }
            } else {
                guard ready(element) else { throw stale }
                let status = AXUIElementPerformAction(element, kAXPressAction as CFString)
                if status == .actionUnsupported {
                    let point = CGPoint(x: box.midX, y: box.midY)
                    var hit: AXUIElement?
                    guard bounds.contains(box), !node.label.isEmpty, ready(focused),
                          AXUIElementCopyElementAtPosition(focused, Float(point.x), Float(point.y), &hit) == .success,
                          hit == element else { throw stale }
                    try checkFront()
                    return point
                }
                guard status == .success else { throw LumenError("无法按下目标控件。") }
            }
            return nil
        }

        func menu(_ titles: [String]) throws {
            guard var current = ref(app, kAXMenuBarAttribute) else { throw stale }
            for (index, title) in titles.enumerated() {
                let matches = children(current).filter { attribute($0, kAXTitleAttribute) as? String == title }
                guard matches.count == 1, let item = matches.first, metadata(item) != nil,
                      attribute(item, kAXEnabledAttribute) as? Bool == true else { throw stale }
                if index == titles.count - 1 { current = item }
                else if let menu = children(item).first(where: { attribute($0, kAXRoleAttribute) as? String == kAXMenuRole }) {
                    current = menu
                } else { throw stale }
            }
            try checkFront()
            guard ready(current), AXUIElementPerformAction(current, kAXPressAction as CFString) == .success else { throw stale }
        }
    }
}

extension AssistantTools {
    func target(named name: String?) throws -> AssistantAX.Target {
        guard let launcher else { throw Self.invalid }
        var app = front
        if let name {
            let choices = Self.matches(name, apps: launcher.apps, options: launcher.appSearchOptions)
            guard choices.count == 1, let match = choices.first else { throw LumenError("无法唯一确定目标应用。") }
            let url = URL(fileURLWithPath: match.path).resolvingSymlinksInPath()
            app = NSWorkspace.shared.runningApplications.first { $0.bundleURL?.resolvingSymlinksInPath() == url }
        }
        guard let app, !app.isTerminated, app != .current, let bundle = app.bundleIdentifier else {
            throw LumenError("请先打开目标应用。")
        }
        try check(bundle)
        return AssistantAX.Target(pid: app.processIdentifier, bundle: bundle, name: app.localizedName ?? bundle)
    }

    func readAX(_ target: AssistantAX.Target) async throws -> AssistantAX.Snapshot {
        let epoch = engine?.sessionEpoch
        try check(target.bundle)
        let snapshot = try await AssistantAX.snapshot(target)
        try checkSession(epoch)
        try check(target.bundle)
        return snapshot
    }

    func prepareAX(_ call: AssistantToolCall, mode: AssistantMode) async throws -> AssistantAction {
        let args = try Self.arguments(AssistantAX.Arguments.self, for: call)
        if call.name == "ax_snapshot" {
            let target = try target(named: args.app_name)
            return AssistantAction(title: "读取窗口控件", target: target.name) { [self] in
                ax.reset()
                try check(target.bundle)
                if case .desktop(_, let snapshot?) = takePrefetch(), snapshot.target == target, AXIsProcessTrusted() {
                    return .observation(ax.replace(with: snapshot))
                }
                let snapshot = try await readAX(target)
                return .observation(ax.replace(with: snapshot))
            }
        }
        guard mode == .act else { throw Self.invalid }
        let snapshot: AssistantAX.Snapshot
        let detail: String
        let title: String
        let risk: RiskTier
        let epoch = engine?.sessionEpoch
        let perform: @MainActor () async throws -> Void
        if call.name == "ax_menu_click" {
            guard let path = args.menu_path, (2...6).contains(path.count),
                  path.allSatisfy({ !$0.isEmpty && $0.count <= 120 }) else { throw Self.invalid }
            let target = try target(named: args.app_name)
            try checkFront(target)
            snapshot = try await readAX(target)
            detail = path.joined(separator: " → ")
            title = "选择菜单项"
            risk = try AssistantSafety.controlRisk(bundle: target.bundle, label: detail, context: snapshot.title)
            perform = { try await AssistantAX.menu(target, path: path) }
        } else {
            guard let latest = ax.latest, let id = args.node_id, ["ax_press", "ax_set_value"].contains(call.name),
                  call.name == "ax_press" ? args.expected_label != nil && args.value == nil : args.value != nil else {
                throw Self.invalid
            }
            let node = try ax.resolve(id, label: args.expected_label)
            snapshot = latest
            let label = node.label.isEmpty ? node.value : node.label
            title = args.value == nil ? "按下控件" : "修改控件"
            detail = (label.isEmpty ? "\(node.role) #\(id)" : label) + (args.value.map { " → " + $0.text } ?? "")
            risk = try AssistantSafety.controlRisk(bundle: snapshot.target.bundle, label: label,
                context: snapshot.title + " " + node.context, input: args.value?.text)
            perform = { [self] in
                if let point = try await AssistantAX.perform(node, in: latest, value: args.value) {
                    let input = AssistantInput(sink: sink) { [self] _ in
                        try checkSession(epoch)
                        try checkFront(latest.target)
                        guard AXIsProcessTrusted() else { throw WindowAccess.PermissionDenied() }
                        try AssistantVision.checkAXPoint(point, in: latest)
                    }
                    try await input.click(point)
                }
            }
        }
        let target = snapshot.target
        try checkFront(target)
        return AssistantAction(title: title, target: target.name, detail: detail, risk: risk,
                               reason: "此控件或输入可能提交数据、影响系统或执行不可撤销的操作。") { [self] in
            try checkFront(target)
            ax.reset()
            lastFrame = nil
            try checkSession(epoch)
            try await perform()
            try checkSession(epoch)
            try checkFront(target)
            return .verify {
                try await Task.sleep(for: .milliseconds(150))
                try self.checkSession(epoch)
                try self.checkFront(target)
                let after = try await self.readAX(target)
                try self.checkSession(epoch)
                return AssistantVerification(text: self.ax.replace(with: after), before: snapshot.fingerprint, after: after.fingerprint)
            }
        }
    }
}
