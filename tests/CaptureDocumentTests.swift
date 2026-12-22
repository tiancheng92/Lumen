import AppKit
import CoreImage
import CoreText

@MainActor private let documentMarks: [(CGPoint, NSColor)] = [
    (CGPoint(x: 0.12, y: 0.91), .red), (CGPoint(x: 0.88, y: 0.91), .green),
    (CGPoint(x: 0.88, y: 0.09), .blue), (CGPoint(x: 0.12, y: 0.09), .yellow),
    (CGPoint(x: 0.50, y: 0.50), .magenta)
]

@MainActor func captureDocumentSample() -> (image: CGImage, corners: [CGPoint]) {
    let page = CGContext(data: nil, width: 640, height: 880, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    page.setFillColor(gray: 1, alpha: 1)
    page.fill(CGRect(x: 0, y: 0, width: 640, height: 880))
    for (point, color) in documentMarks {
        page.setFillColor(color.cgColor)
        page.fill(CGRect(x: point.x * 640 - 18, y: point.y * 880 - 18, width: 36, height: 36))
    }
    let lines = ["LUMEN SEARCH", "文档校正测试", "1. Align the four corners.", "2. Check each line of text.",
                 "3. Keep the page upright.", "文字应保持水平，左右方向正确。", "四角色块与中心标记应清晰可见。"]
    for (i, text) in lines.enumerated() {
        let line = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: i == 0 ? 40 : 26, weight: .medium), .foregroundColor: NSColor.black
        ])
        page.textPosition = CGPoint(x: 72, y: 700 - i * 64 - (i >= 4 ? 80 : 0))
        CTLineDraw(CTLineCreateWithAttributedString(line), page)
    }
    let corners = [CGPoint(x: 0.24, y: 0.93), CGPoint(x: 0.78, y: 0.84),
                   CGPoint(x: 0.91, y: 0.06), CGPoint(x: 0.07, y: 0.14)]
    let frame = CGRect(x: 0, y: 0, width: 860, height: 1000)
    let keys = ["inputTopLeft", "inputTopRight", "inputBottomRight", "inputBottomLeft"]
    let points = corners.map { CIVector(x: $0.x * frame.width, y: $0.y * frame.height) }
    let photo = CIImage(cgImage: page.makeImage()!).applyingFilter("CIPerspectiveTransform",
        parameters: Dictionary(uniqueKeysWithValues: zip(keys, points)))
    let background = CIImage(color: CIColor(red: 0.17, green: 0.20, blue: 0.24)).cropped(to: frame)
    return (CIContext().createCGImage(photo.composited(over: background), from: frame)!, corners)
}

@MainActor func testCaptureDocument() async throws {
    let (image, corners) = captureDocumentSample()
    let corrected = try await CaptureDocument.correct(image, corners: corners)
    let pixels = NSBitmapImageRep(cgImage: corrected)
    // Bitmap rows start at the top. All five marks must return to their original page coordinates.
    for (point, expected) in documentMarks {
        let x = Int(point.x * CGFloat(corrected.width)), y = Int((1 - point.y) * CGFloat(corrected.height))
        let actual = pixels.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
        let color = expected.usingColorSpace(.sRGB)!
        precondition(abs(actual.redComponent - color.redComponent) < 0.1 &&
                     abs(actual.greenComponent - color.greenComponent) < 0.1 &&
                     abs(actual.blueComponent - color.blueComponent) < 0.1, "Misaligned page marker at \(point)")
    }
    let rotated = try await CaptureDocument.correct(image, corners: corners, turns: 1)
    precondition(rotated.width == corrected.height && rotated.height == corrected.width)
    let red = NSBitmapImageRep(cgImage: rotated).colorAt(x: Int(CGFloat(rotated.width) * 0.91),
                                                         y: Int(CGFloat(rotated.height) * 0.12))!.usingColorSpace(.sRGB)!
    precondition(red.redComponent > 0.9 && red.blueComponent < 0.1 && red.greenComponent < 0.1)
    for invalid in [[corners[0], corners[2], corners[1], corners[3]], Array(repeating: corners[0], count: 4),
                    [CGPoint(x: -0.2, y: 1)] + corners.dropFirst(), []] {
        do {
            _ = try await CaptureDocument.correct(image, corners: invalid)
            preconditionFailure("Crossed or degenerate corners must be rejected")
        } catch is LumenError {}
    }
    let blank = CIContext().createCGImage(CIImage(color: .white), from: CGRect(x: 0, y: 0, width: 512, height: 512))!
    _ = try await CaptureDocument.detect(blank)
    let manual = try await CaptureDocument.correct(blank, corners: CaptureDocument.fullPage)
    precondition(manual.width == blank.width && manual.height == blank.height)
    let paper = CIImage(color: CIColor(red: 0.91, green: 0.82, blue: 0.72))
    let stroke = CIImage(color: CIColor(red: 0.56, green: 0.51, blue: 0.45))
        .cropped(to: CGRect(x: 64, y: 0, width: 3, height: 128))
    let sample = CIContext().createCGImage(stroke.composited(over: paper), from: CGRect(x: 0, y: 0, width: 128, height: 128))!
    let enhanced = try await CaptureDocument.correct(sample, corners: CaptureDocument.fullPage, enhance: true)
    precondition(enhanced.width == sample.width && enhanced.height == sample.height)
    func contrast(_ bitmap: CGImage) -> CGFloat {
        let rep = NSBitmapImageRep(cgImage: bitmap)
        func gray(_ x: Int) -> CGFloat { rep.colorAt(x: x, y: 64)!.usingColorSpace(.sRGB)!.greenComponent }
        return gray(0) - gray(65)
    }
    precondition(contrast(enhanced) > contrast(sample) + 0.20, "Thin ink must stand out against shaded paper")
    let detected = try await CaptureDocument.detect(image)
    if let points = detected {
        precondition(points.count == 4 && points.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) })
        precondition(points[0].x < points[1].x && points[0].y > points[3].y)
    }
    print("Document perspective, orientation, text contrast, invalid corners and blank page OK. Auto-detected: \(detected != nil)")
}
