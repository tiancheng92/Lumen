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
        didSet { if selected != oldValue { setAccessibilityValue(selected) } }
    }
    var swatch: NSColor?
    var diameter: CGFloat = 14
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
        let active = primary || selected
        let fill = active ? LumenStyle.primaryBlue : NSColor.white.withAlphaComponent(image == nil && !title.isEmpty ? 0.075 : 0)
        let background = hovered && isEnabled ? fill.blended(withFraction: active ? 0.08 : 0.12, of: .white) ?? fill : fill
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer {
            let fade = CABasicAnimation(keyPath: "backgroundColor")
            fade.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            fade.toValue = background.cgColor
            fade.duration = 0.11
            layer.add(fade, forKey: "hover")
        }
        layer?.backgroundColor = background.cgColor
        layer?.borderWidth = active ? 0.8 : 0
        contentTintColor = .white
        alphaValue = isEnabled ? 1 : 0.32
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let swatch else { super.draw(dirtyRect); return }
        let dot = NSBezierPath(ovalIn: CGRect(x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2,
                                                width: diameter, height: diameter))
        swatch.setFill()
        dot.fill()
        NSColor.white.withAlphaComponent(0.25).setStroke()
        dot.stroke()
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
    private weak var canvas: CaptureCanvas?

    init(canvas: CaptureCanvas) {
        self.canvas = canvas
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        for strip in canvas.mode == .recording ? [bar] : [bar, palette] {
            addSubview(strip)
            strip.wantsLayer = true
            strip.layer?.backgroundColor = NSColor(LumenStyle.surface).cgColor
            strip.layer?.cornerRadius = 13
            strip.layer?.cornerCurve = .continuous
            strip.layer?.borderWidth = 0.8
            strip.layer?.borderColor = NSColor.white.withAlphaComponent(0.21).cgColor
            strip.shadow = NSShadow()
            strip.layer?.shadowColor = NSColor.black.cgColor
            strip.layer?.shadowOpacity = 0.32
            strip.layer?.shadowRadius = 9
            strip.layer?.shadowOffset = CGSize(width: 0, height: -3)
        }
        var x: CGFloat = 7
        let unit = min(32, floor((canvas.bounds.width - 230) / 15))
        func button(_ strip: NSView, _ item: Item, _ title: String, _ symbol: String?, _ shortcut: String = "",
                    width: CGFloat? = nil) -> CaptureButton {
            let width = width ?? (item == .copy ? 65 : item == .scroll ? 74 : unit)
            let b = CaptureButton(frame: CGRect(x: x, y: 6, width: width, height: 30))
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
            let line = NSView(frame: CGRect(x: x + 5, y: 12, width: 1, height: 18))
            line.wantsLayer = true
            line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.20).cgColor
            strip.addSubview(line)
            x += 11
        }
        let grip = NSImageView(frame: CGRect(x: x, y: 10, width: 14, height: 22))
        grip.image = NSImage(systemSymbolName: "circle.grid.3x3.fill", accessibilityDescription: "拖动工具条")
        grip.contentTintColor = NSColor(white: 0.65, alpha: 1)
        grip.toolTip = "拖动工具条"
        bar.addSubview(grip)
        x += 20
        if canvas.mode == .recording {
            let compact = canvas.bounds.width < 680
            let unit: CGFloat = canvas.bounds.width < 530 ? 42 : 52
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
            if tool == .number { b.toolTip = "序号  N · 双击序号添加或编辑批注" }
        }
        separator(bar)
        _ = button(bar, .undo, "撤销", "arrow.uturn.backward", "⌘Z")
        _ = button(bar, .redo, "重做", "arrow.uturn.forward", "⇧⌘Z")
        separator(bar)
        let scroll = button(bar, .scroll, "长截图", "arrow.up.and.down.square", "S")
        scroll.imagePosition = .imageLeading
        scroll.title = "长截图"
        scroll.font = .systemFont(ofSize: 12, weight: .medium)
        _ = button(bar, .pin, "贴到桌面", "pin", "P")
        _ = button(bar, .save, "保存 PNG 到「下载」", "square.and.arrow.down", "⌘S")
        _ = button(bar, .cancel, "取消", "xmark", "Esc")
        x += 4
        let copy = button(bar, .copy, "复制", nil, "↵")
        copy.primary = true
        copy.attributedTitle = NSAttributedString(string: "复制 ↵",
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white])
        bar.setFrameSize(CGSize(width: x + 7, height: 42))
        x = 6
        let names = ["红色", "橙色", "黄色", "绿色", "蓝色", "紫色", "白色", "黑色"]
        for (i, color) in Self.colors.enumerated() {
            button(palette, .color(i), names[i], nil).swatch = color
        }
        separator(palette)
        for width in Self.widths {
            let dot = button(palette, .width(width), "粗细 \(width)", nil)
            dot.swatch = .white
            dot.diameter = CGFloat(width) + 2
        }
        palette.setFrameSize(CGSize(width: x + 6, height: 42))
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
                button.toolTip = marks.hasMarks ? "请在标注前开始长截图" : "长截图  S"
            default: break
            }
            button.refresh()
        }
        palette.isHidden = canvas.mode == .recording || (tool == .select && !marks.hasSelection) || tool == .mosaic
        let limits = canvas.usable.insetBy(dx: 10, dy: 10)
        let extra: CGFloat = palette.isHidden ? 0 : 48
        let height = bar.frame.height + extra
        let below = rect.minY - 12 - height >= limits.minY
        let above = !below && rect.maxY + 12 + height <= limits.maxY
        let y = below ? rect.minY - 12 - height : above ? rect.maxY + 12 : limits.minY
        let point = manual ?? (canvas.isLongImage || (canvas.mode == .recording && rect == canvas.bounds)
            ? CGPoint(x: limits.midX - bar.frame.width / 2, y: limits.minY)
            : CGPoint(x: rect.maxX - bar.frame.width, y: y))
        let x = min(max(limits.minX, point.x), limits.maxX - bar.frame.width)
        frame = CGRect(x: x, y: min(max(limits.minY, point.y), limits.maxY - height),
                       width: bar.frame.width, height: height)
        bar.setFrameOrigin(CGPoint(x: 0, y: below ? extra : 0))
        palette.setFrameOrigin(CGPoint(x: 0, y: below ? 0 : 48))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point), hit !== self else { return nil }
        return hit is NSButton ? hit : self
    }

    override func mouseDown(with event: NSEvent) { offset = convert(event.locationInWindow, from: nil) }
    override func mouseDragged(with event: NSEvent) {
        guard let offset, let canvas else { return }
        manual = CGPoint(x: event.locationInWindow.x - offset.x, y: event.locationInWindow.y - offset.y)
        place(by: canvas.selection ?? canvas.bounds)
    }
}
