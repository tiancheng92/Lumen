import AppKit

final class CaptureLoupe: NSView {
    private let content = LoupeContentView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        shadow = NSShadow()
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.48
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        content.wantsLayer = true
        content.layer?.cornerRadius = 12
        content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true
        content.layer?.borderWidth = 0.9
        content.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        addSubview(content)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ pixel: CapturePixel, at p: CGPoint, in limits: CGRect, magnified: Bool, color: CaptureColor?) {
        content.color = color
        let footer: CGFloat = color == nil ? 0 : 28
        let columns: CGFloat = color == nil ? 17 : 19
        if magnified {
            let pixels = CGRect(x: pixel.x - (columns - 1) / 2, y: pixel.y - 5, width: columns, height: 11)
            let area = pixels.intersection(CGRect(x: 0, y: 0, width: pixel.image.width, height: pixel.image.height))
            content.sample = pixel.image.cropping(to: area)
            content.origin = CGPoint(x: (area.minX - pixels.minX) * 8, y: footer + (pixels.maxY - area.maxY) * 8)
            content.footerHeight = footer
        } else {
            content.sample = nil
            content.footerHeight = footer
        }
        guard content.sample != nil || color != nil else { isHidden = true; return }
        let width = columns * 8, height = footer + (magnified ? 88 : 0)
        let x = p.x + width + 24 < limits.maxX ? p.x + 20 : p.x - width - 20
        let y = p.y - height - 24 > limits.minY ? p.y - height - 20 : p.y + 20
        frame = CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
        content.frame = bounds
        layer?.shadowPath = CaptureChrome.continuousPath(in: bounds, radius: 12)
        isHidden = false
        content.needsDisplay = true
    }
}

private final class LoupeContentView: NSView {
    var sample: CGImage?
    var color: CaptureColor?
    var origin = CGPoint.zero
    var footerHeight: CGFloat = 0

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        CaptureChrome.background.setFill()
        bounds.fill()
        if let color {
            CaptureChrome.surface.setFill()
            CGRect(x: 0, y: 0, width: bounds.width, height: footerHeight).fill()
            let swatch = NSColor(srgbRed: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255,
                                 blue: CGFloat(color.blue) / 255, alpha: 1)
            let chipRect = CGRect(x: 9, y: 7, width: 14, height: 14)
            let chipPath = CaptureChrome.continuousPath(in: chipRect, radius: 4)
            context.saveGState()
            context.addPath(chipPath)
            context.setFillColor(swatch.cgColor)
            context.fillPath()
            context.addPath(CaptureChrome.continuousPath(in: chipRect.insetBy(dx: 0.4, dy: 0.4), radius: 3.6))
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.38).cgColor)
            context.setLineWidth(0.8)
            context.strokePath()
            context.restoreGState()
            let text = NSAttributedString(string: color.rgb, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.94)
            ])
            text.draw(at: CGPoint(x: 29, y: (footerHeight - text.size().height) / 2))
            if sample != nil {
                NSColor.white.withAlphaComponent(0.14).setFill()
                CGRect(x: 0, y: footerHeight, width: bounds.width, height: 0.6).fill()
            }
        }
        guard let sample else { return }
        context.interpolationQuality = .none
        context.draw(sample, in: CGRect(origin: origin, size: CGSize(width: sample.width * 8, height: sample.height * 8)))

        // Subtle pixel gridlines improve precision without overpowering image colors.
        context.saveGState()
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.07).cgColor)
        context.setLineWidth(0.5)
        var gx: CGFloat = 8
        while gx < bounds.width {
            context.move(to: CGPoint(x: gx, y: footerHeight))
            context.addLine(to: CGPoint(x: gx, y: bounds.maxY))
            gx += 8
        }
        var gy = footerHeight + 8
        while gy < bounds.maxY {
            context.move(to: CGPoint(x: 0, y: gy))
            context.addLine(to: CGPoint(x: bounds.width, y: gy))
            gy += 8
        }
        context.strokePath()
        context.restoreGState()

        // Frame just outside the 8x8 center pixel so the inspected pixel stays unobstructed.
        let pixel = CGRect(x: bounds.midX - 4, y: bounds.maxY - 48, width: 8, height: 8)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.75).cgColor)
        context.stroke(pixel.insetBy(dx: -1.3, dy: -1.3), width: 1.8)
        context.setStrokeColor(CaptureChrome.sky.cgColor)
        context.stroke(pixel.insetBy(dx: -0.6, dy: -0.6), width: 1.2)
    }
}
