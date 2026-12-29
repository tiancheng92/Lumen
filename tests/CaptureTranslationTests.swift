import AppKit

@MainActor func testCaptureTranslation(_ png: Data) async throws {
    precondition(ClipRecognition.prepareTranslation())
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try Store(directory: directory)
    do {
        _ = try CaptureTranslation(store: store)
        preconditionFailure("Missing translation model")
    } catch is LumenError {}
    try store.saveSource(id: nil, title: "本地", url: "http://127.0.0.1:1", key: "")
    let source = try store.modelSources()[0]
    try store.selectModel(ModelChoice(source: source, model: "test"), for: .translation)
    for pair in ["zh:en", "ja:fr", "en:zh"] {
        try store.set("translation_languages", pair)
        let translator = try CaptureTranslation(store: store)
        precondition(translator.target == String(pair.prefix(2)))
        expectEqual(translator.model, "本地/test")
    }

    let ordered = try CaptureTranslation.decode("```json\n{\"1\":\"世界\", \"0\":\"你好\"}\n```", count: 2)
    precondition(ordered == ["你好", "世界"])
    for invalid in [#"{"0":"first"}"#, #"{"0":"first","2":"wrong"}"#, #"{"0":"one","1":" "}"#, "[]"] {
        do {
            _ = try CaptureTranslation.decode(invalid, count: 2)
            preconditionFailure("Unmatched translation")
        } catch is LumenError {}
    }
    let blocks = CaptureTranslation.paragraphs([
        .init(text: "The quick brown fox", rect: CGRect(x: 10, y: 100, width: 250, height: 22)),
        .init(text: "jumps over the fence.", rect: CGRect(x: 12, y: 70, width: 260, height: 22)),
        .init(text: "Column", rect: CGRect(x: 320, y: 70, width: 260, height: 22)),
        .init(text: "Next", rect: CGRect(x: 320, y: 10, width: 260, height: 22))
    ])
    precondition(blocks.count == 3 && blocks[0].rect == CGRect(x: 10, y: 70, width: 262, height: 52))
    let image = NSBitmapImageRep(data: png)!.cgImage!
    let lines = try await CaptureTranslation.recognize(image)
    guard let title = lines.first(where: { $0.text.lowercased().contains("lumen") }) else {
        preconditionFailure("Missing English OCR line")
    }
    precondition(title.rect.midY < CGFloat(image.height) / 2)
    let rendered = try CaptureTranslation.render(image, blocks: [title], translated: ["SCREEN TEST"]).image
    precondition(rendered.width == image.width && rendered.height == image.height)
    let output = try await CaptureTranslation.recognize(rendered)
    precondition(output.contains { $0.text.lowercased().contains("screen") && $0.rect.intersects(title.rect) })
    precondition(!output.contains { $0.text.lowercased().contains("lumen") })
    precondition(output.contains { $0.rect.minY > title.rect.maxY })

    let wide = CGContext(data: nil, width: 400, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.displayP3)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    wide.setFillColor(NSColor(srgbRed: 0.07, green: 0.30, blue: 0.72, alpha: 1).cgColor)
    wide.fill(CGRect(x: 0, y: 0, width: 400, height: 100))
    let label = CaptureTranslation.paragraphs([.init(text: "Open a star map", rect: CGRect(x: 20, y: 25, width: 350, height: 50))])
    let colored = try CaptureTranslation.render(wide.makeImage()!, blocks: label, translated: ["打开"]).image
    let pixels = NSBitmapImageRep(cgImage: colored)
    let outside = pixels.colorAt(x: 390, y: 50)!
    let covered = pixels.colorAt(x: 335, y: 50)!
    precondition(outside == covered, "The background of a short translation must match its surroundings")
    try testTranslationSelection(wide.makeImage()!, store: store)
    print("Image translation presets, local OCR, region matching, paragraph layout and rendered text OK")
}

@MainActor private func testTranslationSelection(_ image: CGImage, store: Store) throws {
    let blocks = CaptureTranslation.paragraphs([
        .init(text: "One", rect: CGRect(x: 12, y: 52, width: 160, height: 42)),
        .init(text: "Lumen", rect: CGRect(x: 12, y: 5, width: 92, height: 28))
    ])
    let first = "直接选取🌙这段很长的译文"
    let result = try CaptureTranslation.render(image, blocks: blocks, translated: [first, "Lumen"])
    let frame = CGRect(x: 60, y: 80, width: 200, height: 50)
    let pin = CapturePin(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    pin.isReleasedWhenClosed = false
    pin.image = image
    pin.enableText(.translation(store))
    defer { pin.close() }
    let model = pin.pinText!
    model.show(result, language: "中文")
    let view = model.translated!
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    func drag(_ from: Int, _ to: Int) {
        let forward = from < to
        for (type, index, left) in [(NSEvent.EventType.leftMouseDown, from, forward),
                                    (.leftMouseDragged, to, !forward), (.leftMouseUp, to, !forward)] {
            let rect = result.cells[index].rect
            let point = CGPoint(x: rect.minX + rect.width * (left ? 0.2 : 0.8), y: rect.midY)
            let location = CGPoint(x: point.x * pin.frame.width / CGFloat(image.width),
                                   y: point.y * pin.frame.height / CGFloat(image.height))
            let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: pin.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            pin.sendEvent(event)
        }
        precondition(model.hasSelection)
        model.copy(to: board)
    }
    precondition(result.cells.count == first.count + 5)
    precondition(result.cells[0].rect.midY > result.cells[first.count - 1].rect.midY)
    drag(2, first.count - 1)
    precondition(board.string(forType: .string) == String(first.dropFirst(2)))
    model.copy(to: board, all: true)
    precondition(board.string(forType: .string) == first + "\nLumen")
    pin.setFrame(CGRect(x: 120, y: 150, width: 400, height: 100), display: false)
    precondition(view.frame == pin.contentView!.bounds && view.bounds.size == view.frame.size)
    drag(result.cells.count - 1, 4)
    precondition(board.string(forType: .string) == String(first.dropFirst(4)) + "\nLumen")
    model.toggle()
    precondition(view.isHidden && !model.hasSelection && pin.image === image)
    let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: pin.windowNumber, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!
    precondition(!model.handleTextKey(key))
    model.toggle()
    precondition(!view.isHidden && pin.performKeyEquivalent(with: key))
    precondition(view.selection.length == result.text.utf16.count)
    print("Translated image drag, soft wrap, emoji, cross-block selection, zoom and original toggle OK")
}
