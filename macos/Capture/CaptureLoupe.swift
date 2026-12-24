import AppKit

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
