import AppKit
import ScreenCaptureKit

final class CaptureCanvas: NSView {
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
    private lazy var textEditor = CaptureTextEditor(canvas: self)
    private var space = false
    private var anchor = CGPoint.zero
    private enum Drag { case create, move(CGRect), resize(CGRect, CaptureHandle), mark }
    private var drag: Drag?
    private(set) var tool = CaptureTool.select
    private(set) var selection: CGRect?
    private(set) var marks: CaptureMarks
    private(set) lazy var toolbar = CaptureToolbar(canvas: self)
    private let loupe = CaptureLoupe()
    private var scale: CGFloat { CGFloat(image.width) / extent.width }
    var crop: CGRect? { selection?.offsetBy(dx: -extent.minX, dy: -extent.minY) }
    private var localMouse: CGPoint { convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil) }
    var usable: CGRect {
        CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - source.screen.safeAreaInsets.top)
    }
    var viewport: CGRect {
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
        addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.activeInActiveApp, .inVisibleRect, .mouseEnteredAndExited, .cursorUpdate],
            owner: self, userInfo: nil))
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

    override func cursorUpdate(with event: NSEvent) {
        cursor(at: convert(event.locationInWindow, from: nil))?.set()
    }

    private func cursor(at p: CGPoint) -> NSCursor? {
        guard hitTest(convert(p, to: superview)) === self else { return nil }
        switch drag {
        case .create: return .crosshair
        case .move: return .openHand
        case .mark: return tool == .select ? .openHand : .crosshair
        case .resize(_, let handle): return handle.cursor
        case nil: break
        }
        if session.editor == nil { return .crosshair }
        guard hasToolbar, recordingApp == nil, let selection else { return .arrow }
        if let handle = CaptureHandle.hit(p, in: selection) { return handle.cursor }
        if !selection.contains(p) { return .arrow }
        if space || tool == .select { return .openHand }
        return tool == .text ? .iBeam : .crosshair
    }

    override func mouseExited(with event: NSEvent) {
        guard drag == nil else { return }
        hover = nil
        textEditor.revealUnderNotes = false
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
        guard loading == nil, !textEditor.editing,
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

    func toImage(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - extent.minX, y: point.y - extent.minY)
    }

    private func snap(_ point: CGPoint) -> CGPoint {
        let scale = mode == .recording ? 1 : self.scale
        let x = (point.x * scale).rounded() / scale, y = (point.y * scale).rounded() / scale
        return CGPoint(x: max(extent.minX, min(extent.maxX, x)), y: max(extent.minY, min(extent.maxY, y)))
    }

    func refresh(reset: Bool = false) {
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
        textEditor.refresh()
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
        textEditor.finish(discard: true)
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
        }
        showLoupe(at: p, magnified: session.editor == nil)
        if hasToolbar, recordingApp == nil, let selection, !toolbar.covers(p) {
            textEditor.updateHover(p, in: selection)
        }
        if let cursor = cursor(at: p), NSCursor.current != cursor { cursor.set() }
    }

    override func mouseDown(with event: NSEvent) {
        guard loading == nil else { return }
        if let other = session.editor, other !== self {
            other.window?.makeKey()
            other.notice(mode == .screenshot ? "右键选择「重新选区」，或按 Esc 取消" : "右键重新选区，或按 Esc 取消")
            return
        }
        message = nil
        textEditor.finish()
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
                else if tool == .text { loupe.isHidden = true; textEditor.start(p); return }
                else if marks.begin(tool, at: toImage(p)) {
                    if event.clickCount == 2, let text = marks.selectionText,
                       let origin = marks.selectionOrigin {
                        marks.end()
                        loupe.isHidden = true
                        textEditor.start(CGPoint(x: origin.x + extent.minX, y: origin.y + extent.minY), text: text)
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
        textEditor.finish()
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
            notice(!textEditor.hasNotes ? "无法生成图片，请调整选区后重试" : "无法生成图片，请缩短批注或调整选区后重试")
            return
        }
        var frame = selection.offsetBy(dx: source.screen.frame.minX, dy: source.screen.frame.minY)
        if action == .pin && (isLongImage || textEditor.hasNotes) {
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
        if textEditor.scroll(at: localMouse, by: delta) { return }
        guard isLongImage, drag == nil, extent.height > viewport.height else { return }
        textEditor.finish()
        scrollImage(by: delta)
    }

    func scrollImage(by delta: CGFloat) {
        let offset = min(viewport.minY - extent.minY, max(viewport.maxY - extent.maxY, delta))
        extent = extent.offsetBy(dx: 0, dy: offset)
        selection = selection?.offsetBy(dx: 0, dy: offset)
        if window != nil { showLoupe(at: localMouse, magnified: false) }
        needsDisplay = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        let key = event.charactersIgnoringModifiers?.lowercased()
        if mode != .screenshot {
            if key == "w" { session.cancel() }
            if mode == .recording, key == "a", drag == nil { perform(.display) }
            return true
        }
        if textEditor.editing {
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
            CaptureChrome.background.setFill()
            bounds.fill()
            context.clip(to: viewport.insetBy(dx: -5, dy: -5))
        } else if extent != bounds || image !== source.image {
            context.draw(source.image, in: bounds)
            CaptureChrome.background.setFill()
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
        if selection == nil, let outline, !outline.isEmpty {
            context.setFillColor(LumenStyle.blue.withAlphaComponent(0.06).cgColor)
            context.fill(outline)
        }
        if let crop {
            context.saveGState()
            context.translateBy(x: extent.minX, y: extent.minY)
            marks.draw(in: crop, editing: true)
            context.restoreGState()
        }
        if let r = outline, !r.isEmpty {
            CaptureChrome.drawDualSelectionBorder(r, color: LumenStyle.blue, lineWidth: 1.5)
            if selection != nil && drag == nil && recordingApp == nil {
                for handle in CaptureHandle.allCases {
                    CaptureChrome.drawHandle(at: handle.point(in: r), radius: 4.2, ringColor: LumenStyle.blue)
                }
            }
            let width = Int(((r.maxX - extent.minX) * scale).rounded() - ((r.minX - extent.minX) * scale).rounded())
            let height = Int(((extent.maxY - r.minY) * scale).rounded() - ((extent.maxY - r.maxY) * scale).rounded())
            let y = r.maxY + 34 > usable.maxY ? r.maxY - 34 : r.maxY + 8
            if !isLongImage {
                let app = mode == .recording ? recordingApp ?? hover.flatMap(source.application(at:)) : nil
                badge(app.map { "应用 · \($0.applicationName)" } ?? "\(width) × \(height) px",
                      at: CGPoint(x: r.minX, y: y), monospacedDigits: app == nil)
            }
        }
        context.restoreGState()
        if drag == nil { textEditor.draw(in: context) }
        if isLongImage, let crop {
            let w = Int((crop.maxX * scale).rounded() - (crop.minX * scale).rounded())
            let h = Int((crop.maxY * scale).rounded() - (crop.minY * scale).rounded())
            if let message {
                noticeBadge(message, atY: usable.maxY - 46)
            } else {
                var items: [(key: String?, text: String)] = [(nil, "长截图 \(w) × \(h) px")]
                if extent.height > viewport.height { items.append((nil, "滚动查看")) }
                items.append(("↵", "复制"))
                _ = CaptureChrome.drawShortcutHint(items, centeredAtX: usable.midX, y: usable.maxY - 46, maxWidth: usable.width - 24)
            }
            if extent.height > viewport.height {
                let fraction = (extent.maxY - viewport.maxY) / (extent.height - viewport.height)
                let length = max(24, viewport.height * viewport.height / extent.height)
                let track = CGRect(x: bounds.maxX - 8, y: viewport.minY + 4, width: 5, height: viewport.height - 8)
                NSColor.black.withAlphaComponent(0.32).setFill()
                NSBezierPath(roundedRect: track, xRadius: 2.5, yRadius: 2.5).fill()
                let bar = CGRect(x: bounds.maxX - 8, y: viewport.maxY - length - fraction * (viewport.height - length),
                                 width: 5, height: length)
                NSColor.white.withAlphaComponent(0.68).setFill()
                NSBezierPath(roundedRect: bar, xRadius: 2.5, yRadius: 2.5).fill()
            }
        } else if mode == .recording {
            if drag == nil, session.editor == nil || session.editor === self {
                if let message {
                    noticeBadge(message, atY: usable.maxY - 64)
                } else {
                    let items: [(key: String?, text: String)] = switch recordingTarget {
                    case .application:
                        [(nil, "仅录制 \(recordingApp?.applicationName ?? "所选应用")"), ("↵", "开始"), (nil, "右键重选")]
                    case .display:
                        [(nil, "录制整个屏幕"), ("↵", "开始"), (nil, "右键重选"), ("Esc", "取消")]
                    case .region:
                        [(nil, "拖动选区或边框微调"), ("↵", "开始"), (nil, "右键重选")]
                    case nil:
                        [(nil, "录屏 · 点按窗口或拖动框选"), ("F", "全屏"), ("Esc", "取消")]
                    }
                    _ = CaptureChrome.drawShortcutHint(items, centeredAtX: usable.midX, y: usable.maxY - 64, maxWidth: usable.width - 24)
                }
            }
        } else if mode != .screenshot && session.editor == nil {
            if let message {
                noticeBadge(message, atY: usable.maxY - 64)
            } else {
                let items: [(key: String?, text: String)] = switch mode {
                case .document: [(nil, "文档矫正 · 拖动框选整页并留出少许边距"), ("Esc", "取消")]
                case .ocr: [(nil, "OCR 文字识别 · 框选后原位贴图并选字"), ("Esc", "取消")]
                case .translation: [(nil, "画框翻译 · 框选文字后自动翻译置顶"), ("Esc", "取消")]
                case .screenshot, .recording: []
                }
                if !items.isEmpty {
                    _ = CaptureChrome.drawShortcutHint(items, centeredAtX: usable.midX, y: usable.maxY - 64, maxWidth: usable.width - 24)
                }
            }
        } else if let message {
            noticeBadge(message, atY: usable.maxY - 64)
        } else if session.editor == nil {
            let items: [(key: String?, text: String)] = [
                (nil, "拖动框选"), (nil, "点按窗口"), (nil, "右键取色"), ("F", "全屏"), ("Esc", "取消")
            ]
            _ = CaptureChrome.drawShortcutHint(items, centeredAtX: usable.midX, y: usable.maxY - 64, maxWidth: usable.width - 24)
        }
    }

    private func noticeBadge(_ text: String, atY y: CGFloat) {
        let isWarning = text.contains("无法") || text.contains("太小") || text.contains("请先") || text.contains("没有") || text.contains("未更改")
        let kind: CaptureChrome.BadgeKind = isWarning ? .warning : .accent
        _ = CaptureChrome.drawBadge(text, at: CGPoint(x: 0, y: y), maxWidth: usable.width - 24,
                                    kind: kind, centeredAtX: usable.midX)
    }

    private func badge(_ text: String, at p: CGPoint, monospacedDigits: Bool = false) {
        let font = monospacedDigits
            ? NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            : NSFont.systemFont(ofSize: 12, weight: .medium)
        let w = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 22
        let h: CGFloat = 26
        let x = min(max(usable.minX + 6, p.x), usable.maxX - w - 6)
        var y = min(max(usable.minY + 6, p.y), usable.maxY - h - 6)
        let rect = CGRect(x: x, y: y, width: w, height: h)
        if hasToolbar, !toolbar.isHidden, toolbar.frame.intersects(rect), let selection {
            y = max(usable.minY + 6, selection.maxY - h - 8)
        }
        _ = CaptureChrome.drawBadge(text, at: CGPoint(x: x, y: y), maxWidth: usable.width - 12,
                                    monospacedDigits: monospacedDigits)
    }
}
