import AppKit
import Carbon.HIToolbox

struct ScreenAnnotateModel: Equatable, Sendable {
    enum Tool: String, CaseIterable, Sendable {
        case pen
        case laser
        case arrow
        case rectangle
        case highlighter

        var title: String {
            switch self {
            case .pen: "画笔"
            case .laser: "激光笔"
            case .arrow: "箭头"
            case .rectangle: "矩形"
            case .highlighter: "荧光笔"
            }
        }

        var symbol: String {
            switch self {
            case .pen: "pencil.tip"
            case .laser: "wand.and.rays"
            case .arrow: "arrow.up.right"
            case .rectangle: "rectangle"
            case .highlighter: "highlighter"
            }
        }

        var shortcutKey: String {
            switch self {
            case .pen: "B"
            case .laser: "L"
            case .arrow: "A"
            case .rectangle: "R"
            case .highlighter: "H"
            }
        }
    }

    struct Stroke: Equatable, Sendable {
        let screenID: UInt32
        let tool: Tool
        var points: [CGPoint]
        let colorIndex: Int
        let lineWidth: CGFloat
        var createdAt: TimeInterval
    }

    static let laserLifetime: TimeInterval = 1.25
    static let strokeWidths: [CGFloat] = [1.8, 4.5, 8.0]

    var tool: Tool = .pen
    var colorIndex: Int = 0
    var widthIndex: Int = 1
    var passThrough: Bool = false
    private(set) var strokes: [Stroke] = []
    private(set) var redoStack: [Stroke] = []
    private(set) var lasers: [Stroke] = []

    var currentWidth: CGFloat {
        Self.strokeWidths.indices.contains(widthIndex) ? Self.strokeWidths[widthIndex] : Self.strokeWidths[1]
    }

    var canUndo: Bool { !strokes.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var hasAnnotations: Bool { !strokes.isEmpty || !lasers.isEmpty }

    mutating func addStroke(_ stroke: Stroke) {
        guard !stroke.points.isEmpty else { return }
        if stroke.tool == .laser {
            lasers.append(stroke)
        } else {
            strokes.append(stroke)
            redoStack.removeAll()
        }
    }

    @discardableResult
    mutating func undo() -> Bool {
        guard let last = strokes.popLast() else { return false }
        redoStack.append(last)
        return true
    }

    @discardableResult
    mutating func redo() -> Bool {
        guard let item = redoStack.popLast() else { return false }
        strokes.append(item)
        return true
    }

    mutating func clear() {
        strokes.removeAll()
        redoStack.removeAll()
        lasers.removeAll()
    }

    @discardableResult
    mutating func pruneLasers(at now: TimeInterval) -> Bool {
        let before = lasers.count
        lasers.removeAll { now - $0.createdAt >= Self.laserLifetime }
        return !lasers.isEmpty || lasers.count != before
    }

    static func laserOpacity(age: TimeInterval) -> CGFloat {
        guard age >= 0 else { return 1 }
        if age >= laserLifetime { return 0 }
        let hold: TimeInterval = 0.35
        if age <= hold { return 1 }
        let t = (age - hold) / (laserLifetime - hold)
        return CGFloat(max(0, 1 - t * t))
    }

    static func normalizedRect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }
}

@MainActor @Observable
final class ScreenAnnotateController {
    static let shared = ScreenAnnotateController()

    static let palette: [NSColor] = [
        NSColor(srgbRed: 0.98, green: 0.29, blue: 0.34, alpha: 1), // Coral Red
        NSColor(srgbRed: 0.25, green: 0.68, blue: 1.00, alpha: 1), // Luminous Sky
        NSColor(srgbRed: 0.20, green: 0.86, blue: 0.56, alpha: 1), // Emerald Mint
        NSColor(srgbRed: 1.00, green: 0.78, blue: 0.22, alpha: 1), // Amber Gold
        NSColor(srgbRed: 0.72, green: 0.48, blue: 1.00, alpha: 1), // Soft Violet
        NSColor(srgbRed: 0.98, green: 0.98, blue: 1.00, alpha: 1)  // Crisp White
    ]

    @ObservationIgnored var onStateChange: (() -> Void)?
    private(set) var isActive = false
    @ObservationIgnored private(set) var model = ScreenAnnotateModel()
    @ObservationIgnored private var panels: [ScreenAnnotateOverlayPanel] = []
    @ObservationIgnored private var hud: ScreenAnnotateHUDPanel?
    @ObservationIgnored private var laserTimer: Timer?
    @ObservationIgnored private var activeStrokes: [UInt32: ScreenAnnotateModel.Stroke] = [:]
    @ObservationIgnored private var previousApp: NSRunningApplication?
    @ObservationIgnored private var appObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []

    var passThrough: Bool { model.passThrough }

    func toggle(returningTo target: NSRunningApplication? = nil) {
        if isActive { stop() } else { start(returningTo: target) }
    }

    func start(returningTo target: NSRunningApplication? = nil) {
        if isActive {
            if model.passThrough { setPassThrough(false) }
            else { focusCanvasUnderMouse() }
            return
        }
        if ScreenshotController.shared.isActive {
            ScreenshotController.shared.cancel()
        }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        if let target, target != .current {
            previousApp = target
        } else {
            let front = NSWorkspace.shared.frontmostApplication
            previousApp = front == .current ? nil : front
        }

        model = ScreenAnnotateModel()
        activeStrokes.removeAll()

        let baseLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        let hudLevel = NSWindow.Level(rawValue: baseLevel.rawValue + 2)

        panels = screens.enumerated().map { idx, screen in
            let screenID = Self.screenID(for: screen, fallback: UInt32(idx + 1))
            let panel = ScreenAnnotateOverlayPanel(screen: screen, screenID: screenID, level: baseLevel, controller: self)
            panel.orderFrontRegardless()
            return panel
        }

        let targetScreen = screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? screens[0]
        let hudPanel = ScreenAnnotateHUDPanel(on: targetScreen, level: hudLevel, controller: self)
        hudPanel.orderFrontRegardless()
        hud = hudPanel
        isActive = true

        appObservers = [
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            },
            NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isActive, !self.model.passThrough else { return }
                    // Auto-switch to pass-through so the newly active app is never blocked by the overlay.
                    self.setPassThrough(true, activatePrevious: false)
                }
            }
        ]
        workspaceObservers = [
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            }
        ]

        NSApp.activate()
        focusCanvasUnderMouse()
        hud?.refresh()
        onStateChange?()
    }

    func stop() {
        guard isActive || hud != nil || !panels.isEmpty else { return }
        laserTimer?.invalidate()
        laserTimer = nil
        for token in appObservers { NotificationCenter.default.removeObserver(token) }
        appObservers.removeAll()
        for token in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        workspaceObservers.removeAll()
        activeStrokes.removeAll()
        model.clear()
        for panel in panels {
            panel.orderOut(nil)
            panel.contentView = nil
        }
        panels.removeAll()
        hud?.orderOut(nil)
        hud?.contentView = nil
        hud = nil
        isActive = false
        if let previousApp, !previousApp.isTerminated {
            previousApp.activate()
        }
        previousApp = nil
        onStateChange?()
    }

    func selectTool(_ tool: ScreenAnnotateModel.Tool) {
        model.tool = tool
        if model.passThrough {
            setPassThrough(false)
        } else {
            NSApp.activate()
            focusCanvasUnderMouse()
            hud?.refresh()
            redrawAll()
        }
    }

    func selectColor(_ index: Int) {
        guard Self.palette.indices.contains(index) else { return }
        model.colorIndex = index
        hud?.refresh()
    }

    func selectWidth(_ index: Int) {
        guard ScreenAnnotateModel.strokeWidths.indices.contains(index) else { return }
        model.widthIndex = index
        hud?.refresh()
    }

    func togglePassThrough() {
        setPassThrough(!model.passThrough)
    }

    func setPassThrough(_ enabled: Bool, activatePrevious: Bool = true) {
        guard model.passThrough != enabled else { return }
        model.passThrough = enabled
        activeStrokes.removeAll()
        for panel in panels {
            panel.setPassThrough(enabled)
            if let content = panel.contentView {
                panel.invalidateCursorRects(for: content)
            }
        }
        if enabled {
            if activatePrevious, let previousApp, !previousApp.isTerminated {
                previousApp.activate()
            }
        } else {
            NSApp.activate()
            focusCanvasUnderMouse()
        }
        hud?.refresh()
        redrawAll()
    }

    func undo() {
        if model.undo() {
            hud?.refresh()
            redrawAll()
        }
    }

    func redo() {
        if model.redo() {
            hud?.refresh()
            redrawAll()
        }
    }

    func clear() {
        activeStrokes.removeAll()
        model.clear()
        stopLaserTimerIfIdle()
        hud?.refresh()
        redrawAll()
    }

    // MARK: - Drawing Callbacks from Overlay Canvases

    func beginStroke(screenID: UInt32, at point: CGPoint) {
        guard !model.passThrough else { return }
        let stroke = ScreenAnnotateModel.Stroke(
            screenID: screenID,
            tool: model.tool,
            points: [point],
            colorIndex: model.colorIndex,
            lineWidth: model.currentWidth,
            createdAt: ProcessInfo.processInfo.systemUptime
        )
        activeStrokes[screenID] = stroke
        if stroke.tool == .laser { ensureLaserTimer() }
        redraw(screenID: screenID)
    }

    func continueStroke(screenID: UInt32, to point: CGPoint) {
        guard var stroke = activeStrokes[screenID] else { return }
        switch stroke.tool {
        case .arrow, .rectangle:
            if stroke.points.count == 1 {
                stroke.points.append(point)
            } else {
                stroke.points[1] = point
            }
        case .pen, .highlighter, .laser:
            if let last = stroke.points.last, hypot(point.x - last.x, point.y - last.y) < 1.5 {
                return
            }
            stroke.points.append(point)
            if stroke.tool == .laser {
                stroke.createdAt = ProcessInfo.processInfo.systemUptime
            }
        }
        activeStrokes[screenID] = stroke
        redraw(screenID: screenID)
    }

    func endStroke(screenID: UInt32) {
        guard var stroke = activeStrokes.removeValue(forKey: screenID) else { return }
        if stroke.tool == .laser {
            stroke.createdAt = ProcessInfo.processInfo.systemUptime
        }
        if stroke.points.count == 1 {
            // Allow single clicks to draw a neat dot for pen/highlighter/laser.
            if stroke.tool == .arrow || stroke.tool == .rectangle {
                redraw(screenID: screenID)
                return
            }
        }
        model.addStroke(stroke)
        if stroke.tool == .laser { ensureLaserTimer() }
        hud?.refresh()
        redraw(screenID: screenID)
    }

    func activeStroke(for screenID: UInt32) -> ScreenAnnotateModel.Stroke? {
        activeStrokes[screenID]
    }

    func handleKeyEvent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if event.keyCode == UInt16(kVK_Escape) {
            stop()
            return true
        }
        if event.keyCode == UInt16(kVK_Tab) && flags.isEmpty {
            togglePassThrough()
            return true
        }
        if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "z" {
            undo()
            return true
        }
        if flags == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "z" {
            redo()
            return true
        }
        guard flags.isEmpty, let char = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch char {
        case "b": selectTool(.pen); return true
        case "l": selectTool(.laser); return true
        case "a": selectTool(.arrow); return true
        case "r": selectTool(.rectangle); return true
        case "h": selectTool(.highlighter); return true
        case "c": clear(); return true
        case "1": selectColor(0); return true
        case "2": selectColor(1); return true
        case "3": selectColor(2); return true
        case "4": selectColor(3); return true
        case "5": selectColor(4); return true
        case "6": selectColor(5); return true
        default: return false
        }
    }

    private func focusCanvasUnderMouse() {
        let underMouse = panels.first { $0.frame.contains(NSEvent.mouseLocation) }
        (underMouse ?? panels.first)?.makeKeyAndOrderFront(nil)
    }

    private func redrawAll() {
        for panel in panels { panel.contentView?.needsDisplay = true }
    }

    private func redraw(screenID: UInt32) {
        for panel in panels where panel.screenID == screenID {
            panel.contentView?.needsDisplay = true
        }
    }

    private func ensureLaserTimer() {
        guard laserTimer == nil else { return }
        laserTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickLasers()
            }
        }
    }

    private func tickLasers() {
        let hadLasers = !model.lasers.isEmpty
        let now = ProcessInfo.processInfo.systemUptime
        let changed = model.pruneLasers(at: now)
        if changed || activeStrokes.values.contains(where: { $0.tool == .laser }) {
            redrawAll()
        }
        if hadLasers && model.lasers.isEmpty {
            hud?.refresh()
        }
        stopLaserTimerIfIdle()
    }

    private func stopLaserTimerIfIdle() {
        let hasActiveLaser = activeStrokes.values.contains { $0.tool == .laser }
        if model.lasers.isEmpty && !hasActiveLaser {
            laserTimer?.invalidate()
            laserTimer = nil
        }
    }

    private static func screenID(for screen: NSScreen, fallback: UInt32) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? fallback
    }
}

private final class ScreenAnnotateOverlayPanel: NSPanel {
    let screenID: UInt32
    private var passThrough = false

    init(screen: NSScreen, screenID: UInt32, level: NSWindow.Level, controller: ScreenAnnotateController) {
        self.screenID = screenID
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        self.level = level
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let canvas = ScreenAnnotateCanvas(frame: CGRect(origin: .zero, size: screen.frame.size),
                                          screenID: screenID, controller: controller)
        contentView = canvas
    }

    override var canBecomeKey: Bool { !passThrough }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    func setPassThrough(_ enabled: Bool) {
        passThrough = enabled
        ignoresMouseEvents = enabled
        if enabled { resignKey() }
    }
}

private final class ScreenAnnotateCanvas: NSView {
    private let screenID: UInt32
    private unowned let controller: ScreenAnnotateController

    init(frame: NSRect, screenID: UInt32, controller: ScreenAnnotateController) {
        self.screenID = screenID
        self.controller = controller
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        if !controller.passThrough {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if !NSApp.isActive { NSApp.activate() }
        window?.makeKey()
        let point = convert(event.locationInWindow, from: nil)
        controller.beginStroke(screenID: screenID, at: point)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        controller.continueStroke(screenID: screenID, to: point)
    }

    override func mouseUp(with event: NSEvent) {
        controller.endStroke(screenID: screenID)
    }

    override func keyDown(with event: NSEvent) {
        if !controller.handleKeyEvent(event) {
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        controller.handleKeyEvent(event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // Subtle luminous perimeter cue when actively capturing mouse for drawing.
        if !controller.passThrough {
            ctx.saveGState()
            let inset = bounds.insetBy(dx: 1.5, dy: 1.5)
            ctx.setStrokeColor(LumenStyle.blue.withAlphaComponent(0.45).cgColor)
            ctx.setLineWidth(3)
            ctx.stroke(inset)
            ctx.restoreGState()
        }

        let now = ProcessInfo.processInfo.systemUptime
        for stroke in controller.model.strokes where stroke.screenID == screenID {
            drawStroke(stroke, in: ctx, opacity: 1)
        }
        for laser in controller.model.lasers where laser.screenID == screenID {
            let alpha = ScreenAnnotateModel.laserOpacity(age: now - laser.createdAt)
            if alpha > 0.01 {
                drawStroke(laser, in: ctx, opacity: alpha)
            }
        }
        if let active = controller.activeStroke(for: screenID) {
            drawStroke(active, in: ctx, opacity: 1)
        }
    }

    private func drawStroke(_ stroke: ScreenAnnotateModel.Stroke, in ctx: CGContext, opacity: CGFloat) {
        let color = ScreenAnnotateController.palette.indices.contains(stroke.colorIndex)
            ? ScreenAnnotateController.palette[stroke.colorIndex]
            : ScreenAnnotateController.palette[0]

        switch stroke.tool {
        case .pen:
            ctx.saveGState()
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.setLineWidth(stroke.lineWidth)
            ctx.setStrokeColor(color.withAlphaComponent(opacity).cgColor)
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3,
                          color: NSColor.black.withAlphaComponent(0.32 * opacity).cgColor)
            strokeSmoothPath(stroke.points, in: ctx, dotRadius: stroke.lineWidth / 2, fillColor: color.withAlphaComponent(opacity))
            ctx.restoreGState()

        case .highlighter:
            ctx.saveGState()
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let width = stroke.lineWidth * 3.8
            ctx.setLineWidth(width)
            let hiColor = color.withAlphaComponent(0.36 * opacity)
            ctx.setStrokeColor(hiColor.cgColor)
            strokeSmoothPath(stroke.points, in: ctx, dotRadius: width / 2, fillColor: hiColor)
            ctx.restoreGState()

        case .laser:
            ctx.saveGState()
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            // Outer halo
            ctx.setLineWidth(stroke.lineWidth * 3.6)
            ctx.setStrokeColor(color.withAlphaComponent(0.24 * opacity).cgColor)
            strokeSmoothPath(stroke.points, in: ctx, dotRadius: stroke.lineWidth * 1.8, fillColor: color.withAlphaComponent(0.24 * opacity))
            // Mid glow
            ctx.setLineWidth(stroke.lineWidth * 1.9)
            ctx.setStrokeColor(color.withAlphaComponent(0.62 * opacity).cgColor)
            strokeSmoothPath(stroke.points, in: ctx, dotRadius: stroke.lineWidth * 0.95, fillColor: color.withAlphaComponent(0.62 * opacity))
            // Hot core
            ctx.setLineWidth(max(2, stroke.lineWidth * 0.72))
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.96 * opacity).cgColor)
            strokeSmoothPath(stroke.points, in: ctx, dotRadius: max(1.5, stroke.lineWidth * 0.45), fillColor: NSColor.white.withAlphaComponent(0.96 * opacity))
            ctx.restoreGState()

        case .rectangle:
            guard stroke.points.count >= 2 else { return }
            let rect = ScreenAnnotateModel.normalizedRect(from: stroke.points[0], to: stroke.points[1])
            guard rect.width >= 1 || rect.height >= 1 else { return }
            ctx.saveGState()
            ctx.setStrokeColor(color.withAlphaComponent(opacity).cgColor)
            ctx.setLineWidth(stroke.lineWidth)
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 4,
                          color: NSColor.black.withAlphaComponent(0.35 * opacity).cgColor)
            let path = CaptureChrome.continuousPath(in: rect, radius: min(8, min(rect.width, rect.height) / 4))
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()

        case .arrow:
            guard stroke.points.count >= 2 else { return }
            let start = stroke.points[0]
            let end = stroke.points[1]
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length >= 2 else { return }
            let angle = atan2(dy, dx)
            let headLength = min(length, max(14, stroke.lineWidth * 4.2))
            let headAngle: CGFloat = .pi / 6.5
            let wing1 = CGPoint(
                x: end.x - headLength * cos(angle - headAngle),
                y: end.y - headLength * sin(angle - headAngle)
            )
            let wing2 = CGPoint(
                x: end.x - headLength * cos(angle + headAngle),
                y: end.y - headLength * sin(angle + headAngle)
            )
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 4,
                          color: NSColor.black.withAlphaComponent(0.35 * opacity).cgColor)
            ctx.setStrokeColor(color.withAlphaComponent(opacity).cgColor)
            ctx.setFillColor(color.withAlphaComponent(opacity).cgColor)
            ctx.setLineCap(.round)
            ctx.setLineWidth(stroke.lineWidth)
            if length > headLength * 0.65 {
                let shaftEnd = CGPoint(
                    x: end.x - cos(angle) * headLength * 0.65,
                    y: end.y - sin(angle) * headLength * 0.65
                )
                ctx.move(to: start)
                ctx.addLine(to: shaftEnd)
                ctx.strokePath()
            }

            ctx.move(to: end)
            ctx.addLine(to: wing1)
            ctx.addLine(to: wing2)
            ctx.closePath()
            ctx.fillPath()
            ctx.restoreGState()
        }
    }

    private func strokeSmoothPath(_ points: [CGPoint], in ctx: CGContext, dotRadius: CGFloat, fillColor: NSColor) {
        guard let first = points.first else { return }
        if points.count == 1 {
            ctx.setFillColor(fillColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: first.x - dotRadius, y: first.y - dotRadius,
                                       width: dotRadius * 2, height: dotRadius * 2))
            return
        }
        ctx.beginPath()
        ctx.move(to: first)
        if points.count == 2 {
            ctx.addLine(to: points[1])
        } else {
            for idx in 1..<(points.count - 1) {
                let mid = CGPoint(
                    x: (points[idx].x + points[idx + 1].x) / 2,
                    y: (points[idx].y + points[idx + 1].y) / 2
                )
                ctx.addQuadCurve(to: mid, control: points[idx])
            }
            ctx.addLine(to: points[points.count - 1])
        }
        ctx.strokePath()
    }
}

private final class ScreenAnnotateHUDPanel: NSPanel {
    private let hudView: ScreenAnnotateHUDView

    init(on screen: NSScreen, level: NSWindow.Level, controller: ScreenAnnotateController) {
        let size = ScreenAnnotateHUDView.preferredSize
        let visible = screen.visibleFrame
        let origin = CGPoint(
            x: floor(visible.midX - size.width / 2),
            y: floor(visible.minY + 24)
        )
        hudView = ScreenAnnotateHUDView(frame: CGRect(origin: .zero, size: size), controller: controller)
        super.init(contentRect: CGRect(origin: origin, size: size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        self.level = level
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = hudView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func refresh() {
        hudView.refresh()
    }
}

private final class ScreenAnnotateHUDView: NSView {
    static let preferredSize = CGSize(width: 702, height: 48)

    private unowned let controller: ScreenAnnotateController
    private let glass = CaptureGlassView(cornerRadius: 15, surfaceAlpha: 0.86)
    private var toolButtons: [ScreenAnnotateModel.Tool: CaptureButton] = [:]
    private var colorButtons: [CaptureButton] = []
    private var widthButtons: [CaptureButton] = []
    private let undoButton = CaptureButton()
    private let clearButton = CaptureButton()
    private let modeButton = CaptureButton()
    private let closeButton = CaptureButton()

    init(frame: NSRect, controller: ScreenAnnotateController) {
        self.controller = controller
        super.init(frame: frame)
        wantsLayer = true
        glass.frame = bounds
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
        buildControls()
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    private func buildControls() {
        var x: CGFloat = 10
        let cy: CGFloat = 8
        let btnSize: CGFloat = 32

        // Drag handle indicator
        let grip = NSImageView(frame: CGRect(x: x, y: 15, width: 14, height: 18))
        grip.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: "拖动工具栏")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        grip.contentTintColor = NSColor.white.withAlphaComponent(0.38)
        glass.addSubview(grip)
        x += 18

        // Tools
        for tool in ScreenAnnotateModel.Tool.allCases {
            let btn = CaptureButton(frame: CGRect(x: x, y: cy, width: btnSize, height: btnSize))
            btn.image = NSImage(systemSymbolName: tool.symbol, accessibilityDescription: tool.title)?
                .withSymbolConfiguration(.init(pointSize: 13.5, weight: .medium))
            btn.imagePosition = .imageOnly
            btn.toolTip = "\(tool.title) (\(tool.shortcutKey))"
            btn.target = self
            btn.action = #selector(toolClicked(_:))
            btn.tag = ScreenAnnotateModel.Tool.allCases.firstIndex(of: tool) ?? 0
            glass.addSubview(btn)
            toolButtons[tool] = btn
            x += btnSize + 3
        }

        x += 4
        addDivider(at: x)
        x += 9

        // Colors
        for (idx, color) in ScreenAnnotateController.palette.enumerated() {
            let btn = CaptureButton(frame: CGRect(x: x, y: cy + 2, width: 26, height: 28))
            btn.swatch = color
            btn.tag = idx
            btn.target = self
            btn.action = #selector(colorClicked(_:))
            btn.toolTip = "颜色 \(idx + 1)"
            glass.addSubview(btn)
            colorButtons.append(btn)
            x += 27
        }

        x += 4
        addDivider(at: x)
        x += 9

        // Stroke widths
        for (idx, width) in ScreenAnnotateModel.strokeWidths.enumerated() {
            let btn = CaptureButton(frame: CGRect(x: x, y: cy + 2, width: 24, height: 28))
            btn.strokeWidth = width
            btn.tag = idx
            btn.target = self
            btn.action = #selector(widthClicked(_:))
            btn.toolTip = idx == 0 ? "细笔触" : idx == 1 ? "中笔触" : "粗笔触"
            glass.addSubview(btn)
            widthButtons.append(btn)
            x += 26
        }

        x += 4
        addDivider(at: x)
        x += 9

        // Undo
        undoButton.frame = CGRect(x: x, y: cy, width: btnSize, height: btnSize)
        undoButton.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: "撤销")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        undoButton.imagePosition = .imageOnly
        undoButton.toolTip = "撤销 (⌘Z)"
        undoButton.target = self
        undoButton.action = #selector(undoClicked)
        glass.addSubview(undoButton)
        x += btnSize + 3

        // Clear
        clearButton.frame = CGRect(x: x, y: cy, width: btnSize, height: btnSize)
        clearButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "清屏")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        clearButton.imagePosition = .imageOnly
        clearButton.toolTip = "清空画布 (C)"
        clearButton.target = self
        clearButton.action = #selector(clearClicked)
        glass.addSubview(clearButton)
        x += btnSize + 6

        // Pass-through toggle
        modeButton.frame = CGRect(x: x, y: cy, width: 78, height: btnSize)
        modeButton.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        modeButton.secondary = true
        modeButton.toolTip = "切换绘制 / 鼠标穿透模式 (Tab)"
        modeButton.target = self
        modeButton.action = #selector(modeClicked)
        glass.addSubview(modeButton)
        x += 84

        // Close
        closeButton.frame = CGRect(x: x, y: cy, width: 52, height: btnSize)
        closeButton.title = "退出"
        closeButton.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        closeButton.primary = true
        closeButton.recordingAccent = true
        closeButton.toolTip = "退出桌面画笔 (Esc)"
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        glass.addSubview(closeButton)
    }

    private func addDivider(at x: CGFloat) {
        let sep = NSView(frame: CGRect(x: x, y: 12, width: 1, height: 24))
        sep.wantsLayer = true
        sep.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        glass.addSubview(sep)
    }

    func refresh() {
        let model = controller.model
        for (tool, btn) in toolButtons {
            btn.selected = !model.passThrough && model.tool == tool
        }
        for (idx, btn) in colorButtons.enumerated() {
            btn.selected = model.colorIndex == idx
        }
        for (idx, btn) in widthButtons.enumerated() {
            btn.selected = model.widthIndex == idx
        }
        undoButton.isEnabled = model.canUndo
        clearButton.isEnabled = model.hasAnnotations
        if model.passThrough {
            modeButton.title = "继续绘制"
            modeButton.primary = true
            modeButton.recordingAccent = false
        } else {
            modeButton.title = "穿透点击"
            modeButton.primary = false
            modeButton.secondary = true
        }
        modeButton.refresh()
    }

    @objc private func toolClicked(_ sender: NSButton) {
        let all = ScreenAnnotateModel.Tool.allCases
        guard all.indices.contains(sender.tag) else { return }
        controller.selectTool(all[sender.tag])
    }

    @objc private func colorClicked(_ sender: NSButton) {
        controller.selectColor(sender.tag)
    }

    @objc private func widthClicked(_ sender: NSButton) {
        controller.selectWidth(sender.tag)
    }

    @objc private func undoClicked() { controller.undo() }
    @objc private func clearClicked() { controller.clear() }
    @objc private func modeClicked() { controller.togglePassThrough() }
    @objc private func closeClicked() { controller.stop() }
}
