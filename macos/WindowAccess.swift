import ApplicationServices
import Foundation
import os

final class WindowAccess {
    private let app: AXUIElement
    let element: AXUIElement
    private(set) var frame: CGRect
    private var last: CGRect
    private let enhanced = "AXEnhancedUserInterface" as CFString
    private var restoreEnhanced = false
    private var chrome: ChromeBounds?
    var slide = false
    private var constrainedSize = CGSize.zero
    private let adjusted = OSAllocatedUnfairLock<CGRect?>(initialState: nil)
    var usesChromeBounds: Bool { chrome != nil }

    struct PermissionDenied: LocalizedError {
        var errorDescription: String? { "请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 Lumen 控制当前应用。" }
    }

    init(pid: pid_t) throws {
        guard AXIsProcessTrusted() else { throw PermissionDenied() }
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var focused: CFTypeRef?
        let missing = "当前应用没有可调整的焦点窗口。"
        try Self.check(AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused), missing)
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { throw LumenError(missing) }
        element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)
        frame = try Self.readFrame(element)
        last = frame
    }

    func refreshFrame() throws {
        frame = try Self.readFrame(element)
        last = frame
    }

    func matchesAdjustment(_ next: WindowAccess) -> Bool {
        CFEqual(element, next.element) && adjusted.withLock { $0 } == next.frame
    }

    private func attribute(_ object: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(object, key as CFString, &value) == .success ? value : nil
    }

    var isFocused: Bool {
        guard let focused = attribute(app, kAXFocusedWindowAttribute) else { return false }
        return CFEqual(focused, element)
    }

    @available(macOS 15, *)
    func tileUsingWindowMenu(_ identifier: String) -> Bool {
        // Match accessibility identifiers, independent of the application's menu language.
        guard CFPreferencesCopyAppValue("EnableTiledWindowMargins" as CFString, "com.apple.WindowManager" as CFString) as? Bool == false,
              let bar = attribute(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
        // The app's AX timeout does not carry over to its menu items.
        let deadline = ContinuousClock.now + .milliseconds(60)
        func menuAttribute(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
            guard ContinuousClock.now < deadline else { return nil }
            AXUIElementSetMessagingTimeout(item, 0.05)
            return attribute(item, key)
        }
        func children(_ item: AXUIElement) -> [AXUIElement] {
            menuAttribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        func id(_ item: AXUIElement) -> String? { menuAttribute(item, kAXIdentifierAttribute) as? String }
        for menu in children(bar as! AXUIElement).reversed() {
            guard let submenu = children(menu).first else { continue }
            let items = children(submenu)
            guard let first = items.first, id(first) == "performMiniaturize:",
                  let fill = items.first(where: { id($0) == "_zoomFill:" }) else { continue }
            var action: AXUIElement? = fill
            if identifier != "_zoomFill:" {
                action = items.lazy.flatMap(children).flatMap(children).first { id($0) == identifier }
            }
            guard let action, menuAttribute(action, kAXEnabledAttribute) as? Bool == true,
                  attribute(element, kAXMainAttribute) as? Bool == true, isFocused else { return false }
            return AXUIElementPerformAction(action, kAXPressAction as CFString) == .success
        }
        return false
    }

    private static func check(_ result: AXError, _ message: String) throws {
        switch result {
        case .success: return
        case .apiDisabled: throw PermissionDenied()
        case .cannotComplete: throw LumenError("当前应用暂时没有响应，请稍后重试。")
        default: throw LumenError(message)
        }
    }

    private static func readFrame(_ window: AXUIElement) throws -> CGRect {
        let keys = [kAXPositionAttribute, kAXSizeAttribute, "AXFullScreen"] as CFArray
        var values: CFArray?
        let message = "无法读取当前窗口的位置和大小。"
        try check(AXUIElementCopyMultipleAttributeValues(window, keys, [], &values), message)
        guard let values = values as? [AnyObject], values.count == 3 else { throw LumenError(message) }
        if values[2] as? Bool == true { throw LumenError("请先退出全屏模式。") }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(values[0]) == AXValueGetTypeID(), CFGetTypeID(values[1]) == AXValueGetTypeID(),
              AXValueGetValue(values[0] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(values[1] as! AXValue, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { throw LumenError(message) }
        return CGRect(origin: origin, size: size)
    }

    private func requireWritable(_ key: String, _ message: String) throws {
        var writable: DarwinBoolean = false
        try Self.check(AXUIElementIsAttributeSettable(element, key as CFString, &writable), message)
        guard writable.boolValue else { throw LumenError(message) }
    }

    private func set(_ key: String, _ value: AXValue?) throws {
        guard let value else { throw LumenError("无效的窗口位置或大小。") }
        try Self.check(AXUIElementSetAttributeValue(element, key as CFString, value), "无法调整当前窗口。")
    }

    func selectChromeWindow(pid: pid_t, target: CGRect, reusing cached: ChromeBounds?) -> ChromeBounds? {
        guard let bounds = ChromeBounds(pid: pid, frame: frame, target: target, reusing: cached),
              attribute(element, kAXMainAttribute) as? Bool == true, isFocused else { return nil }
        chrome = bounds
        return bounds
    }

    func prepare(for target: CGRect) throws {
        try requireWritable(kAXPositionAttribute, "当前窗口不支持移动。")
        if target.size != frame.size {
            try requireWritable(kAXSizeAttribute, "当前窗口不支持调整大小。")
        }
        guard chrome == nil else { return }

        // Enhanced UI animates each AX write separately, so a move can cancel a resize.
        var original: CFTypeRef?
        restoreEnhanced = AXUIElementCopyAttributeValue(app, enhanced, &original) == .success && original as? Bool == true
        // AppKit can apply the change while returning attributeUnsupported.
        if restoreEnhanced { AXUIElementSetAttributeValue(app, enhanced, kCFBooleanFalse) }
    }

    func restore() {
        chrome?.drain()
        chrome = nil
        guard restoreEnhanced else { return }
        AXUIElementSetAttributeValue(app, enhanced, kCFBooleanTrue)
        restoreEnhanced = false
    }

    deinit { restore() }

    static func position(_ next: CGRect, fitting size: CGSize, in bounds: CGRect) -> CGPoint {
        var point = next.origin
        if size.width > next.width { point.x = min(point.x, max(bounds.minX, bounds.maxX - size.width)) }
        if size.height > next.height { point.y = min(point.y, max(bounds.minY, bounds.maxY - size.height)) }
        return point
    }

    func move(to next: CGRect, in bounds: CGRect, final: Bool = false) throws {
        if chrome != nil {
            guard final || next != last else { return }
            try chrome?.update(next, final: final)
            last = next
            return
        }
        var size = next.size
        var origin = Self.position(next, fitting: constrainedSize, in: bounds)
        // Make room before growing a window pinned to the bottom or right edge.
        let moveFirst = slide || size.height > last.height || size.width > last.width
        if moveFirst && origin != last.origin {
            try set(kAXPositionAttribute, AXValueCreate(.cgPoint, &origin))
            last.origin = origin
        }
        if size != last.size {
            try set(kAXSizeAttribute, AXValueCreate(.cgSize, &size))
            // Only constrain the position. Terminal windows may round each resize to a character grid.
            let right = size.width < last.width && next.minX > frame.minX
            let down = size.height < last.height && next.minY > frame.minY
            if !final && (right || down) {
                let actual = try Self.readFrame(element)
                if right { constrainedSize.width = actual.width > size.width ? actual.width : 0 }
                if down { constrainedSize.height = actual.height > size.height ? actual.height : 0 }
                origin = Self.position(next, fitting: constrainedSize, in: bounds)
                if actual.width < last.width { constrainedSize.width = 0 }
                if actual.height < last.height { constrainedSize.height = 0 }
            }
        }
        if origin != last.origin { try set(kAXPositionAttribute, AXValueCreate(.cgPoint, &origin)) }
        last = CGRect(origin: origin, size: size)
    }

    func apply(_ target: CGRect, in bounds: CGRect) throws {
        do { try move(to: target, in: bounds, final: true) }
        catch where chrome != nil {
            restore()
            try refreshFrame()
            try prepare(for: target)
            try move(to: target, in: bounds, final: true)
        }
        var size = target.size
        var origin = target.origin

        // A move to another display can change the window's allowed size.
        var actual = try Self.readFrame(element)
        if size != frame.size && actual.size != size {
            try set(kAXSizeAttribute, AXValueCreate(.cgSize, &size))
            actual = try Self.readFrame(element)
        }

        // Keep right and bottom tiles anchored when the app enforces a minimum size.
        if target.minX > bounds.minX + 1 && abs(target.maxX - bounds.maxX) <= 1 {
            origin.x = max(bounds.minX, target.maxX - actual.width)
        }
        if target.minY > bounds.minY + 1 && abs(target.maxY - bounds.maxY) <= 1 {
            origin.y = max(bounds.minY, target.maxY - actual.height)
        }
        if origin != actual.origin {
            try set(kAXPositionAttribute, AXValueCreate(.cgPoint, &origin))
            actual = try Self.readFrame(element)
        }
        if actual.size != target.size { adjusted.withLock { [actual] in $0 = actual } }
    }
}

struct ChromeBounds {
    private let events: ApplicationEvents
    private let property: NSAppleEventDescriptor
    private var pending = 0

    init?(pid: pid_t, frame: CGRect, target: CGRect, reusing cached: Self?) {
        events = ApplicationEvents(pid: pid, timeout: 0.12)
        guard let expected = Self.rectangle(frame), Self.rectangle(target) != nil else { return nil }
        if let cached, cached.events.pid == pid {
            property = cached.property
            return
        }
        guard let window = try? events.frontWindow(), window.descriptorType == typeObjectSpecifier,
              window.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue == OSType(formUniqueID),
              window.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == OSType(cWindow),
              let bounds = try? events.property("pbnd", of: window),
              let current = try? events.get(bounds), current.descriptorType == typeQDRectangle,
              current.data == expected.data else { return nil }
        // Keep Chrome's unique window ID even if another window comes to the front.
        property = bounds
    }

    // Chrome's bounds property uses a QuickDraw rectangle in top, left, bottom, right order.
    static func rectangle(_ frame: CGRect) -> NSAppleEventDescriptor? {
        guard let top = Int16(exactly: frame.minY), let left = Int16(exactly: frame.minX),
              let bottom = Int16(exactly: frame.maxY), let right = Int16(exactly: frame.maxX) else { return nil }
        let data = [top, left, bottom, right].withUnsafeBytes { Data($0) }
        return NSAppleEventDescriptor(descriptorType: typeQDRectangle, data: data)
    }

    mutating func update(_ frame: CGRect, final: Bool) throws {
        guard let value = Self.rectangle(frame) else { throw LumenError("无效的窗口位置或大小。") }
        // Bound the queue without waiting a full round trip on every display tick.
        let wait = final || pending >= 4
        _ = try events.send("core", "setd", object: property, data: value, wait: wait)
        pending = wait ? 0 : pending + 1
    }

    func drain() {
        // On interruption, let prior writes finish before sampling the new starting frame.
        if pending > 0 { _ = try? events.get(property) }
    }
}
