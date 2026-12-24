import AppKit

extension CaptureTool {
    var info: (title: String, symbol: String, key: String) {
        switch self {
        case .select: ("选择或移动", "cursorarrow", "V")
        case .rectangle: ("矩形", "rectangle", "R")
        case .ellipse: ("椭圆", "circle", "O")
        case .arrow: ("箭头", "arrow.up.right", "A")
        case .line: ("直线", "line.diagonal", "L")
        case .pen: ("画笔", "pencil.tip", "B")
        case .highlight: ("荧光笔", "highlighter", "H")
        case .number: ("序号", "1.circle", "N")
        case .text: ("文字", "textformat", "T")
        case .mosaic: ("马赛克", "checkerboard.rectangle", "M")
        }
    }
}

final class CaptureButton: NSButton {
    var selected = false {
        didSet {
            if selected != oldValue {
                setAccessibilityValue(selected)
                refresh()
            }
        }
    }
    var swatch: NSColor?
    var strokeWidth: CGFloat?
    var primary = false { didSet { refresh() } }
    private var hovered = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
    }

    required init?(coder: NSCoder) { nil }

    override var isEnabled: Bool {
        didSet { if isEnabled != oldValue { refresh() } }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
    override func mouseEntered(with event: NSEvent) { hovered = true; refresh(animated: true) }
    override func mouseExited(with event: NSEvent) { hovered = false; refresh(animated: true) }

    func refresh(animated: Bool = false) {
        let active = primary || (selected && swatch == nil)
        let fill = active ? LumenStyle.primaryBlue : NSColor.white.withAlphaComponent(image == nil && !title.isEmpty ? 0.075 : 0)
        let background = hovered && isEnabled ? fill.blended(withFraction: active ? 0.08 : 0.12, of: .white) ?? fill : fill
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer {
            let fade = CABasicAnimation(keyPath: "backgroundColor")
            fade.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            fade.toValue = background.cgColor
            fade.duration = 0.11
            layer.add(fade, forKey: "hover")
        } else { layer?.removeAnimation(forKey: "hover") }
        layer?.backgroundColor = background.cgColor
        layer?.borderWidth = active ? 0.8 : 0
        contentTintColor = .white
        alphaValue = isEnabled ? 1 : 0.52
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if primary {
            let tint = NSGradient(starting: NSColor(LumenStyle.mint).withAlphaComponent(0.22),
                                  ending: NSColor.systemPurple.withAlphaComponent(0.34))
            tint?.draw(in: NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8), angle: 45)
        }
        if let width = strokeWidth {
            let sample = CGRect(x: 5, y: bounds.midY - width / 2, width: bounds.width - 10, height: width)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: sample, xRadius: width / 2, yRadius: width / 2).fill()
            return
        }
        guard let swatch else { super.draw(dirtyRect); return }
        let radius = min(8, bounds.width / 2 - 5)
        let rect = CGRect(x: bounds.midX - radius, y: bounds.midY - radius, width: 2 * radius, height: 2 * radius)
        let dot = NSBezierPath(ovalIn: rect)
        swatch.setFill()
        dot.fill()
        NSColor.white.withAlphaComponent(0.32).setStroke()
        dot.stroke()
        if selected {
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: -3, dy: -3))
            ring.lineWidth = 2
            NSColor.white.setStroke()
            ring.stroke()
        }
    }
}

final class CaptureToolbar: NSView {
    enum Item: Hashable {
        case tool(CaptureTool), color(Int), width(Int), undo, redo, scroll, pin, save, cancel, copy
        case application, region, display, systemAudio, microphone, showKeys, record
    }
    static let colors: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen,
                                    .systemBlue, .systemPurple, .white, .black]
    static let widths = [1, 3, 6, 10]

    private let bar = NSView(), palette = NSView()
    private var buttons: [Item: CaptureButton] = [:]
    private var actions: [Item] = []
    private var offset: CGPoint?
    private var manual: CGPoint?
    private var available: CGFloat = 0
    private weak var canvas: CaptureCanvas?

    init(canvas: CaptureCanvas) {
        self.canvas = canvas
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        for strip in canvas.mode == .recording ? [bar] : [bar, palette] {
            addSubview(strip)
            strip.wantsLayer = true
            strip.layer?.backgroundColor = NSColor(LumenStyle.surface).cgColor
            strip.layer?.cornerRadius = 15
            strip.layer?.cornerCurve = .continuous
            strip.layer?.borderWidth = 0.8
            strip.layer?.borderColor = NSColor.white.withAlphaComponent(0.21).cgColor
            strip.shadow = NSShadow()
            strip.layer?.shadowColor = NSColor.black.cgColor
            strip.layer?.shadowOpacity = 0.32
            strip.layer?.shadowRadius = 9
            strip.layer?.shadowOffset = CGSize(width: 0, height: -3)
            if canvas.mode == .screenshot {
                let sheen = CAGradientLayer()
                sheen.colors = [NSColor.clear.cgColor, LumenStyle.blue.withAlphaComponent(0.095).cgColor]
                sheen.cornerRadius = 15
                sheen.cornerCurve = .continuous
                sheen.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
                strip.layer?.addSublayer(sheen)
            }
        }
    }

    private func layoutButtons(width: CGFloat, recording: Bool) {
        available = width
        for strip in subviews { strip.subviews.forEach { $0.removeFromSuperview() } }
        buttons.removeAll()
        actions.removeAll()
        // Keep at least 28 pt per icon before wrapping the action group.
        let compact = !recording && width < 15 * 28 + 232
        let unit = min(34, floor(compact ? (width - 48) / 10 : (width - 232) / 15))
        let shortLabels = compact && unit < 28
        let scrollWidth: CGFloat = shortLabels ? unit : 76
        let copyWidth: CGFloat = shortLabels ? 48 : 74
        var x: CGFloat = 7
        var y: CGFloat = recording ? 6 : compact ? 43 : 7
        func button(_ strip: NSView, _ item: Item, _ title: String, _ symbol: String?, _ shortcut: String = "",
                    width: CGFloat? = nil) -> CaptureButton {
            let width = width ?? unit
            let b = CaptureButton(frame: CGRect(x: x, y: y, width: width, height: recording ? 30 : 32))
            b.focusRingType = .none
            b.refusesFirstResponder = true
            b.title = ""
            b.setAccessibilityLabel(title)
            b.toolTip = shortcut.isEmpty ? title : "\(title)  \(shortcut)"
            if let symbol {
                b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
                    .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
                b.imagePosition = .imageOnly
            }
            b.tag = actions.count
            actions.append(item)
            buttons[item] = b
            b.target = self
            b.action = #selector(clicked)
            strip.addSubview(b)
            x += width
            return b
        }
        func separator(_ strip: NSView) {
            let line = NSView(frame: CGRect(x: x + (recording ? 5 : 7), y: y + (recording ? 6 : 7), width: 1, height: 18))
            line.wantsLayer = true
            line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.20).cgColor
            strip.addSubview(line)
            x += recording ? 11 : 14
        }
        let grip = NSImageView(frame: CGRect(x: x, y: y + (recording ? 4 : 5), width: 14, height: 22))
        grip.image = NSImage(systemSymbolName: "circle.grid.3x3.fill", accessibilityDescription: "拖动工具条")
        grip.contentTintColor = NSColor(white: 0.65, alpha: 1)
        grip.toolTip = "拖动工具条"
        bar.addSubview(grip)
        x += 20
        if recording {
            let compact = width < 660
            let unit: CGFloat = width < 510 ? 42 : 52
            let labels: [(Item, String, String, CGFloat)] = [
                (.application, "应用 ▾", "", unit + 12), (.region, "区域", "", unit), (.display, "全屏", "F", unit),
                (.systemAudio, "系统声音", "", compact ? 32 : 96), (.microphone, "麦克风", "", compact ? 32 : 82),
                (.showKeys, "按键", "", compact ? 32 : 70),
                (.cancel, "取消", "Esc", unit), (.record, "开始录制", "↵", 96)
            ]
            for (item, title, shortcut, width) in labels {
                if item == .systemAudio || item == .cancel { separator(bar) }
                let b = button(bar, item, title, nil, shortcut, width: width)
                b.primary = item == .record
                if b.primary { b.isEnabled = false }
                b.attributedTitle = NSAttributedString(string: b.primary ? "\(title) ↵" : title,
                    attributes: [.font: NSFont.systemFont(ofSize: 13, weight: b.primary ? .semibold : .medium),
                                 .foregroundColor: NSColor.white])
                if item == .systemAudio || item == .microphone || item == .showKeys {
                    b.imagePosition = compact ? .imageOnly : .imageLeading
                }
                if !b.primary { x += 4 }
            }
            bar.setFrameSize(CGSize(width: x + 7, height: 42))
            return
        }
        for tool in CaptureTool.allCases {
            let item = tool.info
            let b = button(bar, .tool(tool), item.title, item.symbol, item.key)
            if tool == .select { separator(bar) }
            if tool == .number { b.toolTip = "序号  N · 双击序号添加或编辑批注" }
        }
        let toolsWidth = x + 7
        if compact {
            y = 7
            let actionsWidth = 5 * unit + 14 + scrollWidth + 6 + copyWidth
            x = floor((toolsWidth - actionsWidth) / 2)
        } else { separator(bar) }
        _ = button(bar, .undo, "撤销", "arrow.uturn.backward", "⌘Z")
        _ = button(bar, .redo, "重做", "arrow.uturn.forward", "⇧⌘Z")
        separator(bar)
        let scroll = button(bar, .scroll, "长截图", "arrow.up.and.down.square", "S", width: scrollWidth)
        scroll.imagePosition = shortLabels ? .imageOnly : .imageLeading
        scroll.title = "长截图"
        scroll.font = .systemFont(ofSize: 12, weight: .medium)
        _ = button(bar, .pin, "贴到桌面", "pin", "P")
        _ = button(bar, .save, "保存 PNG 到「下载」", "square.and.arrow.down", "⌘S")
        _ = button(bar, .cancel, "取消", "xmark", "Esc")
        x += 6
        let copy = button(bar, .copy, "复制", nil, "↵ 或 ⌘C", width: copyWidth)
        copy.primary = true
        copy.attributedTitle = NSAttributedString(string: shortLabels ? "复制" : "复制  ↵",
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white])
        bar.setFrameSize(CGSize(width: compact ? toolsWidth : x + 7, height: compact ? 82 : 46))
        x = 6
        y = 4
        let sampleWidth = min(29, floor((bar.frame.width - 26) / 12))
        let names = ["红色", "橙色", "黄色", "绿色", "蓝色", "紫色", "白色", "黑色"]
        for (i, color) in Self.colors.enumerated() {
            button(palette, .color(i), names[i], nil, width: sampleWidth).swatch = color
        }
        separator(palette)
        for width in Self.widths {
            button(palette, .width(width), "粗细 \(width)", nil, width: sampleWidth).strokeWidth = CGFloat(width)
        }
        palette.setFrameSize(CGSize(width: x + 6, height: 40))
    }

    required init?(coder: NSCoder) { nil }

    @objc private func clicked(_ sender: NSButton) {
        let item = actions[sender.tag]
        if item == .application { canvas?.showRecordingApps(from: sender) }
        else { canvas?.perform(item) }
    }

    func place(by rect: CGRect, reset: Bool = false) {
        guard let canvas else { return }
        if reset { manual = nil }
        let limits = canvas.usable.insetBy(dx: 10, dy: 10)
        let rebuild = limits.width != available
        if rebuild { layoutButtons(width: limits.width, recording: canvas.mode == .recording) }
        let target: Item? = switch canvas.recordingTarget {
        case .application: .application
        case .region: .region
        case .display: .display
        case nil: canvas.selectingRegion ? .region : nil
        }
        let tool = canvas.tool, marks = canvas.marks
        func updateToggle(_ button: CaptureButton, enabled: Bool, symbol: String) {
            let label = button.title + (enabled ? "已开启" : "已关闭")
            guard button.toolTip != label else { return }
            button.selected = enabled
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.toolTip = label
            button.setAccessibilityLabel(label)
        }
        for (item, button) in buttons {
            switch item {
            case .tool(let value): button.selected = tool == value
            case .color(let i): button.selected = Self.colors[i] == marks.color
            case .width(let width): button.selected = CGFloat(width) == marks.width
            case .undo: button.isEnabled = marks.canUndo
            case .redo: button.isEnabled = marks.canRedo
            case .application, .region, .display: button.selected = item == target
            case .systemAudio:
                updateToggle(button, enabled: canvas.recordingAudio.system,
                             symbol: canvas.recordingAudio.system ? "speaker.wave.2.fill" : "speaker.slash.fill")
            case .microphone:
                updateToggle(button, enabled: canvas.recordingAudio.microphone,
                             symbol: canvas.recordingAudio.microphone ? "mic.fill" : "mic.slash.fill")
            case .showKeys:
                updateToggle(button, enabled: canvas.recordingKeys, symbol: canvas.recordingKeys ? "keyboard.fill" : "keyboard")
            case .record: button.isEnabled = canvas.recordingTarget != nil
            case .scroll:
                button.isEnabled = !canvas.isLongImage && !marks.hasMarks
                button.toolTip = canvas.isLongImage ? "正在编辑长截图" : marks.hasMarks ? "请在标注前开始长截图" : "长截图  S"
            default: break
            }
            if rebuild { button.refresh() }
        }
        palette.isHidden = canvas.mode == .recording || (tool == .select && !marks.hasSelection) || tool == .mosaic
        let extra = palette.isHidden ? 0 : palette.frame.height + 6
        let height = bar.frame.height + extra
        let below = rect.minY - 12 - bar.frame.height
        let above = rect.maxY + 12
        let centered = canvas.isLongImage || rect == canvas.bounds
        let x = centered ? limits.midX - bar.frame.width / 2 : rect.maxX - bar.frame.width
        let y: CGFloat
        if centered { y = limits.minY }
        else if rect.minY - 12 - expandedHeight >= limits.minY { y = below }
        else if above + expandedHeight <= limits.maxY { y = above }
        else if below >= limits.minY { y = below }
        else if above + height <= limits.maxY { y = above }
        else { y = limits.minY }
        let anchor = manual ?? CGPoint(x: x, y: y)
        // Drag and pin the main strip independently of the style palette.
        let paletteBelow = anchor.y >= limits.minY + extra && (anchor.y <= below || anchor.y + height > limits.maxY)
        let offset = paletteBelow ? extra : 0
        frame = CGRect(x: min(max(limits.minX, anchor.x.rounded()), limits.maxX - bar.frame.width),
                       y: min(max(limits.minY, (anchor.y - offset).rounded()), limits.maxY - height),
                       width: bar.frame.width, height: height)
        bar.setFrameOrigin(CGPoint(x: 0, y: offset))
        let inset = min(32, floor((bar.frame.width - palette.frame.width) / 2))
        palette.setFrameOrigin(CGPoint(x: inset, y: paletteBelow ? 0 : bar.frame.height + 6))
    }

    var expandedHeight: CGFloat { bar.frame.height + (palette.superview == nil ? 0 : palette.frame.height + 6) }

    func covers(_ point: CGPoint) -> Bool {
        let local = convert(point, from: superview)
        return bar.frame.contains(local) || (!palette.isHidden && palette.frame.contains(local))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point), hit !== self else { return nil }
        return hit is NSButton ? hit : self
    }

    override func mouseDown(with event: NSEvent) { offset = bar.convert(event.locationInWindow, from: nil) }
    override func mouseDragged(with event: NSEvent) {
        guard let offset, let canvas else { return }
        manual = CGPoint(x: event.locationInWindow.x - offset.x, y: event.locationInWindow.y - offset.y)
        place(by: canvas.selection ?? canvas.bounds)
    }
}
