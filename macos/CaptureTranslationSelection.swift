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
        NSColor.selectedTextBackgroundColor.withAlphaComponent(0.55).setFill()
        for cell in result.cells where NSIntersectionRange(cell.range, selection).length > 0 {
            cell.rect.fill(using: .sourceOver)
        }
    }
}
