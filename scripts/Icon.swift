import AppKit

@main
enum Icon {
    private static func ink(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }

    private static func gradient(_ colors: [CGColor]) -> CGGradient {
        CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors as CFArray, locations: nil)!
    }

    private static var tile: CGPath {
        let path = CGMutablePath()
        var t = CGAffineTransform(translationX: 512, y: 512)
        path.move(to: CGPoint(x: -145, y: -412), transform: t)
        for _ in 0..<4 {
            path.addLine(to: CGPoint(x: 145, y: -412), transform: t)
            path.addCurve(to: CGPoint(x: 412, y: -145), control1: CGPoint(x: 342, y: -412),
                          control2: CGPoint(x: 412, y: -342), transform: t)
            t = t.rotated(by: .pi / 2)
        }
        path.closeSubpath()
        return path
    }

    private static func draw(in context: CGContext, size: Int) {
        let scale = CGFloat(size) / 1024
        context.scaleBy(x: scale, y: scale)
        func wash(_ colors: [CGColor], from start: CGPoint, to end: CGPoint) {
            context.drawLinearGradient(gradient(colors), start: start, end: end,
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        func glow(at point: CGPoint, radius: CGFloat, tint: Int, alpha: CGFloat) {
            context.drawRadialGradient(gradient([ink(tint, alpha), ink(tint, alpha * 0.32), ink(tint, 0)]),
                                       startCenter: point, startRadius: 0, endCenter: point, endRadius: radius, options: [])
        }
        func highlight(_ path: CGPath, width: CGFloat) {
            guard size >= 64 else { return }
            context.saveGState()
            context.setLineWidth(width)
            context.addPath(path)
            context.replacePathWithStrokedPath()
            context.clip()
            wash([ink(0xD5D7FF, 0.14), ink(0xECFFFF, 0.04), ink(0xEDFFFF, 0.65)],
                 from: CGPoint(x: 690, y: 176), to: CGPoint(x: 321, y: 852))
            context.restoreGState()
        }

        let base = tile
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -14 * scale), blur: 26 * scale, color: ink(0x090B26, 0.38))
        context.setFillColor(ink(0x0A1025))
        context.addPath(base)
        context.fillPath()
        context.restoreGState()
        context.addPath(base)
        context.clip()
        wash([ink(0x0A0D21), ink(0x111932), ink(0x253454)],
             from: CGPoint(x: 610, y: 116), to: CGPoint(x: 378, y: 924))
        glow(at: CGPoint(x: 231, y: 235), radius: 480, tint: 0x5638EC, alpha: 0.5)
        glow(at: CGPoint(x: 678, y: 621), radius: 372, tint: 0x298DFF, alpha: size <= 32 ? 0.2 : 0.48)
        glow(at: CGPoint(x: 678, y: 621), radius: 216, tint: 0x30E7FF, alpha: size <= 32 ? 0.2 : 0.54)
        highlight(base, width: 12)

        let ribbon = LumenMark.ribbon
        context.saveGState()
        context.addPath(ribbon)
        context.clip()
        wash([ink(0x7364FA), ink(0x648DFF), ink(0x43DFFF), ink(0xCAFFFF)],
             from: CGPoint(x: 319, y: 240), to: CGPoint(x: 483, y: 814))
        glow(at: CGPoint(x: 327, y: 690), radius: 178, tint: 0xEEFFFF, alpha: 0.34)
        context.saveGState()
        let fold = CGMutablePath()
        fold.move(to: CGPoint(x: 208, y: 196))
        fold.addLine(to: CGPoint(x: 395, y: 390))
        fold.addLine(to: CGPoint(x: 841, y: 390))
        fold.addLine(to: CGPoint(x: 841, y: 196))
        fold.closeSubpath()
        context.addPath(fold)
        context.clip()
        wash([ink(0x5C43DC), ink(0x887BFF), ink(0x75B2FF), ink(0xABFFFF)],
             from: CGPoint(x: 294, y: 290), to: CGPoint(x: 768, y: 372))
        wash([ink(0x261673, 0.39), ink(0x5327D5, 0)],
             from: CGPoint(x: 395, y: 390), to: CGPoint(x: 451, y: 336))
        glow(at: CGPoint(x: 666, y: 400), radius: 174, tint: 0xE9FEFF, alpha: 0.55)
        context.restoreGState()
        highlight(ribbon, width: 11)
        context.restoreGState()
        let star = LumenMark.flare(small: size <= 32)
        context.saveGState()
        context.addPath(star)
        context.clip()
        wash([ink(0x4BE5FF), ink(0xF5FFFF), ink(0xFFFFFF)],
             from: CGPoint(x: 638, y: 433), to: CGPoint(x: 706, y: 756))
        highlight(star, width: 10)
        context.restoreGState()
    }

    static func main() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in 1...2 {
                let size = points * scale
                let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                             bytesPerRow: 0, bitsPerPixel: 0)!
                let context = NSGraphicsContext(bitmapImageRep: image)!
                draw(in: context.cgContext, size: size)
                let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
                try image.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
            }
        }
    }
}
