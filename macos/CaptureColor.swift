import AppKit

struct CaptureColor: Equatable {
    let red: Int
    let green: Int
    let blue: Int

    var rgb: String { "rgb(\(red), \(green), \(blue))" }

    var hsl: String {
        let r = Double(red), g = Double(green), b = Double(blue)
        let high = max(r, g, b), low = min(r, g, b)
        let delta = high - low, sum = high + low
        let lightness = Int((sum * 100 / 510).rounded())
        guard delta > 0 else { return "hsl(0, 0%, \(lightness)%)" }
        let saturation = Int((delta * 100 / (255 - abs(sum - 255))).rounded())
        let sector: Double
        if high == r { sector = (g - b) / delta }
        else if high == g { sector = 2 + (b - r) / delta }
        else { sector = 4 + (r - g) / delta }
        let hue = Int((sector * 60 + 360).rounded()) % 360
        return "hsl(\(hue), \(saturation)%, \(lightness)%)"
    }
}

struct CapturePixel {
    let image: CGImage
    let x: CGFloat
    let y: CGFloat

    init?(image: CGImage, at p: CGPoint, in extent: CGRect) {
        guard !extent.isEmpty, p.x >= extent.minX, p.x <= extent.maxX,
              p.y >= extent.minY, p.y <= extent.maxY else { return nil }
        self.image = image
        // AppKit points start at bottom left. The crop and the loupe share one top-left pixel.
        x = min(CGFloat(image.width - 1), floor((p.x - extent.minX) * CGFloat(image.width) / extent.width))
        y = min(CGFloat(image.height - 1), floor((extent.maxY - p.y) * CGFloat(image.height) / extent.height))
    }

    // Convert just the source pixel, independent of the display profile, row stride and byte order.
    @MainActor private static let context: CGContext? = {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                    CGBitmapInfo.byteOrder32Big.rawValue)
        context?.setBlendMode(.copy)
        context?.interpolationQuality = .none
        return context
    }()

    @MainActor var color: CaptureColor? {
        guard let context = Self.context, let data = context.data,
              let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let rgba = data.assumingMemoryBound(to: UInt8.self)
        let alpha = max(1, Int(rgba[3]))
        func channel(_ i: Int) -> Int { min(255, (Int(rgba[i]) * 255 + alpha / 2) / alpha) }
        return CaptureColor(red: channel(0), green: channel(1), blue: channel(2))
    }
}
