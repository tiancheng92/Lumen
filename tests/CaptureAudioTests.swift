import AVFoundation

func testCaptureAudio() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }

    func tone(_ hz: Int, at time: CMTime, channels: Int) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: UInt32(channels))!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        pcm.frameLength = 480
        for channel in 0..<channels {
            for i in 0..<480 {
                pcm.floatChannelData![channel][i] = 0.4 * Float(sin(2 * Double.pi * Double(hz * i) / 48_000))
            }
        }
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(dataBuffer: nil, formatDescription: format.formatDescription,
            numSamples: 480, sampleTimings: [timing], sampleSizes: [4])
        try sample.setDataBuffer(fromAudioBufferList: pcm.audioBufferList)
        return sample
    }

    func finish(_ movie: CaptureMovie) async -> Error? {
        await withCheckedContinuation { continuation in
            movie.finish { continuation.resume(returning: $0) }
        }
    }

    var pixels: CVPixelBuffer?
    let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    precondition(CVPixelBufferCreate(nil, 64, 64, format, nil, &pixels) == noErr)
    CVPixelBufferLockBaseAddress(pixels!, [])
    for plane in 0...1 {
        memset(CVPixelBufferGetBaseAddressOfPlane(pixels!, plane)!, plane == 0 ? 96 : 128,
               CVPixelBufferGetBytesPerRowOfPlane(pixels!, plane) * CVPixelBufferGetHeightOfPlane(pixels!, plane))
    }
    memset(CVPixelBufferGetBaseAddressOfPlane(pixels!, 0)!, 160, CVPixelBufferGetBytesPerRowOfPlane(pixels!, 0) * 32)
    CVPixelBufferUnlockBaseAddress(pixels!, [])
    CVBufferSetAttachment(pixels!, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pixels!, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pixels!, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    let video = try CMVideoFormatDescription(imageBuffer: pixels!)
    let start = CMClock.hostTimeClock.time - CMTime(value: 1, timescale: 2)
    let frame = try CMSampleBuffer(imageBuffer: pixels!, formatDescription: video,
        sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: start, decodeTimeStamp: .invalid))

    let missing = directory.appending(path: "missing.mov")
    let noVideo = try CaptureMovie(url: missing, width: 64, height: 64, audio: RecordingAudio()) { _ in }
    let cancelled = await finish(noVideo)
    precondition(cancelled != nil && !FileManager.default.fileExists(atPath: missing.path))
    let noMic = try CaptureMovie(url: missing, width: 64, height: 64, audio: RecordingAudio(microphone: true)) { _ in }
    noMic.appendVideo(frame)
    let warning = await finish(noMic)
    precondition(warning != nil && FileManager.default.fileExists(atPath: missing.path))
    let original = try Data(contentsOf: missing)
    precondition((try? CaptureMovie(url: missing, width: 64, height: 64, audio: RecordingAudio()) { _ in }) == nil)
    precondition((try? Data(contentsOf: missing)) == original && !original.isEmpty)

    // Keep the original two bands of the frozen screen above the key strip.
    let keyed = directory.appending(path: "keys.mov")
    let movie = try CaptureMovie(url: keyed, width: 64, height: 64, audio: RecordingAudio(),
                                 keyStripHeight: 32) { preconditionFailure("\($0)") }
    let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let bitmap = context.makeImage()!
    let steady = KeycapImage(image: bitmap, appeared: CMClock.hostTimeClock.time.seconds - 2, released: nil)
    movie.updateKeys([steady])
    movie.queue.sync { movie.appendVideo(frame) }
    movie.updateKeys([])
    movie.updateKeys([steady, steady])
    // Only the left key should fade while the right one stays held on a static screen.
    let fading = KeycapImage(image: bitmap, appeared: steady.appeared,
                             released: CMClock.hostTimeClock.time.seconds - KeycapRun.hold)
    movie.updateKeys([fading, steady], animated: true)
    try await Task.sleep(for: .milliseconds(300))
    movie.updateKeys([steady])
    movie.updateKeys([])
    let entering = KeycapImage(image: bitmap, appeared: CMClock.hostTimeClock.time.seconds, released: nil)
    movie.updateKeys([entering], animated: true)
    try await Task.sleep(for: .milliseconds(240))
    movie.updateKeys([])
    if let error = await finish(movie) { throw error }
    let asset = AVURLAsset(url: keyed)
    let track = try await asset.loadTracks(withMediaType: .video)[0]
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
    reader.add(output)
    precondition(reader.startReading())
    var left = [UInt8](), right = [UInt8]()
    var lastTime = CMTime.negativeInfinity
    while let sample = output.copyNextSampleBuffer(), let image = sample.imageBuffer {
        precondition(sample.presentationTimeStamp > lastTime)
        lastTime = sample.presentationTimeStamp
        precondition(CVPixelBufferGetWidth(image) == 64 && CVPixelBufferGetHeight(image) == 96)
        CVPixelBufferLockBaseAddress(image, .readOnly)
        let y = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        precondition((152...168).contains(y[28 * stride + 48]) && (88...104).contains(y[36 * stride + 16]))
        precondition((88...104).contains(y[62 * stride + 48]) && (26...45).contains(y[80 * stride + 1]))
        left.append(y[80 * stride + 16])
        right.append(y[80 * stride + 48])
        CVPixelBufferUnlockBaseAddress(image, .readOnly)
    }
    precondition(right.prefix(3).map { $0 > 200 } == [true, false, true])
    precondition(left.prefix(3).map { $0 > 200 } == [false, false, true])
    let hidden = left.dropFirst(3).firstIndex { $0 < 50 }!
    precondition(left[3..<hidden].contains { (65...190).contains($0) })
    precondition(right[2...hidden].allSatisfy { $0 > 200 })
    precondition(left[hidden...].allSatisfy { $0 < 50 })
    precondition(right[hidden...].contains { (65...190).contains($0) })
    let cleared = right.lastIndex { $0 > 200 }!
    precondition(cleared > hidden && right.last! < 50 && right[(cleared + 1)...].allSatisfy { $0 < 50 })

    for audio in [RecordingAudio(), RecordingAudio(system: true), RecordingAudio(microphone: true),
                  RecordingAudio(system: true, microphone: true)] {
        let url = directory.appending(path: UUID().uuidString + ".mov")
        let movie = try CaptureMovie(url: url, width: 64, height: 64, audio: audio) { preconditionFailure("\($0)") }
        movie.appendVideo(frame)
        for i in 0..<40 {
            let time = start + CMTime(value: Int64(i), timescale: 100)
            movie.appendAudio(try tone(500, at: time, channels: 2))
            movie.appendMicrophone(try tone(900, at: time, channels: 1))
        }
        if let error = await finish(movie) { throw error }
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        precondition(videoTracks.count == 1)
        let size = try await videoTracks[0].load(.naturalSize)
        precondition(size == CGSize(width: 64, height: 64))
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        precondition(tracks.count == (audio.system || audio.microphone ? 1 : 0))
        guard let track = tracks.first else { continue }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output)
        precondition(reader.startReading())
        var samples = [Float]()
        while let sample = output.copyNextSampleBuffer() {
            try sample.withAudioBufferList { list, _ in
                let values = list[0].mData!.assumingMemoryBound(to: Float.self)
                for i in 0..<sample.numSamples { samples.append(values[2 * i]) }
            }
        }
        precondition(reader.status == .completed && samples.count >= 16_000)
        // Check both tones in the decoded track, independent of AAC encoder delay.
        for (hz, audible) in [(500, audio.system), (900, audio.microphone)] {
            var x = 0.0, y = 0.0
            for (i, sample) in samples.enumerated() {
                let phase = 2 * Double.pi * Double(i * hz) / 48_000
                x += Double(sample) * cos(phase)
                y += Double(sample) * sin(phase)
            }
            precondition((hypot(x, y) / Double(samples.count) > 0.04) == audible)
        }
    }
}
