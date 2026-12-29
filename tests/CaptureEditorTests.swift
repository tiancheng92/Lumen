import AppKit

@MainActor func testCaptureEditor() throws {
    let bounds = CGRect(x: 0, y: 0, width: 900, height: 600)
    let r = CGRect(x: 100, y: 80, width: 480, height: 360)
    for area in [r, bounds, bounds.offsetBy(dx: -1600, dy: 450), CGRect(x: 30, y: -80, width: 32, height: 32)] {
        let hud = KeycapPanel.placement(CGSize(width: 315, height: 48), in: area)
        precondition(!hud.isEmpty && area.contains(hud))
        precondition(area.maxX - hud.maxX == hud.minY - area.minY && hud.midY < area.midY)
    }
    let hud = KeycapPanel.placement(CGSize(width: 180, height: 48), in: bounds)
    let below = KeycapPanel.preview(hud, in: bounds, avoiding: r)!
    precondition(below.maxY < r.minY && below.maxX == r.maxX)
    precondition(KeycapPanel.preview(hud, in: bounds, avoiding: bounds) == nil)
    let bottom = CGRect(x: 0, y: 0, width: 900, height: 360)
    precondition(KeycapPanel.preview(hud, in: bounds, avoiding: bottom)!.minY > bottom.maxY)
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
        func checkCursor(_ expected: NSCursor, at point: CGPoint) {
            let previous = NSCursor.current
            defer { previous.set() }
            let update = NSEvent.enterExitEvent(with: .cursorUpdate, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
            let move = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
            NSCursor.arrow.set()
            view.cursorUpdate(with: update)
            precondition(NSCursor.current == expected)
            view.mouseMoved(with: move)
            precondition(NSCursor.current == expected)
        }
        checkCursor(.crosshair, at: colorPoint)
        precondition(view.trackingAreas.contains { $0.options.contains(.cursorUpdate) })
        let menu = view.colorMenu(at: colorPoint)
        precondition(menu.item(withTitle: "重新选区") == nil && menu.item(withTitle: "取消截图") != nil)
        precondition(menu.items.compactMap { $0.representedObject as? String } == [
            "rgb(255, 0, 0)", "hsl(0, 100%, 50%)"
        ])
        func drag(_ start: CGPoint, _ end: CGPoint, on canvas: CaptureCanvas? = nil) {
            let target = canvas ?? view
            func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            target.mouseDown(with: event(.leftMouseDown, start))
            target.mouseDragged(with: event(.leftMouseDragged, end))
            target.mouseUp(with: event(.leftMouseUp, end))
        }
        let session = ScreenshotController.shared
        let oldStore = session.store
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let store = try Store(directory: directory)
        session.store = store
        defer {
            session.store = oldStore
            session.loadRecordingOptions()
            try? FileManager.default.removeItem(at: directory)
        }
        session.loadRecordingOptions()
        let sample = CaptureCanvas(source: capture)
        let tools = sample.subviews.compactMap { $0 as? CaptureToolbar }.first!
        let bar = tools.subviews[0], palette = tools.subviews[1]
        for width in [320, 375, 480, 510, 671, 672, 760, 900] {
            sample.setFrameSize(CGSize(width: width, height: 480))
            let area = sample.usable.insetBy(dx: 10, dy: 10)
            let crop = CGRect(x: area.midX - 40, y: 86, width: 80, height: 110)
            sample.perform(.tool(.select))
            tools.place(by: crop, reset: true)
            let origin = bar.convert(CGPoint.zero, to: sample)
            precondition(palette.isHidden && !tools.frame.intersects(crop))
            sample.perform(.tool(.arrow))
            tools.place(by: crop)
            precondition(!palette.isHidden && area.contains(tools.frame) && !tools.frame.intersects(crop))
            precondition(bar.convert(CGPoint.zero, to: sample) == origin && !bar.frame.intersects(palette.frame))
            let scroll = bar.subviews.compactMap { $0 as? CaptureButton }.first { $0.title == "长截图" }!
            let cell = scroll.cell!, bounds = scroll.bounds
            let icon = cell.imageRect(forBounds: bounds)
            let content = scroll.imagePosition == .imageOnly ? icon : icon.union(cell.titleRect(forBounds: bounds))
            precondition(content.minX > 0 && abs(content.midX - bounds.midX) <= 0.5)
            for strip in [bar, palette] {
                let buttons = strip.subviews.compactMap { $0 as? CaptureButton }
                precondition(buttons.count == (strip === bar ? 17 : 12) && tools.bounds.contains(strip.frame))
                for (i, button) in buttons.enumerated() {
                    precondition(strip.bounds.contains(button.frame) && button.action != nil && button.toolTip != nil)
                    precondition(buttons.dropFirst(i + 1).allSatisfy { !$0.frame.intersects(button.frame) })
                }
            }
            tools.place(by: sample.bounds)
            precondition(area.contains(tools.frame) && abs(tools.frame.midX - area.midX) <= 0.5)
            precondition(tools.covers(CGPoint(x: tools.frame.midX, y: tools.frame.minY + 15)))
            precondition(!tools.covers(CGPoint(x: tools.frame.minX + 2, y: tools.frame.maxY - 15)))
        }
        let styles = palette.subviews.compactMap { $0 as? CaptureButton }
        styles.first { $0.swatch == .systemBlue }!.performClick(nil)
        styles.first { $0.strokeWidth == 6 }!.performClick(nil)
        tools.place(by: sample.bounds)
        precondition(sample.marks.color == .systemBlue && sample.marks.width == 6)
        precondition(styles.filter(\.selected).count == 2)
        sample.perform(.tool(.mosaic))
        tools.place(by: sample.bounds)
        precondition(palette.isHidden)
        let recording = CaptureCanvas(source: capture, mode: .recording)
        let controls = recording.subviews.first { $0 is CaptureToolbar }!
        let actions = controls.subviews.flatMap(\.subviews).compactMap { $0 as? CaptureButton }
        let start = actions.first { $0.primary }!
        precondition(actions.count == 8 && !start.isEnabled && recording.recordingTarget == nil)
        let systemAudio = actions.first { $0.title == "系统声音" }!
        let microphone = actions.first { $0.title == "麦克风" }!
        let keys = actions.first { $0.title == "按键" }!
        let keyDefault = try store.get("recording_show_keys")
        precondition(keyDefault == "0" && !recording.recordingKeys && !keys.selected && keys.image != nil)
        try store.set("desktop_show_keys", "1")
        let display = try KeyDisplay(store: store)
        let overlay = try display.beginRecording(on: screen, target: .display, showKeys: false)
        precondition(display.enabled && overlay == nil)
        try display.setEnabled(false)
        display.endRecording()
        precondition(!display.enabled)
        precondition(keys.toolTip == "按键已关闭")
        precondition(recording.recordingAudio == RecordingAudio() && !systemAudio.selected && !microphone.selected)
        let second = CaptureCanvas(source: capture, mode: .recording)
        second.setFrameSize(CGSize(width: 480, height: 320))
        let compact = CaptureToolbar(canvas: second)
        compact.place(by: second.bounds)
        precondition(second.bounds.contains(compact.frame))
        let compactKeys = compact.subviews.flatMap(\.subviews).compactMap { $0 as? CaptureButton }.first { $0.title == "按键" }!
        precondition(compactKeys.imagePosition == .imageOnly && !compactKeys.selected)
        keys.performClick(nil)
        compact.place(by: second.bounds)
        precondition(keys.selected && keys.toolTip == "按键已开启" && second.recordingKeys && compactKeys.selected)
        precondition(!systemAudio.selected && !microphone.selected)
        systemAudio.performClick(nil)
        precondition(systemAudio.selected && !microphone.selected && second.recordingAudio.system)
        microphone.performClick(nil)
        precondition(systemAudio.selected && microphone.selected && second.recordingAudio.microphone)
        systemAudio.performClick(nil)
        session.loadRecordingOptions()
        precondition(recording.recordingAudio == RecordingAudio(microphone: true) && recording.recordingKeys)
        precondition(!systemAudio.selected && microphone.selected && !start.isEnabled)
        var recorded: [ScreenRecording.Target] = []
        var audio: [RecordingAudio] = []
        var showKeys: [Bool] = []
        session.startRecording = { recorded.append($1); audio.append($2); showKeys.append($3) }
        defer { session.startRecording = { _, _, _, _ in } }
        drag(.zero, .zero, on: recording)
        precondition(!controls.isHidden && recording.recordingTarget == nil)
        recording.perform(.record)
        drag(CGPoint(x: 60, y: 50), CGPoint(x: 70, y: 60), on: recording)
        recording.perform(.record)
        precondition(recorded.isEmpty)
        recording.perform(.region)
        precondition(!start.isEnabled && recording.selectingRegion)
        drag(CGPoint(x: 220, y: 220), CGPoint(x: 20, y: 20), on: recording)
        drag(CGPoint(x: 220, y: 20), CGPoint(x: 250, y: 10), on: recording)
        let region = ScreenRecording.Target.region(CGRect(x: 20, y: 10, width: 230, height: 210))
        precondition(start.isEnabled && recording.recordingTarget == region && recorded.isEmpty)
        recording.perform(.record)
        precondition(recorded == [region] && session.editor == nil)
        precondition(audio == [RecordingAudio(microphone: true)] && showKeys == [true])
        recording.perform(.display)
        precondition(recording.recordingTarget == .display)
        recording.perform(.cancel)
        precondition(recorded == [region] && session.editor == nil)
        recording.perform(.display)
        keys.performClick(nil)
        microphone.performClick(nil)
        systemAudio.performClick(nil)
        recording.perform(.record)
        precondition(recorded == [region, .display] && session.editor == nil)
        precondition(audio.last == RecordingAudio(system: true) && showKeys == [true, false])
        let disabled = try store.get("recording_show_keys")
        precondition(disabled == "0")
        try store.set("recording_system_audio", "invalid")
        try store.set("recording_show_keys", "invalid")
        session.loadRecordingOptions()
        precondition(session.recordingAudio == RecordingAudio() && !session.recordingKeys)

        drag(CGPoint(x: 220, y: 220), CGPoint(x: 20, y: 20))
        precondition(view.selection == CGRect(x: 20, y: 20, width: 200, height: 200))
        checkCursor(.openHand, at: colorPoint)
        checkCursor(.resizeLeftRight, at: CGPoint(x: 20, y: 100))
        checkCursor(.resizeUpDown, at: CGPoint(x: 100, y: 220))
        checkCursor(.arrow, at: CGPoint(x: view.toolbar.frame.midX, y: view.toolbar.frame.midY))
        view.perform(.tool(.text))
        checkCursor(.iBeam, at: colorPoint)
        let selectedMenu = view.colorMenu(at: colorPoint)
        precondition(selectedMenu.items.first?.representedObject as? String == "rgb(255, 0, 0)")
        let reset = selectedMenu.indexOfItem(withTitle: "重新选区")
        precondition(reset >= 0)
        selectedMenu.performActionForItem(at: reset)
        precondition(view.selection == nil && ScreenshotController.shared.editor == nil)
        checkCursor(.crosshair, at: colorPoint)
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
        precondition(entry.delegate?.control?(entry, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))) == true)
        precondition(view.marks.selectionText == "双击添加批注")
        view.perform(.tool(.select))
        tap(1)
        tap(2)
        let edit = view.subviews.compactMap { $0 as? NSTextField }.first!
        precondition(edit.stringValue == "双击添加批注")
        edit.stringValue = "取消修改"
        precondition(edit.delegate?.control?(edit, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))) == true)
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
        precondition(atEdge.delegate?.control?(atEdge, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))) == true)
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
