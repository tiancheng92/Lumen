import AppKit

final class TranslationSelection: NSView {
    let result: CaptureTranslation.Rendered
    var onChange: ((Bool) -> Void)?
    private var anchor: Int?
    var selection = NSRange() {
        didSet {
            guard selection != oldValue else { return }
            needsDisplay = true
            onChange?(selection.length > 0)
        }
    }

    init(_ result: CaptureTranslation.Rendered, frame: CGRect) {
        self.result = result
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        self.frame = frame
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // Keep hit testing and highlights in the same pixel coordinates as the rendered image.
        bounds = CGRect(x: 0, y: 0, width: result.image.width, height: result.image.height)
    }

    override func resetCursorRects() {
        for cell in result.cells { addCursorRect(cell.rect, cursor: .iBeam) }
    }

    private func caret(_ cell: CaptureTranslation.Cell, at x: CGFloat) -> Int {
        (x < cell.rect.midX) != cell.rtl ? cell.range.location : NSMaxRange(cell.range)
    }

    func beginSelection(_ event: NSEvent) -> Bool {
        anchor = nil
        guard !isHidden else { return false }
        let point = convert(event.locationInWindow, from: nil)
        guard let cell = result.cells.first(where: { $0.rect.contains(point) }) else {
            selection = NSRange()
            return false
        }
        anchor = caret(cell, at: point.x)
        if event.clickCount == 2 {
            selection = NSAttributedString(string: result.text).doubleClick(at: cell.range.location)
        } else {
            selection = NSRange()
        }
        return true
    }

    func continueSelection(_ event: NSEvent) -> Bool {
        guard let anchor else { return false }
        if event.type == .leftMouseUp || isHidden {
            self.anchor = nil
            return true
        }
        let point = convert(event.locationInWindow, from: nil)
        func distance(_ cell: CaptureTranslation.Cell) -> CGFloat {
            let dx = max(0, abs(cell.rect.midX - point.x) - cell.rect.width / 2)
            let dy = max(0, abs(cell.rect.midY - point.y) - cell.rect.height / 2)
            return dx * dx + dy * dy
        }
        guard let cell = result.cells.min(by: { distance($0) < distance($1) }) else { return false }
        let end = caret(cell, at: point.x)
        selection = NSRange(location: min(anchor, end), length: abs(end - anchor))
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard selection.length > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Merge contiguous glyph rects on the same line into unified rounded highlights to prevent alpha seams.
        var runs: [CGRect] = []
        for cell in result.cells where NSIntersectionRange(cell.range, selection).length > 0 {
            let rect = cell.rect
            if let last = runs.last {
                let verticalOverlap = min(last.maxY, rect.maxY) - max(last.minY, rect.minY)
                let minHeight = max(1, min(last.height, rect.height))
                let horizontalGap = max(rect.minX - last.maxX, last.minX - rect.maxX)
                if verticalOverlap >= minHeight * 0.45 && horizontalGap <= max(last.height, rect.height) * 0.85 {
                    runs[runs.count - 1] = last.union(rect)
                    continue
                }
            }
            runs.append(rect)
        }
        ctx.saveGState()
        ctx.setFillColor(LumenStyle.blue.withAlphaComponent(0.36).cgColor)
        for run in runs {
            let radius = min(4, run.height * 0.22)
            ctx.addPath(CaptureChrome.continuousPath(in: run.insetBy(dx: -1, dy: -0.5), radius: radius))
        }
        ctx.fillPath()
        ctx.restoreGState()
    }
}
