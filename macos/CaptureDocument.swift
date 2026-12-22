import CoreImage
import CoreImage.CIFilterBuiltins
import Vision

enum CaptureDocument {
    // Vision, Core Image and the editor all use a bottom-left origin.
    static let fullPage = [CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1), CGPoint(x: 1, y: 0), CGPoint.zero]
    private static let context = CIContext(options: [
        .cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!
    ])

    static func valid(_ corners: [CGPoint]) -> Bool {
        guard corners.count == 4, corners.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }) else { return false }
        // Every turn must be clockwise. A folded or flat corner makes the perspective transform singular.
        return corners.indices.allSatisfy { i in
            let a = corners[i], b = corners[(i + 1) % 4], c = corners[(i + 2) % 4]
            return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x) < -0.0005
        }
    }

    static func detect(_ image: CGImage) async throws -> [CGPoint]? {
        try Task.checkCancellation()
        let request = VNDetectDocumentSegmentationRequest()
        let handler = VNImageRequestHandler(cgImage: image)
        try handler.perform([request])
        try Task.checkCancellation()
        guard let page = request.results?.first, page.confidence >= 0.7 else { return nil }
        let points = [page.topLeft, page.topRight, page.bottomRight, page.bottomLeft].map {
            CGPoint(x: min(1, max(0, $0.x)), y: min(1, max(0, $0.y)))
        }
        return valid(points) ? points : nil
    }

    private static func enhanceText(_ page: CIImage) -> CIImage {
        let bounds = page.extent
        let radius = min(16, max(4, (min(bounds.width, bounds.height) / 240).rounded()))
        let gray = page.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        // Estimate local paper brightness without the ink. Keep solid dark areas from turning white.
        let paper = gray.clampedToExtent()
            .applyingFilter("CIMorphologyRectangleMaximum", parameters: [
                "inputWidth": 2 * radius + 1, "inputHeight": 2 * radius + 1
            ])
            .applyingGaussianBlur(sigma: radius / 2)
            .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0.7, y: 0.7, z: 0.7, w: 0)])
        return paper.applyingFilter("CIDivideBlendMode", parameters: [kCIInputBackgroundImageKey: gray.clampedToExtent()])
            .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: radius / 6, kCIInputIntensityKey: 0.6])
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 2.0])
            .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.45])
            .cropped(to: bounds)
    }

    static func correct(_ image: CGImage, corners: [CGPoint], turns: Int = 0, enhance: Bool = false) async throws -> CGImage {
        try Task.checkCancellation()
        let invalid = LumenError("无法矫正，请将四个角移到纸张边缘后重试。")
        guard valid(corners) else { throw invalid }
        let filter = CIFilter.perspectiveCorrection()
        filter.inputImage = CIImage(cgImage: image)
        let points = corners.map { CGPoint(x: $0.x * CGFloat(image.width), y: $0.y * CGFloat(image.height)) }
        filter.topLeft = points[0]
        filter.topRight = points[1]
        filter.bottomRight = points[2]
        filter.bottomLeft = points[3]
        filter.crop = true
        guard var page = filter.outputImage else { throw invalid }
        let orientation: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        page = page.oriented(orientation[turns & 3])
        let size = page.extent.size
        // A nearly edge-on page can project to a huge bitmap. Bound it before rendering.
        guard size.width.isFinite, size.height.isFinite, min(size.width, size.height) >= 8 else { throw invalid }
        let factor = min(1, 16_384 / max(size.width, size.height), sqrt(64_000_000 / (size.width * size.height)))
        if factor < 1 { page = page.transformed(by: CGAffineTransform(scaleX: factor, y: factor)) }
        try Task.checkCancellation()
        if enhance { page = enhanceText(page) }
        guard min(page.extent.width, page.extent.height) >= 8,
              let result = context.createCGImage(page, from: page.extent) else { throw invalid }
        try Task.checkCancellation()
        return result
    }
}
