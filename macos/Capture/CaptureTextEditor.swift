import AppKit

@MainActor
final class CaptureTextEditor: NSObject, NSTextFieldDelegate {
    private unowned let canvas: CaptureCanvas
    private var input: NSTextField?
    private var notes: CaptureNotes?
    private var noteOffset: CGFloat = 0
    private var textPoint: CGPoint?
    var revealUnderNotes = false
    var editing: Bool { input != nil }
    var hasNotes: Bool { notes != nil }

    init(canvas: CaptureCanvas) { self.canvas = canvas }

    func refresh() {
        revealUnderNotes = false
        notes = canvas.crop.flatMap { canvas.marks.notes(in: $0) }
        if let notes, let frame = noteFrame {
            noteOffset = min(noteOffset, notes.height - frame.height)
        } else { noteOffset = 0 }
    }

    private var noteFrame: CGRect? {
        guard let notes, let selection = canvas.selection else { return nil }
        var limits = canvas.isLongImage ? canvas.viewport : canvas.usable.insetBy(dx: 10, dy: 10)
        let x = min(selection.maxX + 10, canvas.usable.maxX - 10 - notes.width)
        let bar = canvas.toolbar.frame.insetBy(dx: 0, dy: -8)
        if !canvas.toolbar.isHidden, bar.minX < x + notes.width, bar.maxX > x, bar.intersects(limits) {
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

    func updateHover(_ point: CGPoint, in selection: CGRect) {
        // At the screen edge a preview can overlap the crop. Let the pointer reach the image underneath.
        let reveal = input == nil && noteFrame?.intersection(selection).contains(point) == true
        if reveal != revealUnderNotes { revealUnderNotes = reveal; canvas.needsDisplay = true }
    }

    func scroll(at point: CGPoint, by delta: CGFloat) -> Bool {
        guard let notes, let frame = noteFrame, frame.contains(point), notes.height > frame.height else { return false }
        revealUnderNotes = false
        if input == nil { noteOffset = min(max(0, noteOffset + delta), notes.height - frame.height) }
        canvas.needsDisplay = true
        return true
    }

    func draw(in context: CGContext) {
        guard let notes, let frame = noteFrame, !revealUnderNotes else { return }
        let path = CaptureChrome.continuousPath(in: frame, radius: 12)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -4), blur: 12,
                          color: NSColor.black.withAlphaComponent(0.35).cgColor)
        context.addPath(path)
        context.setFillColor(CaptureChrome.surface.cgColor)
        context.fillPath()
        context.restoreGState()

        context.saveGState()
        context.addPath(path)
        context.clip()
        notes.draw(in: CGRect(x: frame.minX, y: frame.maxY + noteOffset - notes.height,
                              width: frame.width, height: notes.height))
        if notes.height > frame.height {
            let maxOffset = max(1, notes.height - frame.height)
            let fraction = noteOffset / maxOffset
            let barHeight = max(22, frame.height * frame.height / notes.height)
            let bar = CGRect(x: frame.maxX - 7, y: frame.maxY - 6 - barHeight - fraction * (frame.height - 12 - barHeight),
                             width: 3.5, height: barHeight)
            context.setFillColor(NSColor.black.withAlphaComponent(0.28).cgColor)
            context.addPath(CaptureChrome.continuousPath(in: bar, radius: 1.75))
            context.fillPath()
        }
        context.restoreGState()

        context.saveGState()
        context.addPath(CaptureChrome.continuousPath(in: frame.insetBy(dx: 0.4, dy: 0.4), radius: 11.6))
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        context.setLineWidth(0.8)
        context.strokePath()
        context.restoreGState()
    }

    func start(_ p: CGPoint, text: String? = nil) {
        guard let r = canvas.selection else { return }
        let marks = canvas.marks
        let number = text == nil ? nil : marks.selectionNumber
        let font = number == nil ? marks.textFont : CaptureNotes.font
        let height = ceil(font.ascender - font.descender + font.leading) + 6
        let x = min(p.x, max(r.minX, r.maxX - 40)), y = max(p.y, min(r.maxY, r.minY + height))
        textPoint = text == nil ? canvas.toImage(CGPoint(x: x, y: y)) : nil
        let field = NSTextField(frame: CGRect(x: x - 2, y: y - height + 2, width: max(42, r.maxX - x + 4), height: height))
        field.font = font
        field.textColor = marks.color
        field.isBezeled = false
        field.backgroundColor = marks.color == .black ? .white : CaptureChrome.surface.withAlphaComponent(0.94)
        field.drawsBackground = true
        field.wantsLayer = true
        field.layer?.cornerRadius = 6
        field.layer?.cornerCurve = .continuous
        field.layer?.masksToBounds = true
        field.layer?.borderWidth = 1
        field.layer?.borderColor = LumenStyle.blue.withAlphaComponent(0.75).cgColor
        field.usesSingleLineMode = true
        field.focusRingType = .none
        field.placeholderString = "输入文字"
        field.setAccessibilityLabel("截图文字")
        if let number, let crop = canvas.crop {
            revealUnderNotes = false
            notes = marks.notes(in: crop, editing: number)
            guard let frame = noteFrame, let top = notes?.rowTop(number) else { return }
            noteOffset = max(0, top + 46 - frame.height)
            field.frame = CGRect(x: frame.minX + 45, y: frame.maxY + noteOffset - top - 23 - height / 2,
                                 width: frame.width - 55, height: height)
            field.layer?.cornerRadius = 7
            field.layer?.borderWidth = 0.8
            field.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
            canvas.needsDisplay = true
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
        canvas.addSubview(field)
        canvas.window?.makeFirstResponder(field)
        field.selectText(nil)
    }

    func finish(discard: Bool = false) {
        guard let field = input else { return }
        input = nil
        let text = field.currentEditor()?.string ?? field.stringValue
        field.delegate = nil
        field.removeFromSuperview()
        if !discard {
            if let textPoint { canvas.marks.addText(text, at: textPoint) }
            else { canvas.marks.replaceSelectedText(text) }
        }
        canvas.window?.makeFirstResponder(canvas)
        canvas.refresh()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) { finish(discard: true); return true }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) || commandSelector == #selector(NSResponder.insertTab(_:)) {
            finish()
            return true
        }
        return false
    }
}
