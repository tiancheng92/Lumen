import AppKit

// The two silhouettes share a 1024-unit, y-up canvas. Leave more air around the
// flare at menu bar scale so the three points facing the L stay distinct.
enum LumenMark {
    static var ribbon: CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 231, y: 321))
        path.addLine(to: CGPoint(x: 353, y: 712))
        path.addQuadCurve(to: CGPoint(x: 388, y: 754), control: CGPoint(x: 362, y: 740))
        path.addLine(to: CGPoint(x: 495, y: 806))
        path.addQuadCurve(to: CGPoint(x: 519, y: 785), control: CGPoint(x: 531, y: 823))
        path.addLine(to: CGPoint(x: 395, y: 390))
        path.addLine(to: CGPoint(x: 767, y: 390))
        path.addQuadCurve(to: CGPoint(x: 779, y: 364), control: CGPoint(x: 801, y: 390))
        path.addLine(to: CGPoint(x: 690, y: 258))
        path.addQuadCurve(to: CGPoint(x: 638, y: 234), control: CGPoint(x: 670, y: 234))
        path.addLine(to: CGPoint(x: 297, y: 234))
        path.addCurve(to: CGPoint(x: 231, y: 321), control1: CGPoint(x: 244, y: 234), control2: CGPoint(x: 216, y: 273))
        path.closeSubpath()
        return path
    }

    static func flare(small: Bool) -> CGPath {
        let path = CGMutablePath()
        let radius: CGFloat = small ? 13 : 8
        let shoulder: CGFloat = small ? 43 : 35
        let scale: CGFloat = small ? 0.84 : 0.91
        var transform = CGAffineTransform(a: scale, b: 0, c: scale * 0.14, d: scale,
                                          tx: small ? 689 : 678, ty: small ? 628 : 621)
        path.move(to: CGPoint(x: -radius, y: 169), transform: transform)
        for _ in 0..<4 {
            path.addQuadCurve(to: CGPoint(x: radius, y: 169), control: CGPoint(x: 0, y: 212), transform: transform)
            path.addCurve(to: CGPoint(x: 169, y: radius),
                          control1: CGPoint(x: shoulder, y: shoulder + 16),
                          control2: CGPoint(x: shoulder + 16, y: shoulder), transform: transform)
            transform = transform.rotated(by: -.pi / 2)
        }
        path.closeSubpath()
        return path
    }

    static func template(size: CGFloat = 18) -> NSImage {
        let icon = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: size / 700, y: size / 700)
            context.translateBy(x: -182, y: -170)
            context.setFillColor(gray: 0, alpha: 1)
            context.addPath(ribbon)
            context.addPath(flare(small: true))
            context.fillPath()
            return true
        }
        icon.isTemplate = true
        icon.accessibilityDescription = "Lumen · 流光一闪"
        return icon
    }
}
