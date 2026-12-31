import ApplicationServices
import Foundation
import os

final class WindowAccess {
    static let noWindow = "请先选中一个窗口"
    let pid: pid_t
    private let app: AXUIElement
    let element: AXUIElement
    private(set) var frame: CGRect
    private(set) var resizable = true
    private(set) var last: CGRect
    private let enhanced = "AXEnhancedUserInterface" as CFString
    private var restoreEnhanced = false
    private var chrome: ChromeBounds?
    var slide = false
    var slideSize = CGSize.zero
    private var constrainedSize = CGSize.zero
    private var checkedGrowth = false
    private let adjusted = OSAllocatedUnfairLock<(frame: CGRect, fixed: Bool)?>(initialState: nil)
    var usesChromeBounds: Bool { chrome != nil }

    func fits(_ area: CGRect) -> Bool {
        area.contains(frame) || (slideSize != .zero && area.contains(frame.origin))
    }

    struct PermissionDenied: LocalizedError {
        var errorDescription: String? { "请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 Lumen 控制当前应用。" }
    }

    init(pid: pid_t, timeout: Float = 0.25) throws {
        guard AXIsProcessTrusted() else { throw PermissionDenied() }
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var focused: CFTypeRef?
        try Self.check(AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused), Self.noWindow)
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { throw LumenError(Self.noWindow) }
        element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, timeout)
        frame = try Self.readFrame(element)
        last = frame
        guard try writable(kAXPositionAttribute) else { throw LumenError("当前窗口不支持移动") }
        resizable = try writable(kAXSizeAttribute)
    }

    func refreshFrame() throws {
        frame = try Self.readFrame(element)
        last = frame
    }

    func adjustedTarget(_ target: CGRect, for next: WindowAccess) -> CGRect? {
        guard CFEqual(element, next.element), let result = adjusted.withLock({ $0 }),
              result.frame == next.frame else { return nil }
        if result.fixed { next.resizable = false }
        return next.resizable ? target : next.frame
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
        case .cannotComplete: throw LumenError("应用暂时未响应")
        default: throw LumenError(message)
        }
    }

    private static func readFrame(_ window: AXUIElement) throws -> CGRect {
        let keys = [kAXPositionAttribute, kAXSizeAttribute, "AXFullScreen", kAXRoleAttribute,
                    kAXSubroleAttribute, kAXModalAttribute, kAXMinimizedAttribute]
        var values: CFArray?
        let message = "无法读取当前窗口的位置和大小。"
        try check(AXUIElementCopyMultipleAttributeValues(window, keys as CFArray, [], &values), message)
        guard let values = values as? [AnyObject], values.count == keys.count else { throw LumenError(message) }
        let role = values[3] as? String
        let subrole = values[4] as? String
        if role == kAXSheetRole || subrole == kAXDialogSubrole || subrole == kAXSystemDialogSubrole || values[5] as? Bool == true {
            throw LumenError("请先关闭对话框")
        }
        // Finder's desktop can report a display-sized AXScrollArea as its focused window.
        guard role == kAXWindowRole, values[6] as? Bool != true else { throw LumenError(noWindow) }
        if values[2] as? Bool == true { throw LumenError("请先退出全屏模式") }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(values[0]) == AXValueGetTypeID(), CFGetTypeID(values[1]) == AXValueGetTypeID(),
              AXValueGetValue(values[0] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(values[1] as! AXValue, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { throw LumenError(message) }
        return CGRect(origin: origin, size: size)
    }

    private func writable(_ key: String) throws -> Bool {
        var writable: DarwinBoolean = false
        let status = AXUIElementIsAttributeSettable(element, key as CFString, &writable)
        if status == .attributeUnsupported { return false }
        try Self.check(status, "无法检查当前窗口")
        return writable.boolValue
    }

    private func set(_ key: String, _ value: AXValue?) throws {
        guard let value else { throw LumenError("无效的窗口位置或大小。") }
        let result = AXUIElementSetAttributeValue(element, key as CFString, value)
        if key == kAXSizeAttribute, result == .attributeUnsupported || result == .failure {
            resizable = false
            return
        }
        try Self.check(result, "无法调整当前窗口。")
    }

    func selectChromeWindow(pid: pid_t, target: CGRect, reusing cached: ChromeBounds?) -> ChromeBounds? {
        guard let bounds = ChromeBounds(pid: pid, frame: frame, target: target, reusing: cached),
              attribute(element, kAXMainAttribute) as? Bool == true, isFocused else { return nil }
        chrome = bounds
        return bounds
    }

    func prepare() {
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

    // Keep the requested edges, centering on any axis the tile would fill.
    static func aligned(_ tile: CGRect, size: CGSize, in bounds: CGRect) -> CGRect {
        func offset(_ start: CGFloat, _ length: CGFloat, _ available: CGFloat, _ actual: CGFloat) -> CGFloat {
            let space = max(0, available - actual)
            if length == available { return (space / 2).rounded() }
            return start > 0 ? space : 0
        }
        let x = offset(tile.minX - bounds.minX, tile.width, bounds.width, size.width)
        let y = offset(tile.minY - bounds.minY, tile.height, bounds.height, size.height)
        return CGRect(origin: CGPoint(x: bounds.minX + x, y: bounds.minY + y), size: size)
    }

    static func growthOrigin(_ frame: CGRect, size: CGSize, fixed: CGPoint, in bounds: CGRect) -> CGPoint {
        // If either growing axis has room, macOS can resize it without moving the window first.
        if (size.width > frame.width && frame.maxX < bounds.maxX) ||
           (size.height > frame.height && frame.maxY < bounds.maxY) { return frame.origin }
        if fixed != frame.origin { return fixed }
        // Already at the requested corner. Free one point on just one axis.
        return size.width > frame.width ? CGPoint(x: frame.minX - 1, y: frame.minY)
                                        : CGPoint(x: frame.minX, y: frame.minY - 1)
    }

    func destination(_ target: CGRect, in bounds: CGRect, continuingWith next: WindowAccess? = nil) -> CGRect {
        guard !resizable else { return target }
        if let next, next.frame.size == frame.size { next.resizable = false }
        return target.size == frame.size ? target : Self.aligned(target, size: frame.size, in: bounds)
    }

    static func slidingFrame(_ rect: CGRect, minimum: CGSize) -> CGRect {
        CGRect(origin: rect.origin, size: CGSize(width: max(rect.width, minimum.width),
                                                height: max(rect.height, minimum.height)))
    }

    func move(to target: CGRect, in bounds: CGRect, progress: CGFloat = 1) throws {
        let final = progress >= 1
        func step(_ end: CGRect) -> CGRect {
            WindowManager.interpolate(from: frame, to: end, progress: progress)
        }
        let visible = step(destination(target, in: bounds))
        let next = final ? visible : Self.slidingFrame(visible, minimum: slideSize)
        if chrome != nil {
            guard final || next != last else { return }
            // Chrome can present the new position a refresh before the new size.
            if !final, last == frame, slideSize.width > frame.width || slideSize.height > frame.height {
                let expanded = Self.slidingFrame(frame, minimum: slideSize)
                try chrome?.update(expanded, final: false)
                last = expanded
                return
            }
            try chrome?.update(next, final: final)
            last = next
            return
        }
        var size = next.size
        var origin = Self.position(next, fitting: constrainedSize, in: bounds)
        let growth = max(size.width - frame.width, size.height - frame.height)
        let checkGrowth = !final && !checkedGrowth && resizable && growth > 0
        let fixed = checkGrowth ? step(Self.aligned(target, size: frame.size, in: bounds)).origin : nil
        // A terminal may ignore small changes until the next row or column.
        let largeEnough = growth >= 32
        if slide || size.height > last.height || size.width > last.width {
            var first = origin
            if let fixed {
                let current = CGRect(origin: last.origin, size: frame.size)
                first = fixed == last.origin && !largeEnough ? last.origin
                    : Self.growthOrigin(current, size: size, fixed: fixed, in: bounds)
            }
            if first != last.origin {
                try set(kAXPositionAttribute, AXValueCreate(.cgPoint, &first))
                last.origin = first
            }
        }
        if resizable && size != last.size {
            try set(kAXSizeAttribute, AXValueCreate(.cgSize, &size))
            // Only constrain the position. Terminal windows may round each resize to a character grid.
            let right = size.width < last.width && next.minX > frame.minX
            let down = size.height < last.height && next.minY > frame.minY
            if !final && (right || down || checkGrowth) {
                let actual = try Self.readFrame(element)
                if right { constrainedSize.width = actual.width > size.width ? actual.width : 0 }
                if down { constrainedSize.height = actual.height > size.height ? actual.height : 0 }
                origin = Self.position(next, fitting: constrainedSize, in: bounds)
                if actual.width < last.width { constrainedSize.width = 0 }
                if actual.height < last.height { constrainedSize.height = 0 }
                if let fixed {
                    checkedGrowth = actual.size != frame.size
                    if !checkedGrowth {
                        origin = fixed
                        if largeEnough { resizable = false }
                    }
                }
            }
        }
        if origin != last.origin { try set(kAXPositionAttribute, AXValueCreate(.cgPoint, &origin)) }
        last = CGRect(origin: origin, size: size)
    }

    @discardableResult
    func apply(_ target: CGRect, in bounds: CGRect) throws -> CGRect {
        do { try move(to: target, in: bounds) }
        catch where chrome != nil {
            restore()
            try refreshFrame()
            prepare()
            try move(to: target, in: bounds)
        }
        var size = target.size

        // A move to another display can change the window's allowed size.
        var actual = try Self.readFrame(element)
        if resizable && size != frame.size && actual.size != size {
            try set(kAXSizeAttribute, AXValueCreate(.cgSize, &size))
            actual = try Self.readFrame(element)
            if actual.size == frame.size && (size.width > frame.width || size.height > frame.height) { resizable = false }
        }

        var origin = actual.size == size ? target.origin : Self.aligned(target, size: actual.size, in: bounds).origin
        if origin != actual.origin {
            try set(kAXPositionAttribute, AXValueCreate(.cgPoint, &origin))
            actual = try Self.readFrame(element)
        }
        // A position-only command must preserve a previously detected size constraint.
        if !resizable || actual.size != target.size {
            let result = (actual, !resizable)
            adjusted.withLock { $0 = result }
        }
        return actual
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
        // Leave room for the snapshot handoff before a synchronous round trip stalls the writer.
        let wait = final || pending >= 8
        _ = try events.send("core", "setd", object: property, data: value, wait: wait)
        pending = wait ? 0 : pending + 1
    }

    func drain() {
        // On interruption, let prior writes finish before sampling the new starting frame.
        if pending > 0 { _ = try? events.get(property) }
    }
}
