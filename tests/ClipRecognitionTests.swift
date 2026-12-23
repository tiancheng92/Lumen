import CoreText
import ImageIO
import UniformTypeIdentifiers

func testClipRecognition() async throws -> Data {
    var bounds = CGRect(x: 0, y: 0, width: 1200, height: 420)
    func bitmap(_ width: Int, _ height: Int) -> CGContext {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    }
    func draw(_ text: String, y: CGFloat, in context: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("PingFangSC-Medium" as CFString, 88, nil)
        ]
        context.textPosition = CGPoint(x: 75, y: y)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
    }
    func encode(_ image: CGImage, as type: UTType, orientation: CGImagePropertyOrientation) -> Data {
        let data = NSMutableData()
        let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(output, image, [kCGImagePropertyOrientation: orientation.rawValue] as CFDictionary)
        precondition(CGImageDestinationFinalize(output))
        return data as Data
    }
    func checkOCR(_ text: String) {
        let compact = text.lowercased().filter { !$0.isWhitespace }
        precondition(compact.contains("中文测试") && compact.contains("lumen"), "Missing bilingual OCR text: \(text)")
    }

    let context = bitmap(1200, 420)
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(bounds)
    let blank = try await ClipRecognition.image(encode(context.makeImage()!, as: .png, orientation: .up))
    precondition(blank.isEmpty)
    draw("中文测试", y: 240, in: context)
    draw("LUMEN SEARCH", y: 85, in: context)
    let image = context.makeImage()!
    let png = encode(image, as: .png, orientation: .up)
    checkOCR(try await ClipRecognition.image(png))
    checkOCR(try ClipRecognition.lines(image, automatic: false).map(\.text).joined())

    let rotated = bitmap(420, 1200)
    rotated.translateBy(x: bounds.height, y: 0)
    rotated.rotate(by: .pi / 2)
    rotated.draw(image, in: bounds)
    checkOCR(try await ClipRecognition.image(encode(rotated.makeImage()!, as: .jpeg, orientation: .right)))

    let data = NSMutableData()
    let pdf = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &bounds, nil)!
    pdf.beginPDFPage(nil)
    draw("PDF Text Layer 文字层", y: 160, in: pdf)
    pdf.endPDFPage()
    pdf.beginPDFPage(nil)
    pdf.draw(image, in: bounds)
    pdf.endPDFPage()
    pdf.closePDF()
    let text = await ClipRecognition.pdf(data as Data)
    precondition(text.contains("PDF Text Layer") && text.contains("文字层"))
    checkOCR(text)
    let invalid = try await ClipRecognition.image(Data([1, 2, 3]))
    precondition(invalid.isEmpty)
    return png
}
