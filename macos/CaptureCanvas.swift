import AppKit
import ScreenCaptureKit

enum CaptureHandle: CaseIterable {
    case nw, ne, sw, se, left, right, top, bottom

    func point(in r: CGRect) -> CGPoint {
        switch self {
        case .nw: CGPoint(x: r.minX, y: r.maxY)
        case .ne: CGPoint(x: r.maxX, y: r.maxY)
        case .sw: CGPoint(x: r.minX, y: r.minY)
        case .se: CGPoint(x: r.maxX, y: r.minY)
        case .left: CGPoint(x: r.minX, y: r.midY)
        case .right: CGPoint(x: r.maxX, y: r.midY)
        case .top: CGPoint(x: r.midX, y: r.maxY)
        case .bottom: CGPoint(x: r.midX, y: r.minY)
        }
    }

    static func hit(_ point: CGPoint, in r: CGRect) -> Self? {
        guard r.insetBy(dx: -6, dy: -6).contains(point) else { return nil }
        let x = min(5, r.width / 4), y = min(5, r.height / 4)
        let left = point.x <= r.minX + x, right = point.x >= r.maxX - x
        if point.y >= r.maxY - y { return left ? .nw : right ? .ne : .top }
        if point.y <= r.minY + y { return left ? .sw : right ? .se : .bottom }
        return left ? .left : right ? .right : nil
    }

    func resize(_ r: CGRect, dx: CGFloat, dy: CGFloat, in limits: CGRect) -> CGRect {
        var x = r.minX, y = r.minY, right = r.maxX, top = r.maxY
        let w = min(r.width, 2), h = min(r.height, 2)
        switch self {
        case .nw, .sw, .left: x = min(right - w, max(limits.minX, x + dx))
        case .ne, .se, .right: right = max(x + w, min(limits.maxX, right + dx))
        default: break
        }
        switch self {
        case .nw, .ne, .top: top = max(y + h, min(limits.maxY, top + dy))
        case .sw, .se, .bottom: y = min(top - h, max(limits.minY, y + dy))
        default: break
        }
        return CGRect(x: x, y: y, width: right - x, height: top - y)
    }

    static func move(_ r: CGRect, dx: CGFloat, dy: CGFloat, in limits: CGRect) -> CGRect {
        r.offsetBy(dx: min(limits.maxX - r.maxX, max(limits.minX - r.minX, dx)),
                   dy: min(limits.maxY - r.maxY, max(limits.minY - r.minY, dy)))
    }
}

final class CaptureCanvas: NSView, NSTextFieldDelegate {
    private let source: CaptureSource
    let mode: CaptureMode
    private var recordingApp: SCRunningApplication?
    private(set) var selectingRegion = false
    var recordingAudio: RecordingAudio { session.recordingAudio }
    var recordingKeys: Bool { session.recordingKeys }
    private var hasToolbar: Bool { mode == .screenshot || mode == .recording }
    private var canPickWindow: Bool { hasToolbar && !selectingRegion }
    var recordingTarget: ScreenRecording.Target? {
        guard mode == .recording, let selection else { return nil }
        if let recordingApp { return .application(recordingApp.processID) }
        return selection == bounds ? .display : .region(selection)
    }
    private let session = ScreenshotController.shared
    private var image: CGImage
    private var extent: CGRect
    private var hover: Int?
    private var windowIndex: Int?
    private(set) var isLongImage = false
    private var loading: Task<Void, Never>?
    private var message: String?
    private var input: NSTextField?
    private var notes: CaptureNotes?
    private var noteOffset: CGFloat = 0
    private var revealUnderNotes = false
    private var editingText = false
    private var textPoint = CGPoint.zero
    private var space = false
    private var anchor = CGPoint.zero
    private enum Drag { case create, move(CGRect), resize(CGRect, CaptureHandle), mark }
    private var drag: Drag?
    private(set) var tool = CaptureTool.select
    private(set) var selection: CGRect?
    private(set) var marks: CaptureMarks
    private lazy var toolbar = CaptureToolbar(canvas: self)
    private let loupe = CaptureLoupe()
    private var scale: CGFloat { CGFloat(image.width) / extent.width }
    private var crop: CGRect? { selection?.offsetBy(dx: -extent.minX, dy: -extent.minY) }
    private var localMouse: CGPoint { convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil) }
    var usable: CGRect {
        CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - source.screen.safeAreaInsets.top)
    }
    private var viewport: CGRect {
        let bottom = max(112, toolbar.expandedHeight + 18)
        return CGRect(x: 12, y: bottom, width: usable.width - 24, height: max(1, usable.height - bottom - 58))
    }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(source: CaptureSource, mode: CaptureMode = .screenshot) {
        self.source = source
        self.mode = mode
        image = source.image
        extent = CGRect(origin: .zero, size: source.screen.frame.size)
        marks = CaptureMarks(image: source.image, size: extent.size)
        super.init(frame: extent)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        switch mode {
        case .translation:
            setAccessibilityLabel("画框翻译，拖动框选，松开翻译，Esc 取消")
        case .ocr:
            setAccessibilityLabel("OCR 文字识别，拖动框选，松开后将图片固定在原处，可选取图中文字，Esc 取消")
        case .document:
            setAccessibilityLabel("文档矫正，框选文档并留出四角，松开后预览，Esc 取消")
        case .recording:
            setAccessibilityLabel("录屏，点按窗口选择应用，拖动框选区域，F 全屏，回车开始，Esc 取消")
            addSubview(toolbar)
            toolbar.place(by: bounds)
        case .screenshot:
            setAccessibilityLabel("截图，拖动框选，点按窗口，右键取色，F 全屏，Esc 取消")
            toolbar.isHidden = true
            addSubview(toolbar)
            loadStyle()
        }
        loupe.isHidden = true
        addSubview(loupe)
    }

    required init?(coder: NSCoder) { nil }

    private func loadStyle() {
        guard mode == .screenshot, let store = session.store else { return }
        if let raw = try? store.get("capture_color"), let i = Int(raw), CaptureToolbar.colors.indices.contains(i) {
            marks.color = CaptureToolbar.colors[i]
        }
        if let raw = try? store.get("capture_width"), let width = Int(raw), CaptureToolbar.widths.contains(width) {
            marks.width = CGFloat(width)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { loading?.cancel() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }

    override func mouseExited(with event: NSEvent) {
        guard drag == nil else { return }
        hover = nil
        revealUnderNotes = false
        loupe.isHidden = true
        needsDisplay = true
    }

    func notice(_ text: String) {
        message = text
        needsDisplay = true
    }

    func updateHover() {
        let p = localMouse
        if canPickWindow && session.editor == nil && bounds.contains(p) {
            hover = source.windows.firstIndex { $0.contains(p) }
            showLoupe(at: p, magnified: true)
        } else {
            hover = nil
            loupe.isHidden = true
        }
        if mode == .recording { refresh() }
        needsDisplay = true
    }

    private func pixel(at point: CGPoint) -> CapturePixel? {
        guard loading == nil, input == nil,
              !hasToolbar || toolbar.isHidden || !toolbar.covers(point) else { return nil }
        if isLongImage && !viewport.contains(point) { return nil }
        if let pixel = CapturePixel(image: image, at: point, in: extent) { return pixel }
        // A single-window capture leaves the rest of the frozen desktop visible.
        guard windowIndex != nil else { return nil }
        return CapturePixel(image: source.image, at: point, in: bounds)
    }

    private func showLoupe(at point: CGPoint, magnified: Bool) {
        guard let sample = pixel(at: point) else { loupe.isHidden = true; return }
        loupe.show(sample, at: point, in: usable, magnified: magnified,
                   color: mode == .screenshot ? sample.color : nil)
    }

    private func toImage(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - extent.minX, y: point.y - extent.minY)
    }

    private func snap(_ point: CGPoint) -> CGPoint {
        let scale = mode == .recording ? 1 : self.scale
        let x = (point.x * scale).rounded() / scale, y = (point.y * scale).rounded() / scale
        return CGPoint(x: max(extent.minX, min(extent.maxX, x)), y: max(extent.minY, min(extent.maxY, y)))
    }

    private func refresh(reset: Bool = false) {
        needsDisplay = true
        loupe.isHidden = true
        if mode == .recording {
            toolbar.isHidden = drag != nil || (session.editor != nil && session.editor !== self)
            if !toolbar.isHidden { toolbar.place(by: selection ?? bounds, reset: reset) }
            return
        }
        guard mode == .screenshot else { return }
        toolbar.isHidden = selection == nil || drag != nil || loading != nil
        if let selection, !toolbar.isHidden { toolbar.place(by: selection, reset: reset) }
        if drag == nil, window != nil { showLoupe(at: localMouse, magnified: session.editor == nil) }
        revealUnderNotes = false
        notes = crop.flatMap { marks.notes(in: $0) }
        if let notes, let frame = noteFrame {
            noteOffset = min(noteOffset, notes.height - frame.height)
        } else { noteOffset = 0 }
    }

    private var noteFrame: CGRect? {
        guard let notes, let selection else { return nil }
        var limits = isLongImage ? viewport : usable.insetBy(dx: 10, dy: 10)
        let x = min(selection.maxX + 10, usable.maxX - 10 - notes.width)
        let bar = toolbar.frame.insetBy(dx: 0, dy: -8)
        if !toolbar.isHidden, bar.minX < x + notes.width, bar.maxX > x, bar.intersects(limits) {
            let above = limits.maxY - bar.maxY, below = bar.minY - limits.minY
            if above >= notes.height && bar.maxY <= selection.maxY || below < notes.height && above > below {
                limits.origin.y = bar.maxY
                limits.size.height = above
            } else {
                limits.size.height = below
            }
        }
        let height = min(notes.height, limits.height)
        let y = min(max(limits.minY, selection.maxY - height), limits.maxY - height)
        return CGRect(x: x, y: y, width: notes.width, height: height)
    }

    private func choose(_ rect: CGRect) {
        selection = rect
        session.select(self)
        window?.makeKey()
        window?.makeFirstResponder(self)
        refresh(reset: true)
    }

    func showRecordingApps(from sender: NSButton) {
        let menu = NSMenu()
        var seen = Set<pid_t>()
        for i in source.windows.indices {
            guard let app = source.application(at: i), seen.insert(app.processID).inserted else { continue }
            let item = menu.addItem(withTitle: app.applicationName, action: #selector(chooseRecordingApp), keyEquivalent: "")
            item.target = self
            item.tag = i
            if app.processID == recordingApp?.processID { item.state = .on }
        }
        guard !menu.items.isEmpty else { notice("此屏幕上没有可录制的应用窗口"); return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
    }

    @objc private func chooseRecordingApp(_ item: NSMenuItem) { selectApp(at: item.tag) }

    private func selectApp(at index: Int) {
        guard let app = source.application(at: index) else { notice("无法识别此窗口所属的应用"); return }
        message = nil
        selectingRegion = false
        recordingApp = app
        choose(source.windows[index])
    }

    private func confirmRecording() {
        guard session.editor === self, let target = recordingTarget, drag == nil else { return }
        if case .region(let rect) = target, ScreenRecording.alignedRegion(rect) == nil {
            notice("录屏区域太小，请将宽高都调到至少 \(Int(ScreenRecording.minimumSide)) 点")
            return
        }
        session.cancel()
        session.startRecording(source, target, recordingAudio, recordingKeys)
    }

    private func captureWindow(_ i: Int) {
        let rect = source.windows[i]
        session.select(self)
        selection = rect
        notice("正在截取窗口…")
        loading = Task { [weak self, source] in
            do {
                let bitmap = try await source.windowImage(at: i)
                guard let self, !Task.isCancelled else { return }
                loading = nil
                message = nil
                windowIndex = i
                image = bitmap
                extent = rect
                marks = CaptureMarks(image: bitmap, size: rect.size)
                loadStyle()
                choose(rect)
            } catch {
                guard let self, !Task.isCancelled else { return }
                resetSelection()
                notice("无法单独截取此窗口，请拖动框选")
            }
        }
    }

    @objc func resetSelection() {
        loading?.cancel()
        loading = nil
        finishText(discard: true)
        message = nil
        selection = nil
        recordingApp = nil
        selectingRegion = false
        tool = .select
        drag = nil
        if isLongImage {
            marks.deselect()
            choose(extent)
            return
        }
        windowIndex = nil
        extent = bounds
        image = source.image
        marks = CaptureMarks(image: image, size: bounds.size)
        loadStyle()
        session.select(nil)
        refresh()
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if session.editor == nil {
            if window?.isKeyWindow == false { window?.makeKey() }
            let i = canPickWindow ? source.windows.firstIndex { $0.contains(p) } : nil
            if hover != i { hover = i; needsDisplay = true }
            NSCursor.crosshair.set()
        }
        showLoupe(at: p, magnified: session.editor == nil)
        if hasToolbar, recordingApp == nil, let selection, !toolbar.covers(p) {
            // At the screen edge a preview can overlap the crop. Let the pointer reach the image underneath.
            let reveal = input == nil && noteFrame?.intersection(selection).contains(p) == true
            if reveal != revealUnderNotes { revealUnderNotes = reveal; needsDisplay = true }
            switch CaptureHandle.hit(p, in: selection) {
            case .top, .bottom: NSCursor.resizeUpDown.set()
            case .left, .right: NSCursor.resizeLeftRight.set()
            case .some: NSCursor.crosshair.set()
            case nil:
                if !selection.contains(p) { NSCursor.arrow.set() }
                else if space || tool == .select { NSCursor.openHand.set() }
                else if tool == .text { NSCursor.iBeam.set() }
                else { NSCursor.crosshair.set() }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard loading == nil else { return }
        if let other = session.editor, other !== self {
            other.window?.makeKey()
            other.notice(mode == .screenshot ? "右键选择「重新选区」，或按 Esc 取消" : "右键重新选区，或按 Esc 取消")
            return
        }
        message = nil
        finishText()
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if isLongImage && !viewport.insetBy(dx: -6, dy: -6).contains(p) { return }
        if mode == .recording, let selection {
            if event.clickCount == 2, selection.contains(p) { confirmRecording(); return }
            if recordingApp != nil || !selection.insetBy(dx: -6, dy: -6).contains(p) { resetSelection() }
        }
        anchor = snap(p)
        if let selection {
            if let handle = CaptureHandle.hit(p, in: selection) {
                drag = .resize(selection, handle)
            } else if selection.contains(p) {
                if space { drag = .move(selection) }
                else if tool == .text { startText(p); return }
                else if marks.begin(tool, at: toImage(p)) {
                    if event.clickCount == 2, let text = marks.selectionText,
                       let origin = marks.selectionOrigin {
                        marks.end()
                        startText(CGPoint(x: origin.x + extent.minX, y: origin.y + extent.minY), text: text)
                        return
                    }
                    drag = .mark
                } else if event.clickCount == 2 { output(.copy); return }
                else { drag = .move(selection) }
            } else {
                notice("拖动边框调整范围 · 右键取色或重新选区")
                return
            }
        } else {
            hover = canPickWindow ? source.windows.firstIndex { $0.contains(p) } : nil
            drag = .create
        }
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let point = convert(event.locationInWindow, from: nil)
        let p = snap(point)
        let dx = p.x - anchor.x, dy = p.y - anchor.y
        switch drag {
        case .create:
            guard selection != nil || hypot(dx, dy) >= 3 else { return }
            if session.editor == nil { session.select(self) }
            selection = CGRect(x: anchor.x, y: anchor.y, width: dx, height: dy).standardized
            showLoupe(at: point, magnified: true)
        case .move(let original):
            selection = CaptureHandle.move(original, dx: dx, dy: dy, in: extent)
            showLoupe(at: point, magnified: false)
        case .resize(let original, let handle):
            selection = handle.resize(original, dx: dx, dy: dy, in: extent)
            showLoupe(at: point, magnified: true)
        case .mark:
            guard let r = selection else { return }
            let end = CGPoint(x: max(r.minX, min(r.maxX, p.x)), y: max(r.minY, min(r.maxY, p.y)))
            marks.drag(to: toImage(end), constrained: event.modifierFlags.contains(.shift))
            showLoupe(at: point, magnified: false)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        mouseDragged(with: event)
        self.drag = nil
        switch drag {
        case .create where mode == .document:
            guard session.editor === self, let crop, crop.width >= 24, crop.height >= 24,
                  let document = marks.render(crop, forPin: true) else {
                resetSelection()
                notice("请拖动框选文档，尽量包含完整的四个角")
                return
            }
            loupe.isHidden = true
            session.editDocument(document, on: self)
        case .create:
            if !hasToolbar {
                // Recognition and translation require an explicit region, never a window or screen fallback.
                guard let selection, selection.width >= 4, selection.height >= 4 else {
                    resetSelection()
                    notice(mode == .ocr ? "请拖动框选要识别的文字" : "请拖动框选要翻译的文字")
                    return
                }
                guard session.editor === self else { return }
                output(mode == .ocr ? .ocr : .translate)
                return
            }
            if let selection {
                if selection.width * scale < 1 || selection.height * scale < 1 { resetSelection(); return }
                choose(selection)
            } else if mode == .recording {
                refresh()
                if let hover { selectApp(at: hover) }
                else { notice("请拖动框选录屏区域，或按 F 选择全屏") }
            } else if let hover { captureWindow(hover) }
            else { choose(bounds) }
        case .mark: marks.end(); refresh()
        default: refresh(reset: true)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard mode == .screenshot else {
            if let editor = session.editor { editor.resetSelection() }
            else { session.cancel() }
            return
        }
        guard drag == nil else { return }
        let menu = colorMenu(at: convert(event.locationInWindow, from: nil))
        loupe.isHidden = true
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        if window != nil { showLoupe(at: localMouse, magnified: session.editor == nil) }
    }

    func colorMenu(at point: CGPoint) -> NSMenu {
        let menu = NSMenu()
        if let color = pixel(at: point)?.color {
            for (title, value) in [("复制 RGB", color.rgb), ("复制 HSL", color.hsl)] {
                let item = menu.addItem(withTitle: "\(title)    \(value)", action: #selector(copyColor), keyEquivalent: "")
                item.target = self
                item.representedObject = value
            }
            menu.addItem(.separator())
        }
        if let editor = session.editor {
            menu.addItem(withTitle: "重新选区", action: #selector(resetSelection), keyEquivalent: "").target = editor
        }
        menu.addItem(withTitle: "取消截图", action: #selector(cancelCapture), keyEquivalent: "").target = self
        return menu
    }

    @objc private func cancelCapture() { session.cancel() }

    @objc private func copyColor(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String else { return }
        let board = NSPasteboard.general
        board.clearContents()
        notice(board.setString(value, forType: .string) ? "已复制 \(value)    ·    Esc 退出截图" : "无法复制色值，请重试")
    }

    func perform(_ item: CaptureToolbar.Item) {
        finishText()
        message = nil
        if mode == .recording {
            switch item {
            case .region:
                resetSelection()
                selectingRegion = true
                hover = nil
                refresh(reset: true)
                notice("拖动框选录屏区域    ·    ↵ 开始录制")
            case .display:
                recordingApp = nil
                selectingRegion = false
                choose(bounds)
            case .systemAudio, .microphone, .showKeys:
                do { try session.toggleRecordingOption(item) }
                catch { notice("录屏设置未更改，请重试") }
                refresh()
            case .record: confirmRecording()
            case .cancel: session.cancel()
            default: break
            }
            return
        }
        do {
            switch item {
            case .application, .region, .display, .systemAudio, .microphone, .showKeys, .record: return
            case .tool(let value):
                marks.deselect()
                tool = value
                if value == .number { notice("单击放置序号 · 双击序号添加或编辑批注") }
            case .color(let i):
                marks.color = CaptureToolbar.colors[i]
                try session.store?.set("capture_color", String(i))
            case .width(let width):
                marks.width = CGFloat(width)
                try session.store?.set("capture_width", String(width))
            case .undo: marks.undo()
            case .redo: marks.redo()
            case .scroll:
                guard !isLongImage, let selection else { return }
                guard !marks.hasMarks else { notice("请先撤销标注，长截图完成后可以继续标注"); return }
                guard selection.width >= 32, selection.height >= 64 else {
                    notice("选区太小，请框选更大的滚动区域")
                    return
                }
                session.beginScroll(source: source, rect: selection, windowIndex: windowIndex)
                return
            case .pin: output(.pin); return
            case .save: output(.save); return
            case .copy: output(.copy); return
            case .cancel: session.cancel(); return
            }
        } catch { notice("无法保存标注偏好，当前截图仍可使用") }
        window?.makeFirstResponder(self)
        refresh()
    }

    private func output(_ action: ScreenshotController.Output) {
        let regionOnly = action == .translate || action == .ocr
        guard let selection, let crop, let result = marks.render(crop, forPin: action == .pin || regionOnly) else {
            if regionOnly { resetSelection() }
            notice(notes == nil ? "无法生成图片，请调整选区后重试" : "无法生成图片，请缩短批注或调整选区后重试")
            return
        }
        var frame = selection.offsetBy(dx: source.screen.frame.minX, dy: source.screen.frame.minY)
        if action == .pin && (isLongImage || notes != nil) {
            let area = source.screen.visibleFrame
            let factor = min(1 / scale, area.height * 0.85 / CGFloat(result.height), area.width * 0.95 / CGFloat(result.width))
            let size = CGSize(width: CGFloat(result.width) * factor, height: CGFloat(result.height) * factor)
            frame = CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
        }
        session.finish(action, image: result, frame: frame)
    }

    func displayLongImage(_ bitmap: CGImage) {
        let width = min(selection?.width ?? usable.width, viewport.width)
        let height = width * CGFloat(bitmap.height) / CGFloat(bitmap.width)
        extent = CGRect(x: (viewport.midX - width / 2).rounded(), y: viewport.maxY - height,
                        width: width, height: height)
        image = bitmap
        marks = CaptureMarks(image: bitmap, size: extent.size)
        loadStyle()
        tool = .select
        isLongImage = true
        message = nil
        choose(extent)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = -event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 20)
        if let notes, let frame = noteFrame, frame.contains(localMouse), notes.height > frame.height {
            revealUnderNotes = false
            if input == nil { noteOffset = min(max(0, noteOffset + delta), notes.height - frame.height) }
            needsDisplay = true
            return
        }
        guard isLongImage, drag == nil, extent.height > viewport.height else { return }
        finishText()
        scrollImage(by: delta)
    }

    func scrollImage(by delta: CGFloat) {
        let offset = min(viewport.minY - extent.minY, max(viewport.maxY - extent.maxY, delta))
        extent = extent.offsetBy(dx: 0, dy: offset)
        selection = selection?.offsetBy(dx: 0, dy: offset)
        if window != nil { showLoupe(at: localMouse, magnified: false) }
        needsDisplay = true
    }

    private func startText(_ p: CGPoint, text: String? = nil) {
        guard let r = selection else { return }
        loupe.isHidden = true
        let number = text == nil ? nil : marks.selectionNumber
        let font = number == nil ? marks.textFont : CaptureNotes.font
        let height = ceil(font.ascender - font.descender + font.leading) + 6
        let x = min(p.x, max(r.minX, r.maxX - 40)), y = max(p.y, min(r.maxY, r.minY + height))
        editingText = text != nil
        textPoint = toImage(CGPoint(x: x, y: y))
        let field = NSTextField(frame: CGRect(x: x - 2, y: y - height + 2, width: max(42, r.maxX - x + 4), height: height))
        field.font = font
        field.textColor = marks.color
        field.isBezeled = false
        field.backgroundColor = marks.color == .black ? .white : NSColor(white: 0.12, alpha: 0.94)
        field.drawsBackground = true
        field.usesSingleLineMode = true
        field.focusRingType = .none
        field.placeholderString = "输入文字"
        field.setAccessibilityLabel("截图文字")
        if let number, let crop {
            revealUnderNotes = false
            notes = marks.notes(in: crop, editing: number)
            guard let frame = noteFrame, let top = notes?.rowTop(number) else { return }
            noteOffset = max(0, top + 46 - frame.height)
            field.frame = CGRect(x: frame.minX + 45, y: frame.maxY + noteOffset - top - 23 - height / 2,
                                 width: frame.width - 55, height: height)
            field.wantsLayer = true
            field.layer?.cornerRadius = 5
            field.layer?.masksToBounds = true
            needsDisplay = true
            field.appearance = NSAppearance(named: .darkAqua)
            field.backgroundColor = LumenStyle.primaryBlue
            field.textColor = .white
            field.placeholderAttributedString = NSAttributedString(string: "输入批注，回车确认",
                attributes: [.foregroundColor: NSColor.white.withAlphaComponent(0.78), .font: font])
            field.setAccessibilityLabel("序号 \(number) 批注")
        }
        field.stringValue = text ?? ""
        field.delegate = self
        input = field
        addSubview(field)
        window?.makeFirstResponder(field)
        field.selectText(nil)
    }

    private func finishText(discard: Bool = false) {
        guard let field = input else { return }
        input = nil
        let text = field.currentEditor()?.string ?? field.stringValue
        field.delegate = nil
        field.removeFromSuperview()
        if !discard {
            if editingText { marks.replaceSelectedText(text) }
            else { marks.addText(text, at: textPoint) }
        }
        window?.makeFirstResponder(self)
        refresh()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(cancelOperation(_:)) { finishText(discard: true); return true }
        if commandSelector == #selector(insertNewline(_:)) || commandSelector == #selector(insertTab(_:)) {
            finishText()
            return true
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        let key = event.charactersIgnoringModifiers?.lowercased()
        if mode != .screenshot {
            if key == "w" { session.cancel() }
            if mode == .recording, key == "a", drag == nil { perform(.display) }
            return true
        }
        if input != nil {
            if key == "s" { perform(.save); return true }
            return window?.handleEditing(event) == true || super.performKeyEquivalent(with: event)
        }
        guard loading == nil, drag == nil else { return true }
        switch key {
        case "a" where session.editor == nil: choose(bounds)
        case "s" where selection != nil: perform(.save)
        case "c" where selection != nil: perform(.copy)
        case "z" where selection != nil: perform(event.modifierFlags.contains(.shift) ? .redo : .undo)
        case "w": session.cancel()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { session.cancel(); return }
        guard hasToolbar, loading == nil, drag == nil else { return }
        let key = event.charactersIgnoringModifiers?.lowercased()
        if mode == .recording {
            if key == "f" { perform(.display); return }
            if event.keyCode == 36 || event.keyCode == 76 {
                if !event.isARepeat { confirmRecording() }
                return
            }
            guard recordingApp == nil, (123...126).contains(event.keyCode) else { return }
        }
        if session.editor == nil {
            if key == "f" { choose(bounds) }
            if event.keyCode == 36 || event.keyCode == 76 { choose(bounds); output(.copy) }
            return
        }
        guard let selection else { session.editor?.window?.makeKey(); return }
        let step = (event.modifierFlags.contains(.shift) ? 10 : CGFloat(1)) / (mode == .recording ? 1 : scale)
        switch event.keyCode {
        case 36, 76: perform(.copy)
        case 49: space = true
        case 51, 117: marks.deleteSelection(); refresh()
        case 123...126:
            let dx = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
            let dy = event.keyCode == 125 ? -step : event.keyCode == 126 ? step : 0
            self.selection = CaptureHandle.move(selection, dx: dx, dy: dy, in: extent)
            refresh(reset: true)
        default:
            if key == "p" { perform(.pin) }
            else if key == "s" { perform(.scroll) }
            else if let next = CaptureTool.allCases.first(where: { $0.info.key.lowercased() == key }) {
                perform(.tool(next))
            }
        }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 { space = false }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        if isLongImage {
            NSColor(white: 0.095, alpha: 1).setFill()
            bounds.fill()
            context.clip(to: viewport.insetBy(dx: -5, dy: -5))
        } else if extent != bounds || image !== source.image {
            context.draw(source.image, in: bounds)
            NSColor(white: 0.16, alpha: 1).setFill()
            extent.fill()
        }
        context.draw(image, in: extent)
        let outline = selection ?? hover.map { source.windows[$0] }
        context.saveGState()
        context.addRect(bounds)
        if let outline { context.addRect(outline) }
        context.setFillColor(NSColor.black.withAlphaComponent(0.46).cgColor)
        context.fillPath(using: .evenOdd)
        context.restoreGState()
        if let crop {
            context.saveGState()
            context.translateBy(x: extent.minX, y: extent.minY)
            marks.draw(in: crop, editing: true)
            context.restoreGState()
        }
        if let r = outline, !r.isEmpty {
            context.setStrokeColor(LumenStyle.blue.cgColor)
            context.setLineWidth(1.5)
            context.stroke(r.insetBy(dx: 0.75, dy: 0.75))
            if selection != nil && drag == nil && recordingApp == nil {
                for handle in CaptureHandle.allCases {
                    let p = handle.point(in: r)
                    let dot = CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)
                    context.setFillColor(NSColor.white.cgColor)
                    context.fillEllipse(in: dot)
                    context.strokeEllipse(in: dot)
                }
            }
            let width = Int(((r.maxX - extent.minX) * scale).rounded() - ((r.minX - extent.minX) * scale).rounded())
            let height = Int(((extent.maxY - r.minY) * scale).rounded() - ((extent.maxY - r.maxY) * scale).rounded())
            let y = r.maxY + 34 > usable.maxY ? r.maxY - 32 : r.maxY + 7
            if !isLongImage {
                let app = mode == .recording ? recordingApp ?? hover.flatMap(source.application(at:)) : nil
                badge(app.map { "应用 · \($0.applicationName)" } ?? "\(width) × \(height) px",
                      at: CGPoint(x: r.minX, y: y))
            }
        }
        context.restoreGState()
        if let notes, let frame = noteFrame, drag == nil, !revealUnderNotes {
            context.saveGState()
            context.addPath(CGPath(roundedRect: frame, cornerWidth: 10, cornerHeight: 10, transform: nil))
            context.clip()
            notes.draw(in: CGRect(x: frame.minX, y: frame.maxY + noteOffset - notes.height,
                                  width: frame.width, height: notes.height))
            context.restoreGState()
        }
        if isLongImage, let crop {
            let w = Int((crop.maxX * scale).rounded() - (crop.minX * scale).rounded())
            let h = Int((crop.maxY * scale).rounded() - (crop.minY * scale).rounded())
            let detail = extent.height > viewport.height ? "    ·    滚动查看" : ""
            badge(message ?? "长截图    \(w) × \(h) px\(detail)    ·    ↵ 复制", at: CGPoint(x: usable.midX, y: usable.maxY - 46), centered: true)
            if extent.height > viewport.height {
                let fraction = (extent.maxY - viewport.maxY) / (extent.height - viewport.height)
                let length = max(22, viewport.height * viewport.height / extent.height)
                let bar = CGRect(x: bounds.maxX - 7, y: viewport.maxY - length - fraction * (viewport.height - length),
                                 width: 4, height: length)
                NSColor.white.withAlphaComponent(0.6).setFill()
                NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
            }
        } else if mode == .recording {
            let hint: String
            switch recordingTarget {
            case .application: hint = "仅录制 \(recordingApp?.applicationName ?? "所选应用") 在此屏幕上的窗口    ·    ↵ 开始    ·    右键重选"
            case .display: hint = "录制整个屏幕    ·    ↵ 开始    ·    右键重选    ·    Esc 取消"
            case .region: hint = "拖动选区移动，拖动边框调整大小    ·    ↵ 开始    ·    右键重选"
            case nil: hint = "录屏    ·    点按窗口选应用    ·    拖动框选区域    ·    F 全屏    ·    Esc 取消"
            }
            if drag == nil, session.editor == nil || session.editor === self {
                badge(message ?? hint, at: CGPoint(x: usable.midX, y: usable.maxY - 64), centered: true)
            }
        } else if mode != .screenshot && session.editor == nil {
            let hint = switch mode {
            case .document: "文档矫正    ·    拖动框选整页，四角留出少许边距    ·    Esc 取消"
            case .ocr: "OCR 文字识别    ·    拖动框选    ·    松开后原位贴图，可选取文字    ·    Esc 取消"
            case .translation: "画框翻译    ·    拖动选择文字    ·    松开翻译并置顶    ·    Esc 取消"
            case .screenshot, .recording: ""
            }
            badge(message ?? hint, at: CGPoint(x: usable.midX, y: usable.maxY - 64), centered: true)
        } else if let text = message ?? (session.editor == nil ? "拖动框选    ·    点按窗口    ·    右键取色    ·    F 全屏    ·    Esc 取消" : nil) {
            badge(text, at: CGPoint(x: usable.midX, y: usable.maxY - 64), centered: true)
        }
    }

    private func badge(_ text: String, at p: CGPoint, centered: Bool = false) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: centered ? 13 : 12, weight: .medium)
        let label = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        let size = label.size()
        let w = ceil(size.width) + (centered ? 30 : 18), h: CGFloat = centered ? 34 : 24
        let x = min(max(usable.minX + 6, p.x - (centered ? w / 2 : 0)), usable.maxX - w - 6)
        var rect = CGRect(x: x, y: min(max(usable.minY + 6, p.y), usable.maxY - h - 6), width: w, height: h)
        if !centered, hasToolbar, !toolbar.isHidden, toolbar.frame.intersects(rect), let selection {
            rect.origin.y = max(usable.minY + 4, selection.maxY - h - 8)
        }
        NSColor(white: 0.08, alpha: 0.92).setFill()
        let radius: CGFloat = centered ? 12 : 7
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        label.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }
}

final class CaptureLoupe: NSView {
    private var sample: CGImage?
    private var color: CaptureColor?
    private var origin = CGPoint.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.65).cgColor
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ pixel: CapturePixel, at p: CGPoint, in limits: CGRect, magnified: Bool, color: CaptureColor?) {
        self.color = color
        let footer: CGFloat = color == nil ? 0 : 28
        let columns: CGFloat = color == nil ? 17 : 19
        if magnified {
            let pixels = CGRect(x: pixel.x - (columns - 1) / 2, y: pixel.y - 5, width: columns, height: 11)
            let area = pixels.intersection(CGRect(x: 0, y: 0, width: pixel.image.width, height: pixel.image.height))
            sample = pixel.image.cropping(to: area)
            origin = CGPoint(x: (area.minX - pixels.minX) * 8, y: footer + (pixels.maxY - area.maxY) * 8)
        } else { sample = nil }
        guard sample != nil || color != nil else { isHidden = true; return }
        let width = columns * 8, height = footer + (magnified ? 88 : 0)
        let x = p.x + width + 24 < limits.maxX ? p.x + 20 : p.x - width - 20
        let y = p.y - height - 24 > limits.minY ? p.y - height - 20 : p.y + 20
        frame = CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
        isHidden = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        NSColor(white: 0.08, alpha: 1).setFill()
        bounds.fill()
        if let color {
            NSColor(srgbRed: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255,
                    blue: CGFloat(color.blue) / 255, alpha: 1).setFill()
            let chip = NSBezierPath(roundedRect: CGRect(x: 9, y: 7, width: 14, height: 14), xRadius: 4, yRadius: 4)
            chip.fill()
            NSColor.white.withAlphaComponent(0.45).setStroke()
            chip.stroke()
            let text = NSAttributedString(string: color.rgb, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white
            ])
            text.draw(at: CGPoint(x: 29, y: (28 - text.size().height) / 2))
        }
        guard let sample else { return }
        context.interpolationQuality = .none
        context.draw(sample, in: CGRect(origin: origin, size: CGSize(width: sample.width * 8, height: sample.height * 8)))
        let pixel = CGRect(x: bounds.midX - 4, y: bounds.maxY - 48, width: 8, height: 8)
        context.setStrokeColor(NSColor.black.cgColor)
        context.stroke(pixel, width: 3)
        context.setStrokeColor(NSColor.white.cgColor)
        context.stroke(pixel, width: 1)
    }
}
