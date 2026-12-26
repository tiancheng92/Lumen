import AppKit

@MainActor
final class CaptureScroll: NSPanel {
    private let source: CaptureSource
    private let rect: CGRect
    private let windowIndex: Int?
    private let border: NSPanel
    private let preview = NSImageView()
    private let dimensions = NSTextField(labelWithString: "")
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let done = CaptureButton(frame: .zero)
    private let restart = CaptureButton(frame: .zero)
    private var stitch = CaptureStitch()
    private var sampling: Task<Void, Never>?
    private var finishing = false
    private var paused = false

    override var canBecomeKey: Bool { true }

    init(source: CaptureSource, rect: CGRect, windowIndex: Int?) {
        self.source = source
        self.rect = rect
        self.windowIndex = windowIndex
        let area = rect.offsetBy(dx: source.screen.frame.minX, dy: source.screen.frame.minY)
        let limits = source.screen.visibleFrame.insetBy(dx: 12, dy: 12)
        border = NSPanel(contentRect: area.insetBy(dx: -2, dy: -2), styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        super.init(contentRect: Self.placement(for: area, in: limits), styleMask: .borderless,
                   backing: .buffered, defer: false)
        title = "Lumen 长截图"
        for panel in [border, self] {
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.contentView?.wantsLayer = true
        }
        border.ignoresMouseEvents = true
        border.hasShadow = false
        border.contentView?.layer?.borderColor = LumenStyle.blue.cgColor
        border.contentView?.layer?.borderWidth = 2
        border.setFrame(area.insetBy(dx: -2, dy: -2), display: false)
        isMovableByWindowBackground = true
        hasShadow = false
        appearance = NSAppearance(named: .darkAqua)
        let host = CaptureGlassView(cornerRadius: 16, surfaceAlpha: 0.84)
        host.frame = CGRect(origin: .zero, size: frame.size)
        contentView = host
        let h = frame.height
        let title = NSTextField(labelWithString: "长截图")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .white
        title.frame = CGRect(x: 14, y: h - 34, width: 64, height: 22)
        dimensions.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        dimensions.textColor = NSColor.white.withAlphaComponent(0.72)
        dimensions.alignment = .right
        dimensions.frame = CGRect(x: 78, y: h - 33, width: 132, height: 18)
        preview.frame = CGRect(x: 14, y: 100, width: 196, height: h - 144)
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.wantsLayer = true
        preview.layer?.backgroundColor = CaptureChrome.background.cgColor
        preview.layer?.cornerRadius = 9
        preview.layer?.cornerCurve = .continuous
        preview.layer?.borderWidth = 0.7
        preview.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        preview.layer?.masksToBounds = true
        preview.setAccessibilityLabel("拼接预览")
        hint.frame = CGRect(x: 14, y: 53, width: 196, height: 38)
        hint.font = .systemFont(ofSize: 12)
        for view in [title, dimensions, preview, hint] { host.addSubview(view) }
        func add(_ button: CaptureButton, _ title: String, _ action: Selector, _ key: String, _ x: Int, _ width: Int) {
            button.title = title
            button.target = self
            button.action = action
            button.font = .systemFont(ofSize: 13, weight: button === done ? .semibold : .medium)
            button.primary = button === done
            button.secondary = button !== done
            button.keyEquivalent = key
            button.frame = NSRect(x: x, y: 14, width: width, height: 30)
            host.addSubview(button)
            button.refresh()
        }
        add(CaptureButton(frame: .zero), "返回", #selector(back), "\u{1b}", 14, 56)
        add(restart, "重截", #selector(begin), "", 76, 56)
        restart.toolTip = "清除已拼接的内容，从当前画面重新开始"
        add(done, "完成", #selector(finish), "\r", 138, 72)
    }

    static func placement(for region: CGRect, in bounds: CGRect) -> CGRect {
        let width: CGFloat = 224, height = min(372, bounds.height)
        let right = region.maxX + 14, left = region.minX - 14 - width
        let x = right + width <= bounds.maxX ? right : left >= bounds.minX ? left : bounds.maxX - width
        let y = min(bounds.maxY - height, max(bounds.minY, region.midY - height / 2))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    @objc func begin() {
        sampling?.cancel()
        stitch = CaptureStitch()
        dimensions.stringValue = ""
        preview.image = nil
        border.contentView?.layer?.borderColor = LumenStyle.blue.cgColor
        hint.textColor = NSColor.white.withAlphaComponent(0.72)
        hint.stringValue = "正在准备选区…"
        done.title = "完成"
        done.isEnabled = false
        restart.isEnabled = false
        finishing = false
        paused = false
        border.orderFrontRegardless()
        makeKeyAndOrderFront(nil)
        sampling = Task { [stitch] in
            do {
                let read = try await source.scrollReader(in: rect, windowIndex: windowIndex)
                while !Task.isCancelled {
                    // Take one last frame after Return, even if the previous read was still in flight.
                    let last = finishing
                    let frame = try await read()
                    try Task.checkCancellation()
                    let update = try await stitch.append(frame)
                    try Task.checkCancellation()
                    if last && update.state != .unmatched { break }
                    if last { finishing = false }
                    if !finishing { show(update) }
                    if update.state == .limit { break }
                    if !finishing { try await Task.sleep(for: .milliseconds(55)) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                if preview.image == nil {
                    ScreenshotController.shared.endScroll(nil, error: error.localizedDescription)
                    return
                }
                finishing = false
                warn("采集已暂停，可保留已截内容或重截。")
            }
            guard !Task.isCancelled else { return }
            sampling = nil
            if finishing { compose() }
        }
    }

    private func show(_ update: CaptureStitch.Update) {
        switch update.state {
        case .first, .advanced, .unchanged:
            if update.state == .unchanged && !paused { return }
            paused = false
            border.contentView?.layer?.borderColor = LumenStyle.blue.cgColor
            if let image = update.thumbnail { preview.image = NSImage(cgImage: image, size: .zero) }
            dimensions.stringValue = "\(update.width) × \(update.height) px"
            hint.stringValue = "在蓝框内缓慢向下滚动\n按回车完成，Esc 返回选区"
            hint.textColor = NSColor.white.withAlphaComponent(0.72)
            restart.isEnabled = true
            done.isEnabled = true
            done.title = "完成"
        case .limit: warn("已到图片大小上限，可保留已截内容。")
        case .unmatched: warn("未接上，请向上回滚少许，接上后再缓慢下滚。")
        }
    }

    private func warn(_ text: String) {
        paused = true
        border.contentView?.layer?.borderColor = CaptureChrome.amber.cgColor
        hint.stringValue = text
        hint.textColor = CaptureChrome.amber
        done.title = "保留已有"
        done.isEnabled = true
        restart.isEnabled = true
    }

    @objc private func finish() {
        guard done.isEnabled, !finishing else { return }
        finishing = true
        done.isEnabled = false
        restart.isEnabled = false
        hint.stringValue = "正在生成长图…"
        if sampling == nil || paused { compose() }
    }

    private func compose() {
        sampling?.cancel()
        sampling = Task { [stitch] in
            do {
                let image = try await stitch.render()
                try Task.checkCancellation()
                ScreenshotController.shared.endScroll(image)
            } catch {
                guard !Task.isCancelled else { return }
                warn("生成失败，请重试或返回选区。")
                finishing = false
            }
        }
    }

    @objc private func back() { ScreenshotController.shared.endScroll(nil) }

    func stop() {
        sampling?.cancel()
        sampling = nil
        border.orderOut(nil)
        orderOut(nil)
    }
}
