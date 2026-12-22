import AppKit
@preconcurrency import ApplicationServices

struct SwitchPage {
    static let capacity = 8
    let number: Int
    let total: Int
    let indices: Range<Int>

    init(count: Int, index: Int) {
        let size = Self.capacity
        total = max(1, (count + size - 1) / size)
        number = min(index / size, total - 1)
        indices = number * size ..< min((number + 1) * size, count)
    }

    func turn(_ delta: Int) -> Int { (number + delta + total) % total * Self.capacity }
}

struct SwitchTab: Sendable {
    let element: AXUIElement
    let title: String
    let current: Bool
    let number: Int
    let windowNumber: Int?

    static func displayTitle(_ value: String) -> String {
        // Chrome appends transient memory statistics to the accessible tab name.
        value.replacing(#/ - (?:内存用量|記憶體用量|Memory usage) - [0-9.,]+\s*[KMGT]?B$/#, with: "")
    }

    static func expand(_ windows: [SwitchWindow], for url: URL?) -> [SwitchWindow] {
        guard let url, let bundle = Bundle(url: url) else { return windows }
        let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        let browser = types.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains("https") == true }
        var results = [SwitchWindow]()
        for (index, window) in windows.enumerated() {
            if Task.isCancelled { return [] }
            let tabs = read(window.element, browser: browser, windowNumber: windows.count > 1 ? index + 1 : nil)
            guard !tabs.isEmpty, browser || tabs.count > 1 else { results.append(window); continue }
            for tab in tabs {
                var item = window
                item.tab = tab
                results.append(item)
            }
        }
        return results
    }

    // Only visit tab-strip containers. Web content and terminal text are never traversed.
    private static func read(_ window: AXUIElement, browser: Bool, windowNumber: Int?) -> [Self] {
        var tabs = [Self]()
        var timedOut = false
        func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, key as CFString, &value)
            if status == .cannotComplete { timedOut = true }
            return status == .success ? value : nil
        }
        func append(_ element: AXUIElement) {
            var values: CFArray?
            let keys = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXSelectedAttribute] as CFArray
            let status = AXUIElementCopyMultipleAttributeValues(element, keys, [], &values)
            if status == .cannotComplete { timedOut = true }
            guard let items = values as? [Any], items.count == 4 else { return }
            let name = items.prefix(2).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            let number = tabs.count + 1
            tabs.append(Self(element: element, title: name.map(displayTitle) ?? "标签页 \(number)",
                             current: items[2] as? Bool == true || items[3] as? Bool == true,
                             number: number, windowNumber: windowNumber))
        }
        func visit(_ node: AXUIElement, depth: Int, inStrip: Bool) {
            guard depth <= 16, !timedOut, !Task.isCancelled else { return }
            AXUIElementSetMessagingTimeout(node, 0.08)
            guard let role = attribute(node, kAXRoleAttribute) as? String else { return }
            if role == kAXRadioButtonRole {
                if inStrip || attribute(node, kAXSubroleAttribute) as? String == "AXTabButton" { append(node) }
                return
            }
            let strip = role == kAXTabGroupRole
            if strip, let buttons = attribute(node, kAXTabsAttribute) as? [AXUIElement], !buttons.isEmpty {
                for button in buttons {
                    if Task.isCancelled || timedOut { return }
                    AXUIElementSetMessagingTimeout(button, 0.08)
                    if browser || attribute(button, kAXSubroleAttribute) as? String == "AXTabButton" { append(button) }
                }
                return
            }
            guard depth == 0 || strip || (browser || inStrip) &&
                [kAXGroupRole, kAXToolbarRole, kAXSplitGroupRole, kAXScrollAreaRole, "AXOpaqueProviderGroup"].contains(role),
                let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] else { return }
            for child in children {
                visit(child, depth: depth + 1, inStrip: inStrip || strip)
            }
        }
        visit(window, depth: 0, inStrip: false)
        return tabs
    }
}
