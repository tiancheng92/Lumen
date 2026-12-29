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
    var secondary = false { didSet { refresh() } }
    var recordingAccent = false { didSet { refresh() } }
    private var hovered = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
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
        let isPaletteSample = swatch != nil || strokeWidth != nil
        let active = primary || (selected && !isPaletteSample)
        let baseFill: NSColor
        if primary {
            baseFill = LumenStyle.primaryBlue
        } else if active {
            baseFill = LumenStyle.primaryBlue.withAlphaComponent(0.92)
        } else if strokeWidth != nil && selected {
            baseFill = LumenStyle.blue.withAlphaComponent(0.22)
        } else if secondary || (image == nil && !title.isEmpty && !isPaletteSample) {
            baseFill = NSColor.white.withAlphaComponent(0.075)
        } else {
            baseFill = .clear
        }
        let background: NSColor
        if hovered && isEnabled {
            if baseFill == .clear {
                background = NSColor.white.withAlphaComponent(0.11)
            } else {
                background = baseFill.blended(withFraction: active ? 0.10 : 0.12, of: .white) ?? baseFill
            }
        } else {
            background = baseFill
        }
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer {
            let fade = CABasicAnimation(keyPath: "backgroundColor")
            fade.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            fade.toValue = background.cgColor
            fade.duration = 0.11
            layer.add(fade, forKey: "hover")
        } else { layer?.removeAnimation(forKey: "hover") }
        layer?.backgroundColor = background.cgColor
        if primary || active {
            layer?.borderWidth = 0.9
            layer?.borderColor = NSColor.white.withAlphaComponent(0.26).cgColor
        } else if strokeWidth != nil && selected {
            layer?.borderWidth = 1.0
            layer?.borderColor = LumenStyle.blue.withAlphaComponent(0.85).cgColor
        } else if secondary || (image == nil && !title.isEmpty && !isPaletteSample) {
            layer?.borderWidth = 0.7
            layer?.borderColor = NSColor.white.withAlphaComponent(hovered && isEnabled ? 0.22 : 0.13).cgColor
        } else {
            layer?.borderWidth = 0
        }
        contentTintColor = .white
        alphaValue = isEnabled ? 1 : 0.48
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if primary, let ctx = NSGraphicsContext.current?.cgContext {
            let clip = CaptureChrome.continuousPath(in: bounds, radius: 9)
            ctx.saveGState()
            ctx.addPath(clip)
            ctx.clip()
            let cs = CGColorSpaceCreateDeviceRGB()
            let colors: [CGColor] = recordingAccent
                ? [NSColor(srgbRed: 0.94, green: 0.26, blue: 0.33, alpha: 1).cgColor,
                   NSColor(srgbRed: 0.78, green: 0.13, blue: 0.22, alpha: 1).cgColor]
                : [CaptureChrome.mint.cgColor,
                   LumenStyle.blue.cgColor,
                   NSColor(srgbRed: 0.71, green: 0.63, blue: 1, alpha: 1).cgColor]
            let locations: [CGFloat] = recordingAccent ? [0, 1] : [0, 0.5, 1]
            if let gradient = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locations) {
                ctx.drawLinearGradient(gradient,
                                       start: CGPoint(x: bounds.minX, y: bounds.maxY),
                                       end: CGPoint(x: bounds.maxX, y: bounds.minY), options: [])
            }
            if !recordingAccent {
                ctx.setFillColor(NSColor(srgbRed: 0, green: 0.07, blue: 0.58, alpha: 0.51).cgColor)
                ctx.fill(bounds)
            }
            if hovered && isEnabled {
                ctx.setFillColor(NSColor.white.withAlphaComponent(0.08).cgColor)
                ctx.fill(bounds)
            }
            ctx.restoreGState()
        }
        if let width = strokeWidth {
            let diameter = switch width {
            case ..<2: CGFloat(4)
            case ..<5: CGFloat(6.5)
            case ..<8: CGFloat(9.5)
            default: CGFloat(13)
            }
            let dot = CGRect(x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2,
                             width: diameter, height: diameter)
            NSColor.white.withAlphaComponent(selected ? 1 : 0.85).setFill()
            NSBezierPath(ovalIn: dot).fill()
            return
        }
        guard let swatch else {
            super.draw(dirtyRect)
            if isHighlighted, isEnabled, let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.addPath(CaptureChrome.continuousPath(in: bounds, radius: 9))
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.16).cgColor)
                ctx.fillPath()
                ctx.restoreGState()
            }
            return
        }
        let radius = min(7.5, bounds.width / 2 - 5.5)
        let rect = CGRect(x: bounds.midX - radius, y: bounds.midY - radius, width: 2 * radius, height: 2 * radius)
        let dot = NSBezierPath(ovalIn: rect)
        swatch.setFill()
        dot.fill()
        NSColor.white.withAlphaComponent(swatch == .black ? 0.50 : 0.30).setStroke()
        dot.lineWidth = 0.9
        dot.stroke()
        if selected {
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: -2.8, dy: -2.8))
            ring.lineWidth = 1.8
            NSColor.white.setStroke()
            ring.stroke()
        }
    }
}

private final class CaptureGripView: NSView {
    private var hovered = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "拖动工具条"
        setAccessibilityLabel("拖动工具条")
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.openHand.set() }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(hovered ? 0.72 : 0.34).setFill()
        let cols: [CGFloat] = [bounds.midX - 2.6, bounds.midX + 2.6]
        let rows: [CGFloat] = [bounds.midY - 5, bounds.midY, bounds.midY + 5]
        for x in cols {
            for y in rows {
                NSBezierPath(ovalIn: CGRect(x: x - 1.15, y: y - 1.15, width: 2.3, height: 2.3)).fill()
            }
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

    private let bar = CaptureGlassView(cornerRadius: 16, surfaceAlpha: 0.80)
    private let palette = CaptureGlassView(cornerRadius: 14, surfaceAlpha: 0.80)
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
        addSubview(bar)
        if canvas.mode != .recording {
            addSubview(palette)
        }
    }

    private func layoutButtons(width: CGFloat, recording: Bool) {
        available = width
        bar.clearContent()
        palette.clearContent()
        buttons.removeAll()
        actions.removeAll()
        // Keep at least 28 pt per icon before wrapping the action group.
        let compact = !recording && width < 15 * 28 + 232
        let unit = min(34, floor(compact ? (width - 48) / 10 : (width - 232) / 15))
        let shortLabels = compact && unit < 28
        let scrollWidth: CGFloat = shortLabels ? unit : 77
        let copyWidth: CGFloat = shortLabels ? 48 : 75
        var x: CGFloat = 7
        var y: CGFloat = recording ? 6 : compact ? 43 : 7
        func button(_ container: NSView, _ item: Item, _ title: String, _ symbol: String?, _ shortcut: String = "",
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
            container.addSubview(b)
            x += width
            return b
        }
        func separator(_ container: NSView) {
            let line = NSView(frame: CGRect(x: x + (recording ? 5 : 7), y: y + (recording ? 6 : 7), width: 0.8, height: 18))
            line.wantsLayer = true
            line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
            container.addSubview(line)
            x += recording ? 11 : 14
        }
        let grip = CaptureGripView(frame: CGRect(x: x, y: y + (recording ? 4 : 5), width: 14, height: 22))
        bar.addSubview(grip)
        x += 18
        if recording {
            let compact = width < 670
            let unit: CGFloat = width < 510 ? 42 : 52
            let groupStartX = x
            let labels: [(Item, String, String, CGFloat)] = [
                (.application, "应用", "", unit + 14), (.region, "区域", "", unit), (.display, "全屏", "F", unit),
                (.systemAudio, "系统声音", "", compact ? 32 : 96), (.microphone, "麦克风", "", compact ? 32 : 82),
                (.showKeys, "按键", "", compact ? 32 : 70),
                (.cancel, "取消", "Esc", unit), (.record, "开始录制", "↵", compact ? 100 : 108)
            ]
            // Recessed track behind the target mode segmented group.
            let targetTrack = NSView(frame: CGRect(x: groupStartX - 2, y: y - 2, width: unit * 3 + 26, height: 34))
            targetTrack.wantsLayer = true
            targetTrack.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.24).cgColor
            targetTrack.layer?.cornerRadius = 11
            targetTrack.layer?.cornerCurve = .continuous
            targetTrack.layer?.borderWidth = 0.6
            targetTrack.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
            bar.addSubview(targetTrack)

            for (item, title, shortcut, width) in labels {
                if item == .systemAudio || item == .cancel { separator(bar) }
                let b = button(bar, item, title, nil, shortcut, width: width)
                b.primary = item == .record
                b.recordingAccent = item == .record
                b.secondary = item == .systemAudio || item == .microphone || item == .showKeys || item == .cancel
                if b.primary { b.isEnabled = false }
                b.attributedTitle = NSAttributedString(string: b.primary ? "\(title) ↵" : title,
                    attributes: [.font: NSFont.systemFont(ofSize: 13, weight: b.primary ? .semibold : .medium),
                                 .foregroundColor: NSColor.white])
                if item == .application {
                    b.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
                        .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
                    b.imagePosition = .imageTrailing
                } else if item == .record {
                    b.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: nil)?
                        .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
                    b.imagePosition = .imageLeading
                } else if item == .systemAudio || item == .microphone || item == .showKeys {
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
        scroll.image = NSImage(systemSymbolName: "arrow.up.and.down.square", accessibilityDescription: "长截图")?
            .withSymbolConfiguration(.init(pointSize: 13.5, weight: .medium))
        scroll.attributedTitle = NSAttributedString(string: "长截图",
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white])
        scroll.imagePosition = shortLabels ? .imageOnly : .imageLeading
        scroll.imageHugsTitle = true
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
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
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
