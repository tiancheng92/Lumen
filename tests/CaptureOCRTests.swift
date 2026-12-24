import AppKit
import CoreText
import VisionKit

@MainActor func testCaptureOCR(_ png: Data) async throws {
    let source = NSBitmapImageRep(data: png)!.cgImage!
    try await checkOCRPin(source)
    // An empty Vision transcript ensures the text actually comes from the packaged helper.
    var rows = [ClipRecognition.Line(text: "", rect: CGRect(x: 65, y: 214, width: 390, height: 112)),
                ClipRecognition.Line(text: "", rect: CGRect(x: 65, y: 66, width: 790, height: 108))]
    let idle = Process()
    idle.executableURL = URL(fileURLWithPath: "/bin/sh")
    idle.arguments = ["-c", #"echo '{"payload":{"bundleIdentifier":"test","title":"ready","playing":false}}'; exec /bin/sleep 15"#]
    var ready = false
    let media = Task { try await NowPlayingSession.observe(idle) { ready = $0?.title == "ready" } }
    defer { media.cancel() }
    let until = ContinuousClock.now + .seconds(2)
    while !ready && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
    precondition(ready)
    let stalled = Process()
    stalled.executableURL = URL(fileURLWithPath: "/bin/sleep")
    stalled.arguments = ["15"]
    do {
        try await CaptureDocumentText.recognize(source, lines: &rows, using: stalled, timeout: .milliseconds(120))
        preconditionFailure("Stalled OCR succeeded")
    } catch let error as LumenError { precondition(error.message.contains("超时")) }
    try await CaptureDocumentText.recognize(source, lines: &rows)
    precondition(idle.isRunning && !stalled.isRunning)
    media.cancel()
    _ = await media.result
    checkBody(rows.map(\.text).joined())
    let corrected = try await CaptureDocument.correct(source, corners: CaptureDocument.fullPage, enhance: true)
    try await checkOCRPin(corrected, document: true)
    print("PaddleOCR recognition, document redraw, zoom, drag, copy, original toggle and close OK")
    let faint = NSImage(size: NSSize(width: 420, height: 280), flipped: false) { rect in
        NSColor.white.setFill()
        rect.fill()
        for (i, line) in ["LUMEN SEARCH", "中文测试 2026", "Hello World 123"].enumerated() {
            (line as NSString).draw(at: CGPoint(x: 48, y: 212 - i * 96),
                withAttributes: [.font: NSFont.systemFont(ofSize: 34, weight: .medium),
                                 .foregroundColor: NSColor(white: 0.85, alpha: 1)])
        }
        return true
    }
    let gray = faint.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    let retained = try await ClipRecognition.screenInput(gray)
    precondition(retained === gray, "Faint body text alone must not trigger watermark suppression")
    for dark in [false, true] {
        let image = watermarked(source, dark: dark)
        let blocks = try await CaptureTranslation.recognize(image)
        checkBody(blocks.map(\.text).joined(separator: "\n"))
        try await checkOCRPin(image)
    }
    print("OCR and translation preserve bilingual text under diagonal and tiled watermarks OK")
}

// Reuse the 1200 × 420 CoreText fixture from testClipRecognition, reversing it for dark mode.
private func watermarked(_ source: CGImage, dark: Bool) -> CGImage {
    let context = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let bounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
    context.draw(source, in: bounds)
    if dark {
        context.setBlendMode(.difference)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        context.setBlendMode(.normal)
    }
    let mark = CTLineCreateWithAttributedString(NSAttributedString(string: "SAMPLE 628", attributes: [
        .init(kCTFontAttributeName as String): CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 36, nil),
        .init(kCTForegroundColorAttributeName as String): CGColor(gray: dark ? 1 : 0, alpha: 0.16)
    ]))
    // The first column overlaps both lines. The last column sits entirely on empty background.
    for x: CGFloat in [90, 460, 860] {
        for y: CGFloat in (dark ? [104, 252] : [62, 216]) {
            context.saveGState()
            context.translateBy(x: x, y: y)
            if !dark { context.rotate(by: .pi / 7) }
            context.textPosition = .zero
            CTLineDraw(mark, context)
            context.restoreGState()
        }
    }
    return context.makeImage()!
}

private func checkBody(_ text: String) {
    let compact = text.lowercased().filter { !$0.isWhitespace }
    precondition(compact.contains("lumensearch") && compact.contains("中文测试"), "Missing OCR body: \(text)")
    precondition(!compact.contains("sample") && !compact.contains("628"), "Watermark leaked into OCR: \(text)")
}

@MainActor private func checkOCRPin(_ image: CGImage, document: Bool = false) async throws {
    guard document || ImageAnalyzer.isSupported else { return }
    let frame = CGRect(x: 120, y: 180, width: image.width / 2, height: image.height / 2)
    let pin: CapturePin
    if document {
        ScreenshotController.shared.finish(.document, image: image, frame: frame)
        guard let result = NSApp.windows.compactMap({ $0 as? CapturePin }).first(where: { $0.image === image }) else {
            throw LumenError("文档矫正未生成贴图")
        }
        pin = result
        precondition(pin.title == "Lumen 文档矫正 · 贴图" && pin.pinText?.isDocument == true)
    } else {
        pin = CapturePin(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        pin.isReleasedWhenClosed = false
        pin.image = image
        pin.enableText(.ocr)
    }
    defer { pin.close() }
    let model = pin.pinText!
    let deadline = ContinuousClock.now + .seconds(document ? 60 : 15)
    while !model.ready && model.error == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    if document {
        try checkDocumentPin(pin, model, image)
        return
    }
    precondition(model.isOCR && !model.isDocument && model.translated == nil)
    guard let overlay = model.overlay, let range = overlay.text.range(of: "Lumen", options: .caseInsensitive) else {
        throw LumenError(model.error ?? "OCR 贴图未能识别测试文字")
    }
    precondition(pin.frame == frame && overlay.frame.size == frame.size && pin.image === image)
    checkBody(overlay.text)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    overlay.selectedRanges = [range]
    model.copy(to: board)
    precondition(board.string(forType: .string)?.lowercased() == "lumen")
    model.copy(to: board, all: true)
    checkBody(board.string(forType: .string) ?? "")
    overlay.resetSelection()
    model.copy(to: board)
    checkBody(board.string(forType: .string) ?? "")
    let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: 0, windowNumber: pin.windowNumber, context: nil, characters: "a",
        charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!
    precondition(pin.performKeyEquivalent(with: key) && overlay.hasActiveTextSelection)
    let resized = frame.insetBy(dx: -60, dy: -21)
    pin.setFrame(resized, display: false)
    precondition(overlay.frame.size == resized.size)
    pin.close()
    precondition(pin.pinText == nil && model.overlay == nil)
}

@MainActor private func checkDocumentPin(_ pin: CapturePin, _ model: PinText, _ original: CGImage) throws {
    guard let view = model.translated, view.result.cells.count > 5 else {
        throw LumenError(model.error ?? "文档文字识别失败")
    }
    precondition(!model.isOCR && model.overlay == nil && pin.image === view.result.image && pin.image !== original)
    precondition(pin.image.width == original.width && pin.image.height == original.height)
    checkBody(model.text)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    func key(_ code: UInt16, _ text: String) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: code == 0 ? .command : [],
                         timestamp: 0, windowNumber: pin.windowNumber, context: nil, characters: text,
                         charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
    }
    pin.setFrame(pin.frame.insetBy(dx: -60, dy: -21), display: false)
    precondition(view.frame == pin.contentView!.bounds)
    let cells = view.result.cells
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
        let start = type == .leftMouseDown
        let box = cells[start ? 0 : 3].rect
        let point = CGPoint(x: (box.minX + box.width * (start ? 0.2 : 0.8)) * pin.frame.width / CGFloat(view.result.image.width),
                            y: box.midY * pin.frame.height / CGFloat(view.result.image.height))
        pin.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: pin.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
    }
    model.copy(to: board)
    let expected = NSUnionRange(cells[0].range, cells[3].range)
    precondition(model.hasSelection && board.string(forType: .string) == (model.text as NSString).substring(with: expected))
    model.copy(to: board, all: true)
    precondition(board.string(forType: .string) == model.text)
    pin.sendEvent(key(49, " "))
    precondition(pin.image === original && view.isHidden && !model.hasSelection)
    pin.sendEvent(key(49, " "))
    precondition(!view.isHidden && pin.performKeyEquivalent(with: key(0, "a")))
    precondition(view.selection.length == model.text.utf16.count)
    pin.sendEvent(key(53, "\u{1b}"))
    precondition(pin.pinText == nil && model.translated == nil)
}
