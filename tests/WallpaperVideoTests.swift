import AppKit
import AVFoundation
import CoreImage
import ImageIO

func makeWallpaperMovie(at file: URL, rotated: Bool = false, side: Int = 64, fps: CMTimeScale = 6) async throws {
    let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: side, AVVideoHeightKey: side
    ])
    if rotated { input.transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: CGFloat(side), ty: CGFloat(side)) }
    let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    precondition(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    let deadline = ContinuousClock.now + .seconds(5)
    for index in 0..<12 {
        while !input.isReadyForMoreMediaData {
            precondition(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        var buffer: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        guard let buffer else { preconditionFailure("Missing pixel buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), Int32(64 + index * 10), CVPixelBufferGetBytesPerRow(buffer) * side)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        precondition(pixels.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps)))
    }
    input.markAsFinished()
    await writer.finishWriting()
    precondition(writer.status == .completed)
}

@MainActor
func wallpaperVideoTests() async throws {
    let space = CGColorSpace(name: CGColorSpace.extendedSRGB)!
    let context = CIContext(options: [.workingColorSpace: space, .workingFormat: CIFormat.RGBAh.rawValue])
    let sourcePixel = SIMD4<Float>(0.125, 0.5, 2, 1)
    let image = CIImage(bitmapData: withUnsafeBytes(of: sourcePixel) { Data($0) }, bytesPerRow: 16,
                        size: CGSize(width: 1, height: 1), format: .RGBAf, colorSpace: space)
    for options in [WallpaperRenderOptions(contrast: 2), WallpaperRenderOptions(saturation: 2)] {
        for hdr in [false, true] {
            var pixel = SIMD4<Float>.zero
            let adjusted = options.adjustVideoColor(image, sourceHDR: hdr)
            context.render(adjusted, toBitmap: &pixel, rowBytes: 16, bounds: image.extent, format: .RGBAf, colorSpace: space)
            precondition(pixel.x == 0 && pixel.y > 0 && pixel.w == 1 && (hdr ? pixel.z > 3 : pixel.z == 1))
        }
    }
    precondition(WallpaperVideo.shouldTranscode(AVError(.decodeFailed)))
    precondition(!WallpaperVideo.shouldTranscode(AVError(.invalidVideoComposition)))
    precondition(!WallpaperVideo.shouldTranscode(AVError(.decoderTemporarilyUnavailable)))
    precondition(!WallpaperVideo.shouldTranscode(CocoaError(.fileReadNoPermission)))
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: sandbox, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: sandbox) }
    let active = sandbox.appending(path: "\(getpid())-\(UUID())")
    let stale = sandbox.appending(path: "\(Int32.max)-\(UUID())")
    for url in [active, stale] {
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        try Data().write(to: url.appending(path: "video.mp4"))
    }
    try fm.createSymbolicLink(at: sandbox.appending(path: "\(Int32.max)-\(UUID())"), withDestinationURL: active)
    WallpaperVideoConversion.removeAbandoned(in: sandbox)
    precondition(!fm.fileExists(atPath: stale.path) && fm.fileExists(atPath: active.appending(path: "video.mp4").path))
    guard let screen = NSScreen.screens.first else { return }
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mov")
    defer { try? FileManager.default.removeItem(at: file) }
    try await makeWallpaperMovie(at: file)
    // Put the movie metadata past the first 1 MiB read, then remove the file before decoding.
    let padded = sandbox.appending(path: "padded.mov")
    var movie = try Data(contentsOf: file)
    guard let atom = movie.range(of: Data("moov".utf8)) else { preconditionFailure("Missing movie metadata") }
    var padding = Data([0, 0x10, 0, 8]) + Data("free".utf8)
    padding.count += 1 << 20
    movie.insert(contentsOf: padding, at: atom.lowerBound - 4)
    try movie.write(to: padded)
    let snapshot = try await WallpaperVideoMemory(file: padded)
    try fm.removeItem(at: padded)
    let playable = try await WallpaperVideo.canDecode(snapshot.asset(for: padded))
    withExtendedLifetime(snapshot) { precondition(playable) }
    let item = try WallpaperItem.read(file)
    guard let thumbnail = await WallpaperPreview.thumbnail(item) else { preconditionFailure("No video thumbnail") }
    let cached = await WallpaperPreview.thumbnail(item)
    precondition(cached === thumbnail)
    for ext in ["MP4", "mov", "m4v", "avi", "mkv", "webm"] {
        precondition(WallpaperPreview.video(file.appendingPathExtension(ext)))
    }
    let broken = sandbox.appending(path: "broken.mp4")
    try Data("invalid".utf8).write(to: broken)
    let unsupported = await WallpaperPreview.movie(broken)
    precondition(unsupported == nil)
    let preview = file.deletingPathExtension().appendingPathExtension("png")
    defer { try? FileManager.default.removeItem(at: preview) }
    guard let output = CGImageDestinationCreateWithURL(preview as CFURL, "public.png" as CFString, 1, nil)
    else { preconditionFailure("No preview destination") }
    CGImageDestinationAddImage(output, thumbnail, nil)
    precondition(CGImageDestinationFinalize(output))
    var scene = WallpaperItem(id: "test", title: "test", kind: .scene, file: item.file)
    let empty = await WallpaperPreview.thumbnail(scene)
    precondition(empty == nil)
    scene.preview = preview.resolvingSymlinksInPath()
    let original = await WallpaperPreview.thumbnail(scene)
    let repeated = await WallpaperPreview.thumbnail(scene)
    precondition(original != nil && original === repeated)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: preview.path)
    let refreshed = await WallpaperPreview.thumbnail(scene)
    precondition(refreshed != nil && refreshed !== original)
    WallpaperPreview.clearCache()
    let reopened = await WallpaperPreview.thumbnail(scene)
    precondition(reopened != nil && reopened !== refreshed)
    let gif = NSMutableData()
    guard let animation = CGImageDestinationCreateWithData(gif, "com.compuserve.gif" as CFString, 2, nil)
    else { preconditionFailure("No GIF destination") }
    CGImageDestinationAddImage(animation, thumbnail, nil)
    CGImageDestinationAddImage(animation, thumbnail, nil)
    precondition(CGImageDestinationFinalize(animation))
    let data = Data(referencing: gif)
    var frames: [CGImage] = []
    let hover = Task {
        await WallpaperPreview.animate({ CGImageSourceCreateWithData(data as CFData, nil) }) { frames.append($0) }
    }
    let timeout = ContinuousClock.now + .seconds(2)
    while frames.count < 3 && ContinuousClock.now < timeout { try await Task.sleep(for: .milliseconds(15)) }
    hover.cancel()
    await hover.value
    precondition(frames.count >= 3 && frames[0] === frames[2])
    var failures = 0
    func checkFrozen(_ video: WallpaperVideo) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while video.layer.player != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        precondition(video.layer.player == nil && video.layer.superlayer?.contents != nil && failures == 0)
    }
    let first = try await WallpaperVideo.prepare(file: file, screen: screen, initiallyPaused: true) { failures += 1 }
    guard let player = first.layer.player as? AVQueuePlayer else { preconditionFailure("Missing queue") }
    precondition(player.rate == 0 && player.currentItem?.asset.referenceRestrictions == .forbidAll)
    precondition(player.items().allSatisfy { $0.outputs.isEmpty })
    first.setPaused(false)
    precondition(player.rate > 0)
    let second = try await WallpaperVideo.prepare(file: file, screen: screen, initiallyPaused: true) { failures += 1 }
    defer { first.stop(); second.stop() }
    precondition(player.items().allSatisfy { $0.outputs.compactMap { $0 as? AVPlayerItemVideoOutput }.count == 1 })
    first.setPaused(true)
    precondition(player.rate == 0 && second.layer.player === player)
    second.setPaused(false)
    first.setPaused(false)
    precondition(first.layer.isReadyForDisplay && second.layer.isReadyForDisplay)
    precondition(player === second.layer.player && player.isMuted && player.rate > 0)
    var settings = WallpaperRenderOptions()
    settings.volume = 0.5
    settings.offsetX = -1
    let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
    let source = CGSize(width: 200, height: 100)
    precondition(settings.videoFrame(in: bounds, source: source) == CGRect(x: 0, y: 0, width: 200, height: 100))
    settings.offsetX = 1
    precondition(settings.videoFrame(in: bounds, source: source).minX == -100)
    settings.fill = "contain"
    precondition(settings.videoFrame(in: bounds, source: source) == CGRect(x: 0, y: 25, width: 100, height: 50))
    settings.fill = "stretch"
    precondition(settings.videoFrame(in: bounds, source: source) == bounds)
    first.apply(settings)
    precondition(player.volume == 0.5 && !player.isMuted && !first.requiresRestart(settings))
    settings.fill = "contain"
    first.apply(settings)
    guard let canvas = first.layer.superlayer, let root = canvas.superlayer else { preconditionFailure("Missing canvas") }
    precondition(canvas.frame == settings.videoFrame(in: root.bounds, source: CGSize(width: 64, height: 64)))
    settings.fill = "stretch"
    first.apply(settings)
    precondition(canvas.frame == root.bounds)
    settings.speed = 1.5
    precondition(first.requiresRestart(settings))
    precondition(!first.requiresRestart(settings, updatingTogether: [first, second]))
    settings.speed = 1
    settings.saturation = 0
    precondition(first.requiresRestart(settings))
    precondition(!first.requiresRestart(settings, updatingTogether: [first, second]))
    first.move(to: screen)
    first.setPaused(true)
    precondition(player.isMuted)
    second.setPaused(true)
    precondition(player.rate == 0)
    try await Task.sleep(for: .milliseconds(120))
    precondition(first.layer.player === player && first.layer.superlayer?.contents == nil)
    first.setPaused(false)
    second.setPaused(false)
    let ready = ContinuousClock.now + .seconds(4)
    while let current = player.currentItem, ContinuousClock.now < ready {
        if let output = current.outputs.first as? AVPlayerItemVideoOutput,
           output.hasNewPixelBuffer(forItemTime: current.currentTime()) { break }
        try await Task.sleep(for: .milliseconds(15))
    }
    player.pause()
    guard let current = player.currentItem, let output = current.outputs.first as? AVPlayerItemVideoOutput
    else { preconditionFailure("Missing shared frame output") }
    let time = current.currentTime()
    precondition(output.hasNewPixelBuffer(forItemTime: time))
    first.setPaused(true)
    precondition(!output.hasNewPixelBuffer(forItemTime: time))
    try await checkFrozen(first)
    precondition(second.layer.player === player && player.rate > 0)
    second.setPaused(true)
    precondition(player.rate == 0)
    first.setPaused(false)
    precondition(player.rate > 0 && first.layer.player === player)
    second.setPaused(false)
    precondition(first.layer.player === second.layer.player)
    let resumed = ContinuousClock.now + .seconds(4)
    while first.layer.superlayer?.contents != nil && ContinuousClock.now < resumed { try await Task.sleep(for: .milliseconds(15)) }
    precondition(first.layer.superlayer?.contents == nil)

    // Force the asynchronous fallback, even if the queue advances.
    for item in player.items() {
        for output in item.outputs { item.remove(output) }
    }
    first.setPaused(true)
    try await checkFrozen(first)
    precondition(second.layer.player === player && player.rate > 0 && failures == 0)
    first.setPaused(false)
    let third = try await WallpaperVideo.prepare(file: file, screen: screen) { failures += 1 }
    precondition(player.currentItem?.outputs.count == 1)
    third.stop()
    precondition(player.currentItem?.outputs.count == 1)
    first.stop()
    precondition(player.items().allSatisfy { $0.outputs.isEmpty })
    precondition(player.rate > 0 && second.layer.player === player && failures == 0)

    settings.speed = 1.5
    settings.volume = 0
    settings.brightness = 0.6
    settings.contrast = 1.25
    settings.hdr = true
    precondition(!second.requiresRestart(settings))
    second.apply(settings)
    precondition(player.rate == 1.5 && player.isMuted)
    second.setPaused(true)
    second.setPaused(false)
    precondition(player.rate == 1.5)
    let colorDeadline = ContinuousClock.now + .seconds(4)
    while player.currentItem?.videoComposition == nil && ContinuousClock.now < colorDeadline {
        try await Task.sleep(for: .milliseconds(15))
    }
    guard let graded = player.currentItem, let grade = graded.videoComposition else { preconditionFailure("Missing color adjustment") }
    for step in 1...30 {
        settings.brightness = 0.6 + Double(step) / 100
        second.apply(settings)
    }
    try await Task.sleep(for: .milliseconds(100))
    precondition(graded.videoComposition === grade)
    second.setPaused(true)
    guard let paused = player.currentItem, let originalGrade = paused.videoComposition else {
        preconditionFailure("Missing paused frame")
    }
    settings.brightness = 0.8
    second.apply(settings)
    let redrawDeadline = ContinuousClock.now + .seconds(2)
    while paused.videoComposition === originalGrade && ContinuousClock.now < redrawDeadline {
        try await Task.sleep(for: .milliseconds(15))
    }
    precondition(paused.videoComposition != nil && paused.videoComposition !== originalGrade)
    precondition(player.rate == 0 && player.currentItem === paused)
    second.setPaused(false)
    settings.preload = true
    precondition(second.requiresRestart(settings))
    let preload = Task { @MainActor [settings] in
        try await WallpaperVideo.prepare(file: file, screen: screen, options: settings) { failures += 1 }
    }
    let memory = try await WallpaperVideo.prepare(file: file, screen: screen, options: settings) { failures += 1 }
    defer { memory.stop() }
    let twin = try await preload.value
    precondition(twin.layer.player === memory.layer.player)
    twin.stop()
    guard let memoryPlayer = memory.layer.player as? AVQueuePlayer,
          let memoryAsset = memoryPlayer.currentItem?.asset as? AVURLAsset else { preconditionFailure("Missing memory video") }
    precondition(memoryPlayer !== player && memoryPlayer.rate == 1.5 && memoryAsset.url.scheme == "lumen-video")
    precondition(memoryAsset.referenceRestrictions == .forbidAll && memoryPlayer.currentItem?.videoComposition != nil)
    func nextLoop(_ player: AVQueuePlayer) async throws {
        let current = player.currentItem
        let deadline = ContinuousClock.now + .seconds(4)
        while player.currentItem === current && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        precondition(failures == 0)
        precondition(player.currentItem != nil && player.currentItem !== current)
    }
    try await nextLoop(memoryPlayer)
    precondition(memoryPlayer.items().allSatisfy { $0.videoComposition != nil })
    settings.brightness = 1
    settings.contrast = 1
    settings.saturation = 1
    memory.apply(settings)
    try await nextLoop(memoryPlayer)
    precondition(memoryPlayer.items().allSatisfy { $0.videoComposition == nil })

    // Cross the entire queue at normal speed, including the first reused item.
    let short = sandbox.appending(path: "short.mov")
    try await makeWallpaperMovie(at: short, fps: 24)
    var tinted = WallpaperRenderOptions()
    tinted.brightness = 0.8
    let looping = try await WallpaperVideo.prepare(file: short, screen: screen, options: tinted) { failures += 1 }
    guard let shortPlayer = looping.layer.player as? AVQueuePlayer else { preconditionFailure("Missing short movie") }
    guard let shortItem = shortPlayer.currentItem, let filter = shortItem.videoComposition else {
        preconditionFailure("Missing short movie filter")
    }
    func sample(_ filter: AVVideoComposition?) async throws -> Float {
        let generator = AVAssetImageGenerator(asset: shortItem.asset)
        generator.videoComposition = filter
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (frame, time) = try await generator.image(at: .zero)
        precondition(time == .zero && frame.width == 64 && frame.height == 64)
        var pixel = SIMD4<Float>.zero
        context.render(CIImage(cgImage: frame), toBitmap: &pixel, rowBytes: 16,
                       bounds: CGRect(x: 32, y: 32, width: 1, height: 1), format: .RGBAf, colorSpace: space)
        return pixel.x
    }
    let ungraded = try await sample(nil)
    let dimmed = try await sample(filter)
    precondition(dimmed > 0 && dimmed < ungraded)
    let copies = Set(shortPlayer.items().map(ObjectIdentifier.init))
    precondition(copies.count == 3)
    for _ in 0..<4 {
        try await nextLoop(shortPlayer)
        precondition(shortPlayer.items().allSatisfy { copies.contains(ObjectIdentifier($0)) })
    }
    precondition(shortPlayer.rate == 1 && shortPlayer.items().allSatisfy { $0.videoComposition != nil })
    looping.apply(.init())
    try await nextLoop(shortPlayer)
    precondition(shortPlayer.items().allSatisfy { $0.videoComposition == nil })
    looping.apply(tinted)
    try await nextLoop(shortPlayer)
    precondition(shortPlayer.items().allSatisfy { $0.videoComposition != nil })
    // A late notification from the previous queue must not stop the replacement.
    NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: shortItem)
    precondition(failures == 0)
    looping.apply(.init())
    looping.stop()
    await Task.yield()
    precondition(shortPlayer.items().isEmpty && shortPlayer.rate == 0)

    // A 180-degree transform preserves the dimensions but still needs AVAssetImageGenerator.
    let rotated = file.deletingPathExtension().appendingPathExtension("rotated.mov")
    defer { try? FileManager.default.removeItem(at: rotated) }
    try await makeWallpaperMovie(at: rotated, rotated: true, side: 640)
    guard let hoverMovie = await WallpaperPreview.movie(rotated) else { preconditionFailure("Missing video preview") }
    precondition(hoverMovie.videoComposition?.renderScale == 600 / 640)
    let previewQueue = WallpaperVideoQueue(item: hoverMovie)
    precondition(previewQueue.player.isMuted && !previewQueue.player.preventsDisplaySleepDuringVideoPlayback)
    precondition(previewQueue.player.items().allSatisfy { $0.videoComposition?.renderScale == 600 / 640 })
    previewQueue.player.advanceToNextItem()
    previewQueue.stop()
    await Task.yield()
    precondition(previewQueue.player.items().isEmpty)
    precondition(WallpaperPreview.movieScale(CGSize(width: 1080, height: 1920)) == 600 / 1080)
    precondition(WallpaperPreview.movieScale(CGSize(width: 900, height: 9000)) == 1080 / 9000)
    precondition(WallpaperPreview.movieScale(CGSize(width: 240, height: 400)) == 1)
    let playingRotated = try await WallpaperVideo.prepare(file: rotated, screen: screen) { failures += 1 }
    defer { playingRotated.stop() }
    let pausedRotated = try await WallpaperVideo.prepare(file: rotated, screen: screen, initiallyPaused: true) { failures += 1 }
    defer { pausedRotated.stop() }
    precondition(playingRotated.layer.player?.currentItem?.outputs.isEmpty == true)
    try await checkFrozen(pausedRotated)
    // Closing the other display leaves a detached frame. Color controls must refresh it without playing.
    let queue = playingRotated.layer.player
    playingRotated.stop()
    pausedRotated.apply(.init(brightness: 0.6))
    pausedRotated.apply(.init(brightness: 0.7))
    precondition(pausedRotated.layer.player == nil && pausedRotated.layer.superlayer?.contents != nil)
    let refresh = ContinuousClock.now + .seconds(4)
    while ContinuousClock.now < refresh, !pausedRotated.layer.isReadyForDisplay ||
            pausedRotated.layer.superlayer?.contents != nil || queue?.currentItem?.videoComposition == nil {
        try await Task.sleep(for: .milliseconds(15))
    }
    precondition(queue?.rate == 0 && queue?.currentItem?.videoComposition != nil && pausedRotated.layer.player === queue)
    precondition(pausedRotated.layer.superlayer?.contents == nil && pausedRotated.layer.isReadyForDisplay)
    guard let playing = player.currentItem else { preconditionFailure("Missing video") }
    for target in [AVPlayerItem(url: file), playing, playing] {
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: target)
    }
    precondition(failures == 1)
    second.stop()
    precondition(player.rate == 0 && player.items().isEmpty)
    print("Wallpaper shared video, freeze, failure handling, volume, speed, layout, color and memory loading OK")
}
