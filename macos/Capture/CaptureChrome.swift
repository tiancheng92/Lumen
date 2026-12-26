import AppKit

enum CaptureChrome {
    static let background = NSColor(LumenStyle.background)
    static let surface = NSColor(LumenStyle.surface)
    static let sky = NSColor(LumenStyle.sky)
    static let mint = NSColor(LumenStyle.mint)
    static let amber = NSColor(LumenStyle.amber)
    static let coral = NSColor(LumenStyle.coral)

    enum BadgeKind {
        case neutral, accent, warning, error
    }

    static func continuousPath(in rect: CGRect, radius: CGFloat) -> CGPath {
        let r = min(radius, min(rect.width, rect.height) / 2)
        return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    }

    static func drawDualSelectionBorder(_ rect: CGRect, color: NSColor = LumenStyle.blue, lineWidth: CGFloat = 1.5) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        let outer = rect.insetBy(dx: 0.25, dy: 0.25)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(lineWidth + 1.5)
        ctx.stroke(outer)
        let inner = rect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.stroke(inner)
        ctx.restoreGState()
    }

    static func drawHandle(at center: CGPoint, radius: CGFloat = 4.2, ringColor: NSColor = LumenStyle.blue,
                           ringWidth: CGFloat = 1.6, hollow: Bool = false) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3.5,
                      color: NSColor.black.withAlphaComponent(0.45).cgColor)
        if hollow {
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(ringWidth + 1.4)
            ctx.strokeEllipse(in: rect)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setStrokeColor(ringColor.cgColor)
            ctx.setLineWidth(ringWidth)
            ctx.strokeEllipse(in: rect)
            let dot = CGRect(x: center.x - 1.4, y: center.y - 1.4, width: 2.8, height: 2.8)
            ctx.setFillColor(ringColor.cgColor)
            ctx.fillEllipse(in: dot)
        } else {
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: rect)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setStrokeColor(ringColor.cgColor)
            ctx.setLineWidth(ringWidth)
            ctx.strokeEllipse(in: rect)
        }
        ctx.restoreGState()
    }

    static func drawBadge(_ text: String, at origin: CGPoint, maxWidth: CGFloat? = nil,
                          monospacedDigits: Bool = false, kind: BadgeKind = .neutral,
                          centeredAtX: CGFloat? = nil) -> CGRect {
        let font = monospacedDigits
            ? NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            : NSFont.systemFont(ofSize: 12, weight: .medium)
        let prefixIcon: String? = switch kind {
        case .warning: "exclamationmark.triangle.fill"
        case .error: "exclamationmark.circle.fill"
        case .accent, .neutral: nil
        }
        let accentColor: NSColor? = switch kind {
        case .warning: amber
        case .error: coral
        case .accent: LumenStyle.blue
        case .neutral: nil
        }
        let iconSpace: CGFloat = prefixIcon == nil ? 0 : 18
        let horizontalPad: CGFloat = 11
        let height: CGFloat = 26
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.95)]
        let measured = (text as NSString).size(withAttributes: attributes)
        let rawWidth = ceil(measured.width) + horizontalPad * 2 + iconSpace
        let width = maxWidth.map { min($0, rawWidth) } ?? rawWidth
        let x = centeredAtX.map { floor($0 - width / 2) } ?? floor(origin.x)
        let rect = CGRect(x: x, y: floor(origin.y), width: width, height: height)

        guard let ctx = NSGraphicsContext.current?.cgContext else { return rect }
        let radius: CGFloat = 9
        let path = continuousPath(in: rect, radius: radius)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 8,
                      color: NSColor.black.withAlphaComponent(0.38).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(surface.withAlphaComponent(0.92).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        if let accentColor {
            ctx.setFillColor(accentColor.withAlphaComponent(0.14).cgColor)
            ctx.fill(rect)
        }
        if let topWash = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                    colors: [NSColor.white.withAlphaComponent(0.08).cgColor,
                                             NSColor.clear.cgColor] as CFArray,
                                    locations: [0, 1]) {
            ctx.drawLinearGradient(topWash,
                                   start: CGPoint(x: rect.minX, y: rect.maxY),
                                   end: CGPoint(x: rect.minX, y: rect.minY), options: [])
        }
        ctx.restoreGState()

        let strokeColor = (accentColor ?? NSColor.white).withAlphaComponent(accentColor == nil ? 0.18 : 0.40)
        ctx.saveGState()
        ctx.addPath(continuousPath(in: rect.insetBy(dx: 0.4, dy: 0.4), radius: radius - 0.4))
        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(0.8)
        ctx.strokePath()
        ctx.restoreGState()

        var textX = rect.minX + horizontalPad
        if let prefixIcon, let image = NSImage(systemSymbolName: prefixIcon, accessibilityDescription: nil)?
            .withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                    .applying(.init(paletteColors: [accentColor ?? .white]))
            ) {
            let iconRect = CGRect(x: textX, y: rect.midY - 6.5, width: 13, height: 13)
            image.draw(in: iconRect)
            textX += iconSpace
        }
        let availableTextWidth = max(10, rect.maxX - horizontalPad - textX)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        var drawAttrs = attributes
        drawAttrs[.paragraphStyle] = style
        let textRect = CGRect(x: textX, y: rect.midY - measured.height / 2, width: availableTextWidth, height: measured.height)
        (text as NSString).draw(in: textRect, withAttributes: drawAttrs)
        return rect
    }

    static func drawKeycapPill(_ key: String, at origin: CGPoint) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.92)]
        let size = (key as NSString).size(withAttributes: attrs)
        let width = max(18, ceil(size.width) + 9)
        let height: CGFloat = 17
        let rect = CGRect(x: origin.x, y: origin.y, width: width, height: height)
        if let ctx = NSGraphicsContext.current?.cgContext {
            let path = continuousPath(in: rect, radius: 5)
            ctx.saveGState()
            ctx.addPath(path)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.11).cgColor)
            ctx.fillPath()
            ctx.addPath(continuousPath(in: rect.insetBy(dx: 0.35, dy: 0.35), radius: 4.65))
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.22).cgColor)
            ctx.setLineWidth(0.7)
            ctx.strokePath()
            ctx.restoreGState()
        }
        (key as NSString).draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attrs)
        return width
    }

    static func drawShortcutHint(_ items: [(key: String?, text: String)], centeredAtX midX: CGFloat, y: CGFloat, maxWidth: CGFloat) -> CGRect {
        let textFont = NSFont.systemFont(ofSize: 12, weight: .medium)
        let textAttrs: [NSAttributedString.Key: Any] = [.font: textFont, .foregroundColor: NSColor.white.withAlphaComponent(0.86)]
        let keyFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let keyAttrs: [NSAttributedString.Key: Any] = [.font: keyFont]
        let sepFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let sepAttrs: [NSAttributedString.Key: Any] = [.font: sepFont, .foregroundColor: NSColor.white.withAlphaComponent(0.32)]

        var totalWidth: CGFloat = 24
        for (index, item) in items.enumerated() {
            if index > 0 { totalWidth += 16 }
            if let key = item.key {
                totalWidth += max(18, ceil((key as NSString).size(withAttributes: keyAttrs).width) + 9) + 6
            }
            totalWidth += ceil((item.text as NSString).size(withAttributes: textAttrs).width)
        }
        let width = min(maxWidth, totalWidth)
        let height: CGFloat = 28
        let rect = CGRect(x: floor(midX - width / 2), y: floor(y), width: width, height: height)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return rect }
        let path = continuousPath(in: rect, radius: 10)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 9,
                      color: NSColor.black.withAlphaComponent(0.38).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(surface.withAlphaComponent(0.92).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(continuousPath(in: rect.insetBy(dx: 0.4, dy: 0.4), radius: 9.6))
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(0.8)
        ctx.strokePath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        var x = rect.minX + 12
        for (index, item) in items.enumerated() {
            if index > 0 {
                let dot = "·"
                let dotSize = (dot as NSString).size(withAttributes: sepAttrs)
                (dot as NSString).draw(at: CGPoint(x: x + 6, y: rect.midY - dotSize.height / 2), withAttributes: sepAttrs)
                x += 16
            }
            if let key = item.key {
                x += drawKeycapPill(key, at: CGPoint(x: x, y: rect.midY - 8.5)) + 6
            }
            let size = (item.text as NSString).size(withAttributes: textAttrs)
            (item.text as NSString).draw(at: CGPoint(x: x, y: rect.midY - size.height / 2), withAttributes: textAttrs)
            x += ceil(size.width)
        }
        ctx.restoreGState()
        return rect
    }
}

final class CaptureGlassView: NSView {
    private let effect = NSVisualEffectView()
    private let tintLayer = CALayer()
    private let sheenLayer = CAGradientLayer()
    private let rimLayer = CAGradientLayer()
    private let rimMask = CAShapeLayer()
    let cornerRadius: CGFloat

    init(cornerRadius: CGFloat = 16, surfaceAlpha: CGFloat = 0.78) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)

        shadow = NSShadow()
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.36
        layer?.shadowRadius = 11
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: .darkAqua)
        effect.autoresizingMask = [.width, .height]
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        addSubview(effect)

        tintLayer.backgroundColor = CaptureChrome.surface.withAlphaComponent(surfaceAlpha).cgColor
        effect.layer?.addSublayer(tintLayer)

        sheenLayer.colors = [
            LumenStyle.blue.withAlphaComponent(0.11).cgColor,
            CaptureChrome.sky.withAlphaComponent(0.035).cgColor,
            NSColor.clear.cgColor
        ]
        sheenLayer.startPoint = CGPoint(x: 0, y: 1)
        sheenLayer.endPoint = CGPoint(x: 1, y: 0)
        effect.layer?.addSublayer(sheenLayer)

        rimLayer.colors = [
            NSColor.white.withAlphaComponent(0.28).cgColor,
            NSColor.white.withAlphaComponent(0.08).cgColor,
            NSColor.white.withAlphaComponent(0.14).cgColor
        ]
        rimLayer.startPoint = CGPoint(x: 0, y: 1)
        rimLayer.endPoint = CGPoint(x: 1, y: 0)
        rimMask.fillColor = nil
        rimMask.strokeColor = NSColor.white.cgColor
        rimMask.lineWidth = 0.85
        rimLayer.mask = rimMask
        effect.layer?.addSublayer(rimLayer)
    }

    required init?(coder: NSCoder) { nil }

    func clearContent() {
        for view in subviews where view !== effect {
            view.removeFromSuperview()
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effect.frame = bounds
        tintLayer.frame = bounds
        sheenLayer.frame = bounds
        rimLayer.frame = bounds
        rimMask.frame = bounds
        let outline = CaptureChrome.continuousPath(in: bounds.insetBy(dx: 0.45, dy: 0.45), radius: max(0, cornerRadius - 0.45))
        rimMask.path = outline
        layer?.shadowPath = CaptureChrome.continuousPath(in: bounds, radius: cornerRadius)
        CATransaction.commit()
    }
}
