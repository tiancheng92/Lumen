import ImageIO
import PDFKit
import Vision

enum ClipRecognition {
    private static let maxEdge = 2560
    private static let maxCharacters = 32_768

    static func image(_ data: Data) throws -> String {
        try autoreleasepool {
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let attributes = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = attributes[kCGImagePropertyPixelWidth] as? Int,
                  let height = attributes[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= 64_000_000 / height else { return "" }
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxEdge
            ] as CFDictionary
            guard let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return "" }
            return try recognize(bitmap)
        }
    }

    private static func recognize(_ image: CGImage) throws -> String {
        let text = try lines(image, automatic: false).map(\.text).joined(separator: "\n")
        return String(text.prefix(maxCharacters))
    }

    struct Line: Sendable {
        var text: String
        var rect: CGRect
        var rise: CGFloat = 0
        var confidence: Float = 0
    }

    // Only the recognizer sees this copy. Live Text and translation still use the original pixel coordinates.
    static func screenInput(_ image: CGImage) async throws -> CGImage {
        try Task.checkCancellation()
        let w = image.width, h = image.height
        guard w >= 16, h >= 16, w <= 64_000_000 / h,
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
              let pixels = context.data else { return image }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        try Task.checkCancellation()
        let changed = lumen_filter_watermarks(pixels.assumingMemoryBound(to: UInt8.self), Int32(w), Int32(h))
        try Task.checkCancellation()
        return changed ? context.makeImage() ?? image : image
    }

    // Installation pays Vision's first model compilation cost without loading it into the resident app.
    static func prepareTranslation() -> Bool {
        let sample = NSImage(size: CGSize(width: 360, height: 90), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            ("Lumen 流光" as NSString).draw(at: CGPoint(x: 14, y: 12),
                withAttributes: [.font: NSFont.systemFont(ofSize: 52), .foregroundColor: NSColor.black])
            return true
        }
        guard let image = sample.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let result = try? lines(image, automatic: true) else { return false }
        return !result.isEmpty
    }

    static func lines(_ image: CGImage, automatic: Bool) throws -> [Line] {
        guard !Task.isCancelled else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        if automatic {
            request.automaticallyDetectsLanguage = true
            request.minimumTextHeight = min(0.02, 8 / Float(image.height))
        } else {
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            request.preferBackgroundProcessing = true
        }
        let handler = VNImageRequestHandler(cgImage: image)
        try handler.perform([request])
        guard !Task.isCancelled, let lines = request.results else { return [] }
        return lines.compactMap { line in
            guard let candidate = line.topCandidates(1).first else { return nil }
            let rect = VNImageRectForNormalizedRect(line.boundingBox, image.width, image.height)
            let rise = (line.topRight.y - line.topLeft.y + line.bottomRight.y - line.bottomLeft.y) * CGFloat(image.height) / 2
            return Line(text: candidate.string, rect: rect, rise: rise, confidence: candidate.confidence)
        }
    }

    static func pdf(_ data: Data) -> String {
        guard !Task.isCancelled, let document = PDFDocument(data: data), !document.isLocked,
              document.allowsCopying else { return "" }
        var result = ""
        var scans = 0
        for index in 0..<min(document.pageCount, 20) {
            if Task.isCancelled { return "" }
            let text: String = autoreleasepool {
                guard let page = document.page(at: index) else { return "" }
                let layer = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard layer.isEmpty else { return layer }
                guard scans < 5, !Task.isCancelled, let reference = page.pageRef else { return "" }
                scans += 1
                return scan(reference)
            }
            if text.isEmpty { continue }
            if !result.isEmpty { result.append("\n") }
            result += text.prefix(maxCharacters - result.count)
            if result.count >= maxCharacters { break }
        }
        return Task.isCancelled ? "" : result
    }

    private static func scan(_ page: CGPDFPage) -> String {
        let size = page.getBoxRect(.cropBox).size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return "" }
        let rotated = page.rotationAngle % 180 != 0
        let scale = min(3, CGFloat(maxEdge) / max(size.width, size.height))
        let width = Int(ceil((rotated ? size.height : size.width) * scale))
        let height = Int(ceil((rotated ? size.width : size.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return "" }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let bitmap = context.makeImage() else { return "" }
        return (try? recognize(bitmap)) ?? ""
    }
}
