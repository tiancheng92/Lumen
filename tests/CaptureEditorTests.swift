import AppKit

@MainActor func testCaptureEditor() throws {
    let bounds = CGRect(x: 0, y: 0, width: 900, height: 600)
    let r = CGRect(x: 100, y: 80, width: 480, height: 360)
    for handle in CaptureHandle.allCases {
        precondition(CaptureHandle.hit(handle.point(in: r), in: r) == handle)
        for delta in [-1200.0, 1200.0] {
            let result = handle.resize(r, dx: delta, dy: delta, in: bounds)
            precondition(bounds.contains(result) && result.width >= 2 && result.height >= 2)
        }
    }
    let moved = CaptureHandle.move(r, dx: 900, dy: -200, in: bounds)
    precondition(moved.maxX == 900 && moved.minY == 0 && moved.size == r.size)
    precondition(CaptureHandle.hit(CGPoint(x: 440, y: r.maxY - 1), in: r) == .top)
    precondition(Set(CaptureTool.allCases.map(\.info.key)).count == CaptureTool.allCases.count)
    for tool in CaptureTool.allCases {
        precondition(NSImage(systemSymbolName: tool.info.symbol, accessibilityDescription: nil) != nil, tool.rawValue)
    }
    let bitmap = CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    bitmap.setFillColor(NSColor.red.cgColor)
    bitmap.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    precondition(ScreenshotController.copy(bitmap.makeImage()!, to: board))
    let copy = NSBitmapImageRep(data: board.data(forType: .png)!)
    precondition(copy?.pixelsWide == 40 && copy?.pixelsHigh == 20)
    if let screen = NSScreen.main {
        let size = screen.frame.size
        let source = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                               bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        source.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        source.fill(CGRect(x: 90, y: 90, width: 20, height: 20))
        let capture = CaptureSource(screen: screen, image: source.makeImage()!, windows: [r])
        let click = CGPoint(x: r.midX, y: r.midY)
        for mode in [CaptureMode.translation, .ocr, .document] {
            let canvas = CaptureCanvas(source: capture, mode: mode)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: click, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
            }
            precondition(canvas.selection == nil && ScreenshotController.shared.editor == nil)
        }
        let view = CaptureCanvas(source: capture)
        defer { ScreenshotController.shared.cancel() }
        let colorPoint = CGPoint(x: 100, y: 100)
        let menu = view.colorMenu(at: colorPoint)
        precondition(menu.item(withTitle: "重新选区") == nil && menu.item(withTitle: "取消截图") != nil)
        precondition(menu.items.compactMap { $0.representedObject as? String } == [
            "rgb(255, 0, 0)", "hsl(0, 100%, 50%)"
        ])
        func drag(_ start: CGPoint, _ end: CGPoint) {
            func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            view.mouseDown(with: event(.leftMouseDown, start))
            view.mouseDragged(with: event(.leftMouseDragged, end))
            view.mouseUp(with: event(.leftMouseUp, end))
        }
        drag(CGPoint(x: 220, y: 220), CGPoint(x: 20, y: 20))
        precondition(view.selection == CGRect(x: 20, y: 20, width: 200, height: 200))
        let selectedMenu = view.colorMenu(at: colorPoint)
        precondition(selectedMenu.items.first?.representedObject as? String == "rgb(255, 0, 0)")
        let reset = selectedMenu.indexOfItem(withTitle: "重新选区")
        precondition(reset >= 0)
        selectedMenu.performActionForItem(at: reset)
        precondition(view.selection == nil && ScreenshotController.shared.editor == nil)
        drag(CGPoint(x: 220, y: 220), CGPoint(x: 20, y: 20))
        view.perform(.tool(.arrow))
        drag(CGPoint(x: 60, y: 60), CGPoint(x: 180, y: 180))
        precondition(view.marks.canUndo)
        drag(CGPoint(x: 220, y: 20), CGPoint(x: 240, y: 10))
        precondition(view.selection == CGRect(x: 20, y: 10, width: 220, height: 210))
        view.perform(.undo)
        precondition(view.marks.canRedo && !view.marks.canUndo)
        view.perform(.tool(.number))
        func tap(_ count: Int, at point: CGPoint = CGPoint(x: 65, y: 140)) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        tap(1)
        tap(2)
        let entry = view.subviews.compactMap { $0 as? NSTextField }.first!
        let toolbar = view.subviews.first { $0 is CaptureToolbar }!
        precondition(view.marks.selectionNumber == 1 && entry.frame.minX > view.selection!.maxX)
        precondition(view.usable.contains(entry.frame) && !toolbar.frame.intersects(entry.frame))
        entry.stringValue = "双击添加批注"
        precondition(view.control(entry, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        precondition(view.marks.selectionText == "双击添加批注")
        view.perform(.tool(.select))
        tap(1)
        tap(2)
        let edit = view.subviews.compactMap { $0 as? NSTextField }.first!
        precondition(edit.stringValue == "双击添加批注")
        edit.stringValue = "取消修改"
        precondition(view.control(edit, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        precondition(view.marks.selectionNumber == 1 && view.marks.selectionText == "双击添加批注")
        let noted = view.marks.render(view.selection!)!
        precondition(ScreenshotController.copy(noted, to: board))
        let png = NSBitmapImageRep(data: board.data(forType: .png)!)!
        precondition(png.pixelsWide > 220 && png.pixelsWide == noted.width && png.pixelsHigh == 210)
        let right = CGPoint(x: size.width - 115, y: 140)
        drag(CGPoint(x: 120, y: 140), right)
        view.perform(.tool(.number))
        tap(1, at: right)
        tap(2, at: right)
        let atEdge = view.subviews.compactMap { $0 as? NSTextField }.first!
        precondition(view.usable.contains(atEdge.frame) && !toolbar.frame.intersects(atEdge.frame))
        precondition(view.control(atEdge, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        let tall = CGContext(data: nil, width: 440, height: Int(size.height * 4), bitsPerComponent: 8,
                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        view.displayLongImage(tall)
        let top = view.selection!
        precondition(view.isLongImage && top.height == size.height * 2 && !view.marks.hasMarks)
        view.scrollImage(by: 100_000)
        let bottom = view.selection!
        precondition(bottom.minY > top.minY && bottom.size == top.size)
        view.perform(.tool(.rectangle))
        drag(CGPoint(x: bottom.minX + 20, y: bottom.minY + 20), CGPoint(x: bottom.midX, y: bottom.minY + 65))
        view.scrollImage(by: -100_000)
        precondition(view.selection == top && view.marks.hasMarks)
        let annotated = view.marks.render(CGRect(origin: .zero, size: top.size))!
        precondition(annotated.height == tall.height && annotated.width == tall.width)
        precondition(NSBitmapImageRep(cgImage: annotated).colorAt(x: 80, y: tall.height - 40)!.alphaComponent > 0.9)
        view.perform(.tool(.number))
        let point = CGPoint(x: top.midX, y: top.maxY - 48)
        tap(1, at: point)
        tap(2, at: point)
        let longEntry = view.subviews.compactMap { $0 as? NSTextField }.first!
        longEntry.stringValue = "长图批注"
        view.perform(.tool(.select))
        view.scrollImage(by: 100_000)
        let longWithNotes = view.marks.render(CGRect(origin: .zero, size: top.size), forPin: true)!
        precondition(longWithNotes.width > tall.width && longWithNotes.height == tall.height)
        let hud = CaptureScroll.placement(for: r, in: bounds)
        precondition(bounds.contains(hud) && !hud.intersects(r))
        let scroll = CaptureScroll(source: capture, rect: r, windowIndex: nil)
        let buttons = scroll.contentView!.subviews.compactMap { $0 as? CaptureButton }
        precondition(buttons.count == 3 && buttons.allSatisfy { $0.frame.height == 30 && $0.action != nil })
        precondition(buttons.first { $0.title == "返回" }?.keyEquivalent == "\u{1b}")
        let done = buttons.first { $0.primary }!
        precondition(done.keyEquivalent == "\r" && done.layer?.backgroundColor == LumenStyle.primaryBlue.cgColor)
        done.isEnabled = false
        precondition(done.alphaValue < 1)
        done.isEnabled = true
        precondition(done.alphaValue == 1)
    }
    print("Capture selection edges, toolbar shortcuts and PNG pasteboard OK")
}
