import AppKit

final class CaptureDocumentEditor: NSView {
    private let image: CGImage
    private let usable: CGRect
    private let backButton = CaptureButton(frame: .zero)
    private let pin = CaptureButton(frame: .zero)
    private let rotate = CaptureButton(frame: .zero)
    private let enhance = CaptureButton(frame: .zero)
    private let loupe = CaptureLoupe()
    private var work: Task<Void, Never>?
    private var active = 0
    private var dragging = false
    private var turns = 0
    private var hint = "正在查找纸张边缘…"
    private(set) var corners = CaptureDocument.fullPage
    private(set) var preview: CGImage?
    var reselect: () -> Void = {}

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    init(image: CGImage, frame: CGRect, usable: CGRect) {
        self.image = image
        self.usable = usable
        super.init(frame: frame)
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityRole(.group)
        setAccessibilityLabel("文档矫正，Tab 切换角点，方向键微调，E 切换文字增强，回车置顶识字，Esc 取消")
        func add(_ button: CaptureButton, _ title: String, _ action: Selector, _ primary: Bool = false) {
            button.title = title
            button.font = .systemFont(ofSize: 13, weight: primary ? .semibold : .medium)
            button.primary = primary
            button.secondary = !primary
            button.refusesFirstResponder = true
            button.target = self
            button.action = action
            addSubview(button)
            button.refresh()
        }
        add(backButton, "重新框选", #selector(back))
        add(enhance, "文字增强  E", #selector(toggleEnhancement))
        enhance.toolTip = "增强黑白文字对比度，关闭后保留原色"
        enhance.selected = false
        enhance.isEnabled = false
        add(rotate, "顺时针旋转  R", #selector(rotatePage))
        add(pin, "置顶识字  ↵", #selector(finish), true)
        pin.toolTip = "置顶后覆盖清晰文字，按空格对照矫正原图"
        rotate.isEnabled = false
        pin.isEnabled = false
        loupe.isHidden = true
        addSubview(loupe)
        layoutControls()
    }

    override func layout() {
        super.layout()
        layoutControls()
    }

    private func layoutControls() {
        let margin: CGFloat = 28
        let y: CGFloat = 20
        backButton.frame = CGRect(x: margin, y: y, width: 88, height: 34)
        pin.frame = CGRect(x: usable.maxX - margin - 122, y: y, width: 122, height: 34)
        rotate.frame = CGRect(x: pin.frame.minX - 10 - 112, y: y, width: 112, height: 34)
        enhance.frame = CGRect(x: rotate.frame.minX - 10 - 106, y: y, width: 106, height: 34)
    }

    required init?(coder: NSCoder) { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { work?.cancel() }
        super.viewWillMove(toWindow: newWindow)
    }

    func detect() {
        work = Task { [weak self, image] in
            let points = try? await CaptureDocument.detect(image)
            guard let self, !Task.isCancelled else { return }
            corners = points ?? CaptureDocument.fullPage
            hint = points == nil ? "未找到完整纸张，请拖动四角对齐文档" : "已定位纸张，拖动四角可调整范围"
            render()
        }
    }

    private func render() {
        work?.cancel()
        pin.isEnabled = false
        enhance.isEnabled = true
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
        work = Task { [weak self, image, corners, turns, enhanced = enhance.selected] in
            do {
                let result = try await CaptureDocument.correct(image, corners: corners, turns: turns, enhance: enhanced)
                guard let self, !Task.isCancelled else { return }
                preview = result
                pin.isEnabled = true
                rotate.isEnabled = true
                needsDisplay = true
            } catch {
                guard let self, !Task.isCancelled else { return }
                preview = nil
                hint = error.localizedDescription
                needsDisplay = true
            }
        }
    }

    @objc private func back() {
        work?.cancel()
        reselect()
    }

    @objc private func toggleEnhancement() {
        guard !dragging, enhance.isEnabled else { return }
        enhance.selected.toggle()
        enhance.refresh()
        render()
    }

    @objc private func rotatePage() {
        guard !dragging, rotate.isEnabled else { return }
        turns = (turns + 1) % 4
        render()
    }

    @objc private func finish() {
        guard pin.isEnabled, let preview, let screen = window?.screen else { return }
        let area = screen.visibleFrame
        let rect = fit(preview, in: area.insetBy(dx: area.width * 0.05, dy: area.height * 0.05), maxScale: 1)
        ScreenshotController.shared.finish(.document, image: preview, frame: rect)
    }

    private func panel(_ right: Bool) -> CGRect {
        let width = usable.width / 2 - 36
        return CGRect(x: right ? usable.midX + 8 : 28, y: 80, width: width, height: usable.height - 156)
    }

    private func fit(_ bitmap: CGImage, in rect: CGRect, maxScale: CGFloat = .greatestFiniteMagnitude) -> CGRect {
        let w = CGFloat(bitmap.width), h = CGFloat(bitmap.height)
        let scale = min(rect.width / w, rect.height / h, maxScale)
        return CGRect(x: rect.midX - w * scale / 2, y: rect.midY - h * scale / 2, width: w * scale, height: h * scale)
    }

    private func imageArea(_ right: Bool) -> CGRect {
        var area = panel(right).insetBy(dx: 24, dy: 24)
        area.size.height -= 32
        return area
    }

    var sourceRect: CGRect { fit(image, in: imageArea(false)) }

    private func point(_ corner: CGPoint) -> CGPoint {
        let rect = sourceRect
        return CGPoint(x: rect.minX + corner.x * rect.width, y: rect.minY + corner.y * rect.height)
    }

    override func resetCursorRects() {
        for corner in corners {
            let p = point(corner)
            addCursorRect(CGRect(x: p.x - 15, y: p.y - 15, width: 30, height: 30), cursor: .openHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let index = corners.firstIndex(where: {
            let q = point($0)
            return hypot(q.x - p.x, q.y - p.y) <= 16
        }) else { return }
        work?.cancel()
        if preview == nil { hint = "拖动四角对齐纸张，检查右侧预览" }
        active = index
        dragging = true
        pin.isEnabled = false
        NSCursor.closedHand.set()
        needsDisplay = true
    }

    private func move(to corner: CGPoint) {
        var points = corners
        points[active] = CGPoint(x: max(0, min(1, corner.x)), y: max(0, min(1, corner.y)))
        guard CaptureDocument.valid(points) else { return }
        corners = points
        hint = "拖动四角对齐纸张，检查右侧预览"
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        let p = convert(event.locationInWindow, from: nil), rect = sourceRect
        move(to: CGPoint(x: (p.x - rect.minX) / rect.width, y: (p.y - rect.minY) / rect.height))
        let tip = point(corners[active])
        if let pixel = CapturePixel(image: image, at: tip, in: rect) {
            loupe.show(pixel, at: tip, in: usable, magnified: true, color: nil)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        dragging = false
        loupe.isHidden = true
        NSCursor.openHand.set()
        render()
    }

    override func rightMouseDown(with event: NSEvent) { back() }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { ScreenshotController.shared.cancel(); return }
        guard !dragging else { return }
        switch event.keyCode {
        case 36, 76: finish()
        case 48:
            active = (active + (event.modifierFlags.contains(.shift) ? 3 : 1)) % 4
            needsDisplay = true
        case 123...126:
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let dx = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
            let dy = event.keyCode == 125 ? -step : event.keyCode == 126 ? step : 0
            let p = corners[active]
            move(to: CGPoint(x: p.x + dx / CGFloat(image.width), y: p.y + dy / CGFloat(image.height)))
            render()
        default:
            guard !event.isARepeat else { return }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r": rotatePage()
            case "e": toggleEnhancement()
            default: break
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        CaptureChrome.background.setFill()
        bounds.fill()

        // Luminous header top wash matching LumenStyle.headerLight.
        if let wash = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                 colors: [LumenStyle.blue.withAlphaComponent(0.11).cgColor,
                                          CaptureChrome.sky.withAlphaComponent(0.035).cgColor,
                                          NSColor.clear.cgColor] as CFArray,
                                 locations: [0, 0.45, 1]) {
            context.drawLinearGradient(wash,
                                       start: CGPoint(x: bounds.minX, y: usable.maxY),
                                       end: CGPoint(x: bounds.maxX, y: usable.maxY - 96), options: [])
        }

        // Subtle footer hairline divider.
        NSColor.white.withAlphaComponent(0.10).setFill()
        CGRect(x: 0, y: 68, width: bounds.width, height: 0.7).fill()

        func label(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat = 13, secondary: Bool = false, trailing: Bool = false) {
            let title = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: secondary ? .regular : .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(secondary ? 0.72 : 0.98)
            ])
            title.draw(at: CGPoint(x: x - (trailing ? title.size().width : 0), y: y - title.size().height / 2))
        }
        label("文档矫正", x: 28, y: usable.maxY - 38, size: 20)
        label(hint, x: 126, y: usable.maxY - 38, secondary: true)

        let escCancelText = NSAttributedString(string: "取消", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.72)
        ])
        let cancelWidth = ceil(escCancelText.size().width)
        let escX = usable.maxX - 28 - cancelWidth - 36
        _ = CaptureChrome.drawKeycapPill("Esc", at: CGPoint(x: escX, y: usable.maxY - 46.5))
        escCancelText.draw(at: CGPoint(x: usable.maxX - 28 - cancelWidth, y: usable.maxY - 38 - escCancelText.size().height / 2))

        if usable.width >= 760 {
            var hx: CGFloat = 132
            let hy: CGFloat = 28.5
            hx += CaptureChrome.drawKeycapPill("Tab", at: CGPoint(x: hx, y: hy)) + 6
            let t1 = NSAttributedString(string: "切换角点", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.72)
            ])
            t1.draw(at: CGPoint(x: hx, y: 37 - t1.size().height / 2))
            hx += ceil(t1.size().width) + 14
            hx += CaptureChrome.drawKeycapPill("↑↓←→", at: CGPoint(x: hx, y: hy)) + 6
            let t2 = NSAttributedString(string: "微调", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.72)
            ])
            t2.draw(at: CGPoint(x: hx, y: 37 - t2.size().height / 2))
        }

        for right in [false, true] {
            let rect = panel(right)
            let cardPath = CaptureChrome.continuousPath(in: rect, radius: 16)
            context.saveGState()
            context.addPath(cardPath)
            context.clip()
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [CaptureChrome.surface.cgColor,
                                              CaptureChrome.surface.withAlphaComponent(0.72).cgColor] as CFArray,
                                     locations: [0, 1]) {
                context.drawLinearGradient(grad,
                                           start: CGPoint(x: rect.minX, y: rect.maxY),
                                           end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
            }
            context.restoreGState()
            context.saveGState()
            context.addPath(CaptureChrome.continuousPath(in: rect.insetBy(dx: 0.4, dy: 0.4), radius: 15.6))
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
            context.setLineWidth(0.8)
            context.strokePath()
            context.restoreGState()

            let title = enhance.selected ? "文字增强" : "原色矫正"
            label(right ? title : "原图", x: rect.minX + 20, y: rect.maxY - 25, size: 14)
            guard let bitmap = right ? preview : image else {
                if right {
                    let placeholder = NSAttributedString(string: "正在生成矫正预览…", attributes: [
                        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                        .foregroundColor: NSColor.white.withAlphaComponent(0.55)
                    ])
                    let ps = placeholder.size()
                    placeholder.draw(at: CGPoint(x: rect.midX - ps.width / 2, y: rect.midY - ps.height / 2))
                }
                continue
            }
            let size = "\(bitmap.width) × \(bitmap.height) px"
            label(size, x: rect.maxX - 20, y: rect.maxY - 25, size: 12, secondary: true, trailing: true)
            let target = fit(bitmap, in: imageArea(right))
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -4), blur: 14,
                              color: NSColor.black.withAlphaComponent(0.40).cgColor)
            context.setFillColor(NSColor.black.cgColor)
            context.fill(target)
            context.restoreGState()
            context.interpolationQuality = .high
            context.draw(bitmap, in: target)
        }

        let points = corners.map(point)
        context.saveGState()
        context.addRect(sourceRect)
        context.addLines(between: points)
        context.closePath()
        context.setFillColor(NSColor.black.withAlphaComponent(0.50).cgColor)
        context.fillPath(using: .evenOdd)

        // Show subtle rule-of-thirds perspective guides while adjusting corners.
        if dragging && points.count == 4 {
            func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
                CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
            context.setLineWidth(0.75)
            for t in [CGFloat(1) / 3, CGFloat(2) / 3] {
                context.move(to: lerp(points[0], points[1], t))
                context.addLine(to: lerp(points[3], points[2], t))
                context.move(to: lerp(points[0], points[3], t))
                context.addLine(to: lerp(points[1], points[2], t))
            }
            context.strokePath()
        }

        // Dual-contrast quadrilateral outline.
        context.addLines(between: points)
        context.closePath()
        context.setLineWidth(3.2)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        context.strokePath()
        context.addLines(between: points)
        context.closePath()
        context.setLineWidth(1.8)
        context.setStrokeColor(LumenStyle.blue.cgColor)
        context.strokePath()

        for (i, p) in points.enumerated() {
            CaptureChrome.drawHandle(
                at: p,
                radius: i == active ? 7.5 : 6.5,
                ringColor: i == active ? CaptureChrome.sky : LumenStyle.blue,
                ringWidth: i == active ? 2.2 : 1.7,
                hollow: true
            )
        }
        context.restoreGState()
    }
}
