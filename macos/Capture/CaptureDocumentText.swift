import AppKit
import CoreText

enum CaptureDocumentText {
    static func render(_ image: CGImage) async throws -> CaptureTranslation.Rendered {
        try Task.checkCancellation()
        var lines = try ClipRecognition.lines(image, automatic: true).filter { !$0.rect.isEmpty }
        try Task.checkCancellation()
        guard !lines.isEmpty else { throw LumenError("没有识别到文字，已保留矫正原图") }
        try await recognize(image, lines: &lines)
        try Task.checkCancellation()
        return try redraw(image, lines: lines)
    }

    static func recognize(_ image: CGImage, lines: inout [ClipRecognition.Line]) async throws {
        let root = Bundle.main.bundleURL
        let packaged = root.pathExtension == "app"
        let url = root.appendingPathComponent(packaged ? "Contents/Helpers/LumenOCR" : "LumenOCR")
        if packaged {
            let library = root.appendingPathComponent("Contents/Frameworks/libonnxruntime.dylib")
            guard Process.signedByLumen(url, identifier: "local.lumen.launcher.ocr"),
                  Process.signedByLumen(library, identifier: "local.lumen.launcher.onnxruntime") else {
                LumenLog.ocr.error("OCR component signature mismatch")
                throw LumenError("无法验证本机文字识别组件签名")
            }
        }
        let process = Process()
        process.executableURL = url
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.environment = ["LANG": "en_US.UTF-8"]
        process.terminationHandler = { child in
            if child.terminationReason == .exit, child.terminationStatus != 0 {
                LumenLog.ocr.error("LumenOCR failure stage \(child.terminationStatus)")
            }
        }
        try await recognize(image, lines: &lines, using: process, timeout: .seconds(30))
    }

    static func recognize(_ image: CGImage, lines: inout [ClipRecognition.Line], using process: Process,
                          timeout: Duration) async throws {
        struct Reading: Decodable { let text: String; let score: Float }
        do {
            let session = try ProcessSession(process, limit: 64 * 1024) { data in
                try JSONDecoder().decode(Reading.self, from: data)
            }
            defer { session.stop() }
            let deadline = ContinuousClock.now + .seconds(120)
            for i in lines.indices {
                try Task.checkCancellation()
                guard let row = raster(image, line: lines[i]), let bytes = row.data else { continue }
                var width = UInt32(row.width).littleEndian
                var frame = withUnsafeBytes(of: &width) { Data($0) }
                frame.append(bytes.assumingMemoryBound(to: UInt8.self), count: row.bytesPerRow * row.height)
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { throw URLError(.timedOut) }
                let reading = try await session.request(frame, timeout: min(timeout, remaining))
                // Keep Vision's language-corrected line when Paddle is uncertain.
                guard reading.score >= 0.7, lines[i].confidence < 0.95 || reading.score >= 0.95 else { continue }
                let value = reading.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { lines[i].text = value }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            LumenLog.ocr.error("OCR request failed, code \((error as NSError).code)")
            if (error as? URLError)?.code == .timedOut {
                throw LumenError("文字识别超时，已保留矫正原图")
            }
            throw LumenError("PaddleOCR 识别失败，已保留矫正原图")
        }
    }

    private static func raster(_ image: CGImage, line: ClipRecognition.Line) -> CGContext? {
        let rect = line.rect
        let height = (rect.height - abs(line.rise)) * (line.text.utf8.allSatisfy { $0 < 128 } ? 1.1 : 1)
        guard height > 1, rect.width > 1 else { return nil }
        let width = Int(((rect.width / height + 0.4) * 48).rounded())
        guard width <= 4096,
              let context = CGContext(data: nil, width: width, height: 48, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 48))
        // Remove residual baseline tilt before resizing the line for PP-OCR.
        context.translateBy(x: CGFloat(width) / 2, y: 24)
        context.scaleBy(x: 48 / height, y: 48 / height)
        context.concatenate(CGAffineTransform(a: 1, b: -line.rise / rect.width, c: 0, d: 1, tx: 0, ty: 0))
        context.draw(image, in: CGRect(x: -rect.midX, y: -rect.midY, width: CGFloat(image.width), height: CGFloat(image.height)))
        return context
    }

    // Borrow paper grain from outside the line so antialiased edges don't leave ghost letters.
    private static func erase(_ area: CGRect, on sample: NSBitmapImageRep, background: NSColor) {
        guard !area.isEmpty, let data = sample.bitmapData, let color = background.usingColorSpace(.deviceRGB) else { return }
        let paper = SIMD4<UInt8>(UInt8(clamping: Int(color.redComponent * 255)),
                                 UInt8(clamping: Int(color.greenComponent * 255)),
                                 UInt8(clamping: Int(color.blueComponent * 255)), 255)
        let pixels = UnsafeMutableRawPointer(data).assumingMemoryBound(to: SIMD4<UInt8>.self)
        func matches(_ p: SIMD4<UInt8>) -> Bool {
            abs(Int(p.x) - Int(paper.x)) <= 18 && abs(Int(p.y) - Int(paper.y)) <= 18 && abs(Int(p.z) - Int(paper.z)) <= 18
        }
        let stride = sample.bytesPerRow / 4
        let step = Int(area.height)
        for y in (sample.pixelsHigh - Int(area.maxY))..<(sample.pixelsHigh - Int(area.minY)) {
            for x in Int(area.minX)..<Int(area.maxX) {
                let i = y * stride + x
                if y >= step, matches(pixels[i - step * stride]) {
                    pixels[i] = pixels[i - step * stride]
                } else if y + step < sample.pixelsHigh, matches(pixels[i + step * stride]) {
                    pixels[i] = pixels[i + step * stride]
                } else {
                    pixels[i] = paper
                }
            }
        }
    }

    private static func redraw(_ image: CGImage, lines: [ClipRecognition.Line]) throws -> CaptureTranslation.Rendered {
        let (sample, context) = try CaptureTranslation.canvas(image)
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var ink = [NSColor]()
        // Adjacent recognition boxes can overlap. Clear them all before drawing any glyphs.
        for line in lines {
            try Task.checkCancellation()
            let pad = max(1, line.rect.height * 0.06)
            let area = line.rect.insetBy(dx: -pad, dy: -pad).integral.intersection(bounds)
            let style = CaptureTranslation.appearance(sample, in: area, height: line.rect.height)
            erase(area, on: sample, background: style.background)
            let contrast: NSColor = style.background.luminance > 0.56 ? .black : .white
            ink.append(style.ink.blended(withFraction: 0.5, of: contrast) ?? style.ink)
        }
        var cells = [CaptureTranslation.Cell]()
        var offset = 0
        for (line, color) in zip(lines, ink) {
            try Task.checkCancellation()
            let rect = line.rect
            let height = max(rect.height * 0.5, rect.height - abs(line.rise))
            let label = NSAttributedString(string: line.text, attributes: [
                .font: NSFont.systemFont(ofSize: height * 0.8, weight: .medium), .foregroundColor: color
            ])
            let run = CTLineCreateWithAttributedString(label)
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CTLineGetTypographicBounds(run, &ascent, &descent, nil)
            let scale = min(1, rect.width / max(1, width), height / max(1, ascent + descent))
            let box = CGRect(x: rect.midX - width * scale / 2, y: rect.midY - (ascent + descent) * scale / 2,
                             width: width * scale, height: (ascent + descent) * scale)
            context.saveGState()
            context.translateBy(x: box.minX, y: box.minY + descent * scale)
            context.scaleBy(x: scale, y: scale)
            context.textPosition = .zero
            CTLineDraw(run, context)
            context.restoreGState()
            cells += CaptureTranslation.lineCells(run, offset: offset, rect: box, scale: scale)
            offset += label.length + 1
        }
        guard let result = sample.cgImage else { throw LumenError("无法生成清晰文字贴图") }
        return .init(image: result, text: lines.map(\.text).joined(separator: "\n"), cells: cells)
    }
}
