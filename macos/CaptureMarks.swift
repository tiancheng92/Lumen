import AppKit

enum CaptureTool: String, CaseIterable {
    case select, rectangle, ellipse, arrow, line, pen, highlight, number, text, mosaic
}

@MainActor
final class CaptureMarks {
    private let image: CGImage
    private let canvas: CGRect
    private var marks = [Mark]()
    private var past = [[Mark]]()
    private var future = [[Mark]]()
    private var gesture: (before: [Mark], start: CGPoint, handle: Handle?)?
    private var selected: Int?

    init(image: CGImage, size: CGSize) {
        self.image = image
        canvas = CGRect(origin: .zero, size: size)
    }

    var canUndo: Bool { !past.isEmpty }
    var hasMarks: Bool { !marks.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var hasSelection: Bool { selected != nil }
    var selectionOrigin: CGPoint? { selected.map { marks[$0].origin } }
    var selectionNumber: Int? { selected.flatMap { marks[$0].number } }
    var selectionText: String? {
        guard let selected, marks[selected].tool == .text || marks[selected].tool == .number else { return nil }
        return marks[selected].text
    }
    var textFont: NSFont { Mark.textFont(width) }
    func notes(in crop: CGRect, editing number: Int? = nil) -> CaptureNotes? {
        guard !marks.isEmpty else { return nil }
        return CaptureNotes(marks, in: crop, editing: number)
    }

    var color = NSColor.systemRed {
        didSet {
            guard let selected, marks[selected].color != color else { return }
            record(marks)
            marks[selected].color = color
        }
    }

    var width: CGFloat = 3 {
        didSet {
            guard let selected, marks[selected].width != width else { return }
            record(marks)
            marks[selected].width = width
        }
    }

    func begin(_ tool: CaptureTool, at point: CGPoint) -> Bool {
        end()
        if tool == .select, let selected, let handle = marks[selected].handle(at: point) {
            gesture = (marks, point, handle)
            return true
        }
        selected = nil
        if tool == .text { return true }
        if (tool == .select || tool == .number), let hit = marks.lastIndex(where: {
            (tool == .select || $0.tool == .number) && $0.contains(point)
        }) {
            color = marks[hit].color
            width = marks[hit].width
            selected = hit
        } else if tool == .select {
            return false
        }
        gesture = (marks, point, nil)
        if selected == nil {
            var mark = Mark(tool: tool, origin: point, color: color, width: width)
            if tool == .number {
                mark.number = (marks.compactMap(\.number).max() ?? 0) + 1
            }
            marks.append(mark)
        }
        return true
    }

    func drag(to point: CGPoint, constrained: Bool) {
        guard let gesture else { return }
        let delta = CGPoint(x: point.x - gesture.start.x, y: point.y - gesture.start.y)
        if let selected {
            let original = gesture.before[selected]
            if let handle = gesture.handle {
                marks[selected].resize(handle, from: original, by: delta, constrained: constrained)
            } else {
                marks[selected].origin = CGPoint(x: original.origin.x + delta.x, y: original.origin.y + delta.y)
            }
        } else if marks.last?.tool == .number {
            marks[marks.count - 1].origin = point
        } else {
            marks[marks.count - 1].extend(to: delta, constrained: constrained)
        }
    }

    func end() {
        guard let gesture else { return }
        self.gesture = nil
        if let selected {
            guard marks[selected].isVisible else { marks[selected] = gesture.before[selected]; return }
            guard marks[selected] != gesture.before[selected] else { return }
        } else if let last = marks.last, !last.isVisible {
            marks.removeLast()
            return
        }
        record(gesture.before)
    }

    func addText(_ text: String, at point: CGPoint) {
        deselect()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        record(marks)
        marks.append(Mark(tool: .text, origin: point, color: color, width: width, text: text))
    }

    func replaceSelectedText(_ text: String) {
        guard let selected, let original = selectionText else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = selectionNumber == nil ? text : trimmed
        guard original != replacement, selectionNumber != nil || !trimmed.isEmpty else { return }
        end()
        record(marks)
        marks[selected].text = replacement
    }

    func deselect() {
        end()
        selected = nil
    }

    func deleteSelection() {
        guard let selected else { return }
        deselect()
        record(marks)
        marks.remove(at: selected)
    }

    private func record(_ before: [Mark]) {
        past.append(before)
        future.removeAll()
    }

    func undo() {
        deselect()
        guard let previous = past.popLast() else { return }
        future.append(marks)
        marks = previous
    }

    func redo() {
        deselect()
        guard let next = future.popLast() else { return }
        past.append(marks)
        marks = next
    }

    private func bitmap(width: Int, height: Int) -> CGContext? {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    // Anchor blocks to the source image so moving a mask never moves the pixels underneath it.
    private lazy var mosaic: CGImage? = {
        let w = Int(ceil(canvas.width / 14)), h = Int(ceil(canvas.height / 14))
        guard let context = bitmap(width: w, height: h) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }()

    func draw(in rect: CGRect, editing: Bool) {
        guard !marks.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        for mark in marks where mark.isVisible {
            context.saveGState()
            context.translateBy(x: mark.origin.x, y: mark.origin.y)
            if mark.tool == .mosaic {
                context.saveGState()
                context.clip(to: mark.box)
                context.setFillColor(gray: 0.3, alpha: 1)
                context.fill(mark.box)
                if let mosaic {
                    context.interpolationQuality = .none
                    context.draw(mosaic, in: canvas.offsetBy(dx: -mark.origin.x, dy: -mark.origin.y))
                }
                context.restoreGState()
            } else {
                mark.draw(context)
            }
            context.restoreGState()
        }
        if editing, let selected {
            let mark = marks[selected]
            context.translateBy(x: mark.origin.x, y: mark.origin.y)
            mark.drawSelection(context)
        }
    }

    func render(_ rect: CGRect, forPin: Bool = false) -> CGImage? {
        let area = rect.intersection(canvas)
        guard !area.isEmpty else { return nil }
        // AppKit coordinates start at bottom left, CGImage crops start at top left.
        let sx = CGFloat(image.width) / canvas.width, sy = CGFloat(image.height) / canvas.height
        let left = (area.minX * sx).rounded(), right = (area.maxX * sx).rounded()
        let top = ((canvas.height - area.maxY) * sy).rounded()
        let bottom = ((canvas.height - area.minY) * sy).rounded()
        let pixels = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        guard !pixels.isEmpty, let crop = image.cropping(to: pixels) else { return nil }
        // A CGImage crop shares its backing store. A pin should retain only the selected pixels.
        if marks.isEmpty && !forPin { return crop }
        let column = notes(in: area)
        let width = crop.width + Int(ceil((column?.width ?? 0) * sx))
        let height = max(crop.height, Int(ceil((column?.height ?? 0) * sy)))
        // A pasted note must not allocate an unbounded bitmap taller than a scrolling capture.
        guard height <= max(crop.height, 32_768) else { return nil }
        guard let context = bitmap(width: width, height: height) else { return nil }
        let extra = CGFloat(height - crop.height)
        if extra > 0 {
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: pixels.width, height: extra))
        }
        context.draw(crop, in: CGRect(x: 0, y: extra, width: pixels.width, height: pixels.height))
        if marks.isEmpty { return context.makeImage() }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        context.saveGState()
        context.translateBy(x: -left, y: bottom - CGFloat(image.height) + extra)
        context.scaleBy(x: sx, y: sy)
        draw(in: area, editing: false)
        context.restoreGState()
        if let column {
            context.translateBy(x: pixels.width, y: 0)
            context.scaleBy(x: sx, y: sy)
            column.draw(in: CGRect(x: 0, y: 0, width: CGFloat(width - crop.width) / sx, height: CGFloat(height) / sy))
        }
        return context.makeImage()
    }
}

private struct Handle {
    let point: CGPoint
    let startX: Bool
    let startY: Bool
}

private struct Mark: Equatable {
    let tool: CaptureTool
    var origin: CGPoint
    var color: NSColor
    var width: CGFloat
    var number: Int?
    var text = ""
    private(set) var points: [CGPoint] = [.zero]

    private var end: CGPoint { points.last! }
    private var stroke: CGFloat { tool == .highlight ? 9 + width * 3 : width }
    static func textFont(_ width: CGFloat) -> NSFont { .systemFont(ofSize: 12 + 3 * width, weight: .semibold) }

    var isVisible: Bool {
        switch tool {
        case .ellipse, .rectangle, .mosaic: abs(end.x) >= 1 && abs(end.y) >= 1
        case .arrow, .line: hypot(end.x, end.y) >= 2
        default: true
        }
    }

    private var handles: [Handle] {
        let a = Handle(point: .zero, startX: true, startY: true)
        let b = Handle(point: end, startX: false, startY: false)
        switch tool {
        case .line, .arrow: return [a, b]
        case .rectangle, .ellipse, .mosaic:
            return [a, b, Handle(point: CGPoint(x: 0, y: end.y), startX: true, startY: false),
                    Handle(point: CGPoint(x: end.x, y: 0), startX: false, startY: true)]
        default: return []
        }
    }

    func handle(at point: CGPoint) -> Handle? {
        func distance(_ handle: Handle) -> CGFloat {
            hypot(point.x - origin.x - handle.point.x, point.y - origin.y - handle.point.y)
        }
        guard let hit = handles.min(by: { distance($0) < distance($1) }), distance(hit) <= 7 else { return nil }
        return hit
    }

    mutating func resize(_ handle: Handle, from original: Mark, by delta: CGPoint, constrained: Bool) {
        let next = CGPoint(x: original.end.x + (handle.startX ? -delta.x : delta.x),
                           y: original.end.y + (handle.startY ? -delta.y : delta.y))
        extend(to: next, constrained: constrained)
        if handle.startX { origin.x = original.origin.x + original.end.x - end.x }
        if handle.startY { origin.y = original.origin.y + original.end.y - end.y }
    }

    func drawSelection(_ context: CGContext) {
        let controls = handles
        let blue = LumenStyle.primaryBlue.cgColor
        if tool != .line && tool != .arrow {
            let frame = controls.isEmpty ? box.insetBy(dx: -4, dy: -4) : box
            context.setLineWidth(1)
            context.setStrokeColor(NSColor.white.cgColor)
            context.stroke(frame)
            context.setLineDash(phase: 0, lengths: [4, 3])
            context.setStrokeColor(blue)
            context.stroke(frame)
            context.setLineDash(phase: 0, lengths: [])
        }
        context.setFillColor(NSColor.white.cgColor)
        context.setStrokeColor(blue)
        context.setLineWidth(1.5)
        for handle in controls {
            let circle = CGRect(origin: handle.point, size: .zero).insetBy(dx: -4, dy: -4)
            context.fillEllipse(in: circle)
            context.strokeEllipse(in: circle)
        }
    }

    mutating func extend(to delta: CGPoint, constrained: Bool) {
        var point = delta
        if constrained {
            switch tool {
            case .rectangle, .ellipse, .mosaic:
                let side = max(abs(delta.x), abs(delta.y))
                point = CGPoint(x: delta.x < 0 ? -side : side, y: delta.y < 0 ? -side : side)
            default:
                let step = CGFloat.pi / 4
                let angle = (atan2(delta.y, delta.x) / step).rounded() * step
                let length = hypot(delta.x, delta.y)
                point = CGPoint(x: cos(angle) * length, y: sin(angle) * length)
            }
        }
        if tool == .pen || tool == .highlight {
            if constrained { points = [.zero, point] }
            else if hypot(point.x - end.x, point.y - end.y) >= 0.5 { points.append(point) }
        } else {
            points[0] = point
        }
    }

    private var label: NSAttributedString {
        let rgb = color.usingColorSpace(.sRGB) ?? .black
        let light = 0.213 * rgb.redComponent + 0.715 * rgb.greenComponent + 0.072 * rgb.blueComponent > 0.64
        let ink: NSColor = number != nil ? (light ? .black : .white) : color
        let font = number != nil ? NSFont.monospacedDigitSystemFont(ofSize: 11 + 2 * width, weight: .bold) : Self.textFont(width)
        return NSAttributedString(string: number.map(String.init) ?? text, attributes: [.font: font, .foregroundColor: ink])
    }

    var box: CGRect {
        switch tool {
        case .text:
            let size = label.size()
            return CGRect(x: 0, y: -size.height, width: size.width, height: size.height)
        case .number:
            let r = max(11 + width, ceil(label.size().width / 2) + 5)
            return CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r)
        case .rectangle, .ellipse, .mosaic:
            return CGRect(x: 0, y: 0, width: end.x, height: end.y).standardized
        default:
            return path.boundingBoxOfPath.insetBy(dx: -stroke / 2, dy: -stroke / 2)
        }
    }

    private var path: CGPath {
        let path = CGMutablePath()
        switch tool {
        case .rectangle: path.addRect(box)
        case .ellipse: path.addEllipse(in: box)
        case .arrow:
            let length = hypot(end.x, end.y)
            let head = min(length * 0.7, 9 + 3 * width)
            let r = min(width / 2, head / 5)
            let turn = CGAffineTransform(rotationAngle: atan2(end.y, end.x))
            path.addLines(between: [.init(x: 0, y: -r), .init(x: length - head * 0.76, y: -r),
                                    .init(x: length - head, y: -head * 0.45), .init(x: length, y: 0),
                                    .init(x: length - head, y: head * 0.45), .init(x: length - head * 0.76, y: r),
                                    .init(x: 0, y: r)], transform: turn)
            path.addArc(center: .zero, radius: r, startAngle: .pi / 2, endAngle: 3 * .pi / 2, clockwise: false, transform: turn)
            path.closeSubpath()
        default:
            path.move(to: .zero)
            for (a, b) in zip(points, points.dropFirst()) {
                path.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
            }
            path.addLine(to: end)
        }
        return path
    }

    func contains(_ location: CGPoint) -> Bool {
        let p = CGPoint(x: location.x - origin.x, y: location.y - origin.y)
        switch tool {
        case .text, .number, .mosaic: return box.insetBy(dx: -3, dy: -3).contains(p)
        default:
            let shape = path
            if tool == .arrow && shape.contains(p) { return true }
            return shape.copy(strokingWithWidth: stroke + 10, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(p)
        }
    }

    func draw(_ context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(color.cgColor)
        switch tool {
        case .text, .number:
            let frame = box
            let title = label
            context.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: NSColor.black.withAlphaComponent(0.4).cgColor)
            if tool == .number {
                context.fillEllipse(in: frame)
                context.setShadow(offset: .zero, blur: 0, color: nil)
                context.setStrokeColor(NSColor.white.cgColor)
                context.setLineWidth(1.5)
                context.strokeEllipse(in: frame)
                let size = title.size()
                title.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2))
            } else {
                title.draw(at: frame.origin)
            }
        case .arrow:
            context.addPath(path)
            context.fillPath()
        default:
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(stroke)
            context.setLineJoin(.round)
            context.setLineCap(.round)
            if tool == .highlight { context.setAlpha(0.36) }
            context.addPath(path)
            context.strokePath()
        }
    }
}

// The editor and exported bitmap share line breaks and row positions.
@MainActor struct CaptureNotes {
    static let font = NSFont.systemFont(ofSize: 15, weight: .medium)
    let width: CGFloat
    let height: CGFloat
    private var rows: [(badge: Mark, label: NSAttributedString, top: CGFloat, height: CGFloat)] = []
    private let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
    private static let heading = NSAttributedString(string: "批注", attributes: [
        .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: LumenStyle.primaryBlue
    ])

    fileprivate init?(_ marks: [Mark], in crop: CGRect, editing: Int?) {
        width = min(320, max(212, (crop.width * 0.36).rounded()))
        var top: CGFloat = 40
        for mark in marks {
            guard let number = mark.number, !mark.text.isEmpty || editing == number,
                  (crop.minX...crop.maxX).contains(mark.origin.x), (crop.minY...crop.maxY).contains(mark.origin.y) else { continue }
            let text = NSAttributedString(string: editing == number ? "" : mark.text,
                attributes: [.font: Self.font, .foregroundColor: NSColor(srgbRed: 0.09, green: 0.13, blue: 0.21, alpha: 1)])
            let box = text.boundingRect(with: CGSize(width: width - 64, height: .greatestFiniteMagnitude), options: options)
            let labelHeight = ceil(box.height)
            let badge = Mark(tool: .number, origin: .zero, color: mark.color, width: 2, number: number)
            rows.append((badge, text, top, labelHeight))
            top += max(28, labelHeight) + 18
        }
        guard !rows.isEmpty else { return nil }
        height = top + 6
    }

    func rowTop(_ number: Int) -> CGFloat? {
        rows.first { $0.badge.number == number }?.top
    }

    func draw(in frame: CGRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: frame)
        context.setFillColor(NSColor(srgbRed: 0.95, green: 0.965, blue: 0.99, alpha: 1).cgColor)
        context.fill(frame)
        let divider = LumenStyle.primaryBlue.withAlphaComponent(0.16).cgColor
        context.setFillColor(divider)
        context.fill(CGRect(x: frame.minX, y: frame.minY, width: 1, height: frame.height))
        Self.heading.draw(at: CGPoint(x: frame.minX + 15, y: frame.maxY - 30))
        for row in rows {
            let y = frame.maxY - row.top
            context.setFillColor(divider)
            context.fill(CGRect(x: frame.minX + 14, y: y, width: width - 28, height: 0.7))
            context.saveGState()
            context.translateBy(x: frame.minX + 26, y: y - 23)
            row.badge.draw(context)
            context.restoreGState()
            let top = y - 9 - max(0, (28 - row.height) / 2)
            let rect = CGRect(x: frame.minX + 48, y: top - row.height, width: width - 64, height: row.height)
            row.label.draw(with: rect, options: options)
        }
    }
}
