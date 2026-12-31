import AppKit
import ScreenCaptureKit

@MainActor
struct CaptureSource {
    let screen: NSScreen
    let image: CGImage
    let windows: [CGRect]
    private let display: SCDisplay?
    private let targets: [(window: SCWindow, crop: CGRect)]

    init(screen: NSScreen, image: CGImage, windows: [CGRect], targets: [(SCWindow, CGRect)] = [], display: SCDisplay? = nil) {
        self.screen = screen
        self.image = image
        self.windows = windows
        self.targets = targets
        self.display = display
    }

    static func requestAccess() -> Bool {
        if CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() { return true }
        let alert = NSAlert()
        alert.messageText = "需要屏幕录制权限"
        alert.informativeText = "请在系统设置中允许 Lumen 录制屏幕，才能截图或录屏。若系统提示重新打开，请重新启动 Lumen 后再试。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        return false
    }

    private static func shareableContent() async throws -> SCShareableContent {
        try Task.checkCancellation()
        // A permission check can take longer than a display refresh.
        let allowed = await Task.detached(priority: .userInitiated) { CGPreflightScreenCaptureAccess() }.value
        try Task.checkCancellation()
        guard allowed else {
            throw LumenError("请在「系统设置 → 隐私与安全性」中允许 Lumen 录制屏幕。")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        return content
    }

    // The launcher floats above ordinary windows, just like pins and capture controls.
    static func isTarget(_ id: CGWindowID, layer: Int) -> Bool {
        layer == 0 || NSApp.window(withWindowNumber: Int(id)) is SearchPanel
    }

    static func load() async throws -> [CaptureSource] {
        let content = try await shareableContent()
        let hidden = content.windows.filter {
            $0.owningApplication?.processID == getpid() && !isTarget($0.windowID, layer: $0.windowLayer)
        }
        let windows = orderedWindows(content.windows)
        let screens = NSScreen.screens
        let unavailable = LumenError("显示器已切换，请重新截图。")
        guard !screens.isEmpty else { throw unavailable }
        return try await withThrowingTaskGroup(of: (Int, CaptureSource).self) { group in
            for (i, screen) in screens.enumerated() {
                guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                      let display = content.displays.first(where: { $0.displayID == id }) else { throw unavailable }
                let filter = SCContentFilter(display: display, excludingWindows: hidden)
                group.addTask { @MainActor @Sendable in
                    let image = try await capture(filter)
                    let matches = windows.compactMap { window in
                        area(of: window.frame, on: display.frame).map { ($0.selection, (window, $0.crop)) }
                    }
                    return (i, CaptureSource(screen: screen, image: image, windows: matches.map(\.0),
                                             targets: matches.map(\.1), display: display))
                }
            }
            var sources: [Int: CaptureSource] = [:]
            for try await (i, source) in group { sources[i] = source }
            try Task.checkCancellation()
            return screens.indices.compactMap { sources[$0] }
        }
    }

    // WindowServer supplies the front-to-back order that ScreenCaptureKit doesn't guarantee.
    private static func orderedWindows(_ windows: [SCWindow]) -> [SCWindow] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        let items = list as? [[String: Any]] ?? []
        var byID: [CGWindowID: SCWindow] = [:]
        for window in windows where window.isOnScreen && isTarget(window.windowID, layer: window.windowLayer) {
            byID[window.windowID] = window
        }
        return items.compactMap {
            guard let id = $0[kCGWindowNumber as String] as? CGWindowID,
                  let alpha = $0[kCGWindowAlpha as String] as? CGFloat, alpha > 0 else { return nil }
            return byID[id]
        }
    }

    static func previewWindows() async -> [pid_t: [SCWindow]] {
        guard let content = try? await shareableContent() else { return [:] }
        var windows = [pid_t: [SCWindow]]()
        for window in orderedWindows(content.windows) where window.windowLayer == 0 {
            guard let pid = window.owningApplication?.processID, pid != getpid(),
                  window.frame.width >= 64, window.frame.height >= 40 else { continue }
            windows[pid, default: []].append(window)
        }
        return windows
    }

    static func preview(_ window: SCWindow, fitting size: CGSize) async -> CGImage? {
        try? await capture(SCContentFilter(desktopIndependentWindow: window), fitting: size)
    }

    static func area(of window: CGRect, on display: CGRect) -> (selection: CGRect, crop: CGRect)? {
        let visible = window.intersection(display)
        guard !visible.isEmpty else { return nil }
        // AppKit selections start at bottom left, CGImage crops at top left.
        let selection = CGRect(x: visible.minX - display.minX, y: display.maxY - visible.maxY,
                               width: visible.width, height: visible.height)
        return (selection, visible.offsetBy(dx: -window.minX, dy: -window.minY))
    }

    func application(at index: Int) -> SCRunningApplication? {
        targets.indices.contains(index) ? targets[index].window.owningApplication : nil
    }

    func recordingFilter(application pid: pid_t?) throws -> SCContentFilter {
        guard let display, CGDisplayIsActive(display.displayID) != 0,
              CGDisplayBounds(display.displayID) == display.frame else {
            throw LumenError("显示器已切换，请重新录屏。")
        }
        guard let pid else { return SCContentFilter(display: display, excludingWindows: []) }
        guard let app = targets.lazy.compactMap({ $0.window.owningApplication }).first(where: { $0.processID == pid }),
              NSRunningApplication(processIdentifier: pid)?.isTerminated == false else {
            throw LumenError("所选应用已退出，请重新选择。")
        }
        return SCContentFilter(display: display, including: [app], exceptingWindows: [])
    }

    func windowImage(at index: Int) async throws -> CGImage {
        let unavailable = LumenError("无法单独截取此窗口，请拖动框选需要的区域。")
        guard targets.indices.contains(index) else { throw unavailable }
        let (window, crop) = targets[index]
        guard let image = try? await Self.capture(SCContentFilter(desktopIndependentWindow: window)),
              let result = Self.cropped(image, to: crop, in: window.frame.size) else {
            try Task.checkCancellation()
            throw unavailable
        }
        return result
    }

    static func cropped(_ image: CGImage, to crop: CGRect, in size: CGSize) -> CGImage? {
        guard size.width > 0, size.height > 0 else { return nil }
        let pixels = crop.applying(CGAffineTransform(scaleX: CGFloat(image.width) / size.width,
                                                     y: CGFloat(image.height) / size.height))
        return image.cropping(to: pixels)
    }

    static func scrollRegion(_ rect: CGRect, in frame: CGRect, offset: CGPoint = .zero) -> CGRect? {
        guard !rect.isEmpty, frame.contains(rect) else { return nil }
        return CGRect(x: rect.minX - frame.minX + offset.x, y: frame.maxY - rect.maxY + offset.y,
                      width: rect.width, height: rect.height)
    }

    nonisolated static func currentFrame(of id: CGWindowID, pid: pid_t) -> CGRect? {
        let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
        guard let info = list?.first, info[kCGWindowIsOnscreen as String] as? Bool == true,
              info[kCGWindowOwnerPID as String] as? pid_t == pid,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    private static func isUnchanged(_ window: SCWindow) -> Bool {
        guard let pid = window.owningApplication?.processID,
              let frame = currentFrame(of: window.windowID, pid: pid) else { return false }
        // WindowServer may add or remove a one-point border as focus changes.
        return window.frame.insetBy(dx: -1, dy: -1).contains(frame) && frame.insetBy(dx: -1, dy: -1).contains(window.frame)
    }

    func scrollReader(in rect: CGRect, windowIndex: Int?) async throws -> @MainActor () async throws -> CGImage {
        let invalid = LumenError("长截图选区已不可用，请重新选择。")
        let moved = LumenError("目标窗口已移动、隐藏或关闭，已停止长截图。")
        let screenRect = CGRect(origin: .zero, size: screen.frame.size)
        guard let region = Self.scrollRegion(rect, in: screenRect) else { throw invalid }
        let filter: SCContentFilter
        let windowCrop: CGRect?
        if let i = windowIndex {
            guard targets.indices.contains(i), windows.indices.contains(i),
                  let crop = Self.scrollRegion(rect, in: windows[i], offset: targets[i].crop.origin) else { throw invalid }
            filter = SCContentFilter(desktopIndependentWindow: targets[i].window)
            windowCrop = crop
        } else {
            let content = try await Self.shareableContent()
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == id }),
                  let app = content.applications.first(where: { $0.processID == getpid() }) else { throw invalid }
            // Exclude even HUD windows that appear after the filter was created.
            let visible = content.windows.filter {
                $0.owningApplication?.processID == getpid() && Self.isTarget($0.windowID, layer: $0.windowLayer)
            }
            filter = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: visible)
            windowCrop = nil
        }

        let center = CGPoint(x: rect.midX, y: rect.midY)
        let index = windowIndex ?? windows.firstIndex { $0.contains(center) }
        let anchor: SCWindow?
        if let index, windows[index].contains(rect), targets.indices.contains(index) {
            anchor = targets[index].window
        } else { anchor = nil }
        return {
            try Task.checkCancellation()
            if let anchor, !Self.isUnchanged(anchor) { throw moved }
            let image = try await Self.capture(filter, region: windowCrop == nil ? region : nil)
            if let anchor, !Self.isUnchanged(anchor) { throw moved }
            // Desktop-independent window filters can ignore sourceRect.
            guard let windowCrop else { return image }
            guard let anchor, let result = Self.cropped(image, to: windowCrop, in: anchor.frame.size) else { throw invalid }
            return result
        }
    }

    private static func capture(_ filter: SCContentFilter, region: CGRect? = nil, fitting limit: CGSize? = nil) async throws -> CGImage {
        try Task.checkCancellation()
        let config = SCStreamConfiguration()
        if let region { config.sourceRect = region }
        var scale = CGFloat(filter.pointPixelScale)
        let size = region?.size ?? filter.contentRect.size
        if let limit {
            scale = min(scale, limit.width / size.width, limit.height / size.height)
        }
        guard let width = Int(exactly: (size.width * scale).rounded()), width > 0,
              let height = Int(exactly: (size.height * scale).rounded()), height > 0 else {
            throw LumenError("截图区域已不可用，请重新选择。")
        }
        config.width = width
        config.height = height
        if limit == nil { config.captureResolution = .best }
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        return image
    }
}
