import AVFoundation
import ScreenSaver

@main
enum SaverTests {
    static func makeMovie(_ file: URL) async throws {
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 36
        ])
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        precondition(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        guard let buffer else { preconditionFailure("Missing pixel buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 128, CVPixelBufferGetBytesPerRow(buffer) * 36)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let deadline = ContinuousClock.now + .seconds(5)
        for index in 0..<4 {
            while !input.isReadyForMoreMediaData {
                precondition(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(pixels.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 4)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        precondition(writer.status == .completed)
    }

    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let bundle = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let directory = bundle.deletingLastPathComponent().appending(path: "Library/Application Support/Lumen/ScreenSaver")
        let file = directory.appending(path: CommandLine.arguments[2])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        guard let type = Bundle(url: bundle)?.principalClass as? ScreenSaverView.Type,
              let view = type.init(frame: frame, isPreview: true) else { preconditionFailure("Cannot load saver") }
        view.startAnimation()
        guard let layer = view.layer?.sublayers?.first as? AVPlayerLayer else { preconditionFailure("No playback layer") }
        precondition(view.isPreview && view.isAnimating && layer.player == nil)
        try await makeMovie(file)
        defer { try? FileManager.default.removeItem(at: file) }
        func requirePlayer() async throws -> AVQueuePlayer {
            view.animateOneFrame()
            let deadline = ContinuousClock.now + .seconds(5)
            while layer.player?.currentItem?.status != .readyToPlay && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            guard let player = layer.player as? AVQueuePlayer, player.currentItem?.status == .readyToPlay,
                  let asset = player.currentItem?.asset as? AVURLAsset else { preconditionFailure("Saver not ready") }
            precondition(asset.url.lastPathComponent == file.lastPathComponent && asset.referenceRestrictions == .forbidAll)
            precondition(player.isMuted && !player.preventsDisplaySleepDuringVideoPlayback && player.rate > 0)
            precondition(layer.videoGravity == .resizeAspectFill && player.items().count > 1)
            return player
        }
        // Simulate a transient load failure, preserving inode, size and timestamp across the retry.
        let valid = try Data(contentsOf: file)
        let timestamp = Date(timeIntervalSince1970: 2)
        func replaceContents(_ bytes: Data) throws {
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: bytes)
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: file.path)
        }
        try replaceContents(Data(count: valid.count))
        view.animateOneFrame()
        try await Task.sleep(for: .milliseconds(500))
        precondition(layer.player == nil)
        try replaceContents(valid)
        let first = try await requirePlayer()
        view.animateOneFrame()
        precondition(first === layer.player)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        let second = try await requirePlayer()
        precondition(second !== first && first.items().isEmpty)
        view.stopAnimation()
        precondition(!view.isAnimating && layer.player == nil && second.items().isEmpty)
        view.startAnimation()
        _ = try await requirePlayer()
        try FileManager.default.removeItem(at: file)
        view.animateOneFrame()
        precondition(layer.player == nil)
        view.stopAnimation()
        print("Signed saver \(file.lastPathComponent) preview, loop, reload and stop OK")
    }
}
