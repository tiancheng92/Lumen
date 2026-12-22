import AppKit

@MainActor func testCaptureStitch() async throws {
    let width = 384, height = 224
    func frame(_ offset: Int, rows: Int = 224) -> CGImage {
        let context = CGContext(data: nil, width: width, height: rows, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for y in 0..<rows {
            if y < 18 { context.setFillColor(NSColor.red.cgColor) }
            else if y >= rows - 12 { context.setFillColor(NSColor.blue.cgColor) }
            else {
                let code = UInt32(y + offset) &* 2_654_435_769
                func channel(_ shift: Int) -> CGFloat { CGFloat((code >> shift) & 255) / 255 }
                context.setFillColor(red: channel(8), green: channel(16), blue: channel(24), alpha: 1)
            }
            context.fill(CGRect(x: 0, y: rows - y - 1, width: width, height: 1))
        }
        return context.makeImage()!
    }

    let stitch = CaptureStitch()
    let first = try await stitch.append(frame(0))
    precondition(first.state == .first && first.height == height && first.thumbnail?.width == 260)
    let duplicate = try await stitch.append(frame(0))
    precondition(duplicate.state == .unchanged && duplicate.thumbnail == nil)
    for offset in [13, 60, 62, 130, 131, 240, 359, 466, 550, 660, 774, 900] {
        let update = try await stitch.append(frame(offset))
        precondition(update.state == .advanced && update.height == height + offset && update.width == width)
        precondition(update.thumbnail != nil && update.thumbnail!.height <= 720 && update.thumbnail!.width <= 260)
        if offset == 60 {
            let reverse = try await stitch.append(frame(13))
            precondition(reverse.state == .unmatched && reverse.height == update.height)
        }
    }
    do {
        _ = try await stitch.append(frame(910, rows: height - 1))
        preconditionFailure("A resize must not splice content from the wrong row.")
    } catch is LumenError {}
    let result = try await stitch.render()
    precondition(result.width == width && result.height == height + 900)
    // Every row must survive, including just one copy of each fixed bar.
    let expected = frame(0, rows: result.height)
    precondition(result.dataProvider!.data! as Data == expected.dataProvider!.data! as Data)
    print("Scrolling capture overlap, fixed bars, reverse, resize and full-resolution output OK")
}
