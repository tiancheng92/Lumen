import AppKit

@MainActor func testCaptureSource() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let date = Date()
    let movie = ScreenRecording.destination(in: directory, at: date)
    precondition(movie.pathExtension == "mov" && movie.deletingLastPathComponent() == directory)
    try Data([1]).write(to: movie)
    precondition(ScreenRecording.destination(in: directory, at: date) != movie)

    let display = CGRect(x: -1440, y: -210, width: 1440, height: 900)
    let inside = CGRect(x: -1300, y: -150, width: 900, height: 610)
    let area = CaptureSource.area(of: inside, on: display)
    precondition(area?.selection == CGRect(x: 140, y: 230, width: 900, height: 610))
    precondition(area?.crop == CGRect(origin: .zero, size: inside.size))
    let spanning = CGRect(x: -220, y: -300, width: 880, height: 600)
    let left = CaptureSource.area(of: spanning, on: display)
    precondition(left?.selection == CGRect(x: 1220, y: 390, width: 220, height: 510))
    precondition(left?.crop == CGRect(x: 0, y: 90, width: 220, height: 510))
    let primary = CGRect(x: 0, y: 0, width: 1800, height: 1125)
    let right = CaptureSource.area(of: spanning, on: primary)
    precondition(right?.selection == CGRect(x: 0, y: 825, width: 660, height: 300))
    precondition(right?.crop == CGRect(x: 220, y: 300, width: 660, height: 300))
    precondition(CaptureSource.area(of: inside, on: primary) == nil)
    precondition(CaptureSource.area(of: display, on: primary) == nil)

    let selection = CGRect(x: 1230.5, y: 802, width: 92.5, height: 86.5)
    let screenBounds = CGRect(origin: .zero, size: display.size)
    precondition(CaptureSource.scrollRegion(selection, in: screenBounds) ==
                 CGRect(x: 1230.5, y: 11.5, width: 92.5, height: 86.5))
    precondition(CaptureSource.scrollRegion(selection, in: left!.selection, offset: left!.crop.origin) ==
                 CGRect(x: 10.5, y: 101.5, width: 92.5, height: 86.5))
    precondition(CaptureSource.scrollRegion(left!.selection, in: left!.selection, offset: left!.crop.origin) == left?.crop)
    precondition(CaptureSource.scrollRegion(selection.offsetBy(dx: 150, dy: 0), in: left!.selection) == nil)
    precondition(CaptureSource.scrollRegion(.zero, in: screenBounds) == nil)

    precondition(ScreenRecording.alignedRegion(screenBounds) == screenBounds)
    precondition(ScreenRecording.alignedRegion(selection) == CGRect(x: 1231, y: 802, width: 92, height: 86))
    let corner = CGRect(x: 1768, y: 0, width: 32, height: 32)
    precondition(ScreenRecording.alignedRegion(corner) == corner)
    precondition(ScreenRecording.alignedRegion(CGRect(x: 0.5, y: 0, width: 32, height: 64)) == nil)
    precondition(ScreenRecording.alignedRegion(CGRect(x: 64, y: 0, width: -64, height: 64)) == nil)
    precondition(ScreenRecording.alignedRegion(.null) == nil)

    // A 2× window must crop in its own backing pixels, even on a 1× secondary display.
    let context = CGContext(data: nil, width: 12, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.clear(CGRect(x: 0, y: 0, width: 12, height: 8))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 2, y: 4, width: 4, height: 2))
    let source = context.makeImage()!
    let result = CaptureSource.cropped(source, to: CGRect(x: 1, y: 1, width: 2, height: 1),
                                       in: CGSize(width: 6, height: 4))!
    precondition(result.width == 4 && result.height == 2)
    try ScreenshotController.save(source, in: directory, at: date)
    try ScreenshotController.save(result, in: directory, at: date)
    let screenshots = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "png" }
    let widths = try screenshots.map { NSBitmapImageRep(data: try Data(contentsOf: $0))?.pixelsWide }
    precondition(widths.count == 2 && widths.contains(12) && widths.contains(4))
    do {
        try ScreenshotController.save(source, in: movie, at: date)
        preconditionFailure("Saving under a regular file must fail")
    } catch is CocoaError {}

    context.draw(result, in: CGRect(x: 0, y: 6, width: 4, height: 2))
    precondition(context.data!.load(as: UInt32.self) == UInt32.max)

    // Padded BGRA rows, a non-zero canvas origin and adjacent 2× pixels.
    let colors = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 64,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)!
    colors.setFillColor(red: 1, green: 0, blue: 1, alpha: 1)
    colors.fill(CGRect(x: 0, y: 3, width: 1, height: 1))
    colors.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
    colors.fill(CGRect(x: 1, y: 3, width: 1, height: 1))
    colors.setFillColor(red: 0, green: 1, blue: 0, alpha: 0.5)
    colors.fill(CGRect(x: 3, y: 0, width: 1, height: 1))
    let bitmap = colors.makeImage()!
    let extent = CGRect(x: -25, y: 10, width: 2, height: 2)
    func sample(_ x: CGFloat, _ y: CGFloat) -> CaptureColor? {
        CapturePixel(image: bitmap, at: CGPoint(x: x, y: y), in: extent)?.color
    }
    precondition(sample(-25, 12)?.hsl == "hsl(300, 100%, 50%)")
    precondition(sample(-24.5, 11.75)?.rgb == "rgb(51, 102, 153)")
    precondition(sample(-24.5, 11.75)?.hsl == "hsl(210, 50%, 40%)")
    precondition(sample(-23, 10)?.rgb == "rgb(0, 255, 0)")
    precondition(sample(-23, 10)?.hsl == "hsl(120, 100%, 50%)")
    precondition(sample(-26, 10) == nil && sample(-25, 12.5) == nil)
    precondition(CaptureColor(red: 128, green: 128, blue: 128).hsl == "hsl(0, 0%, 50%)")
    precondition(CaptureColor(red: 255, green: 255, blue: 255).hsl == "hsl(0, 0%, 100%)")
    precondition(CaptureColor(red: 255, green: 0, blue: 1).hsl == "hsl(0, 100%, 50%)")
}
