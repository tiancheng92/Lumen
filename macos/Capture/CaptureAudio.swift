import AVFoundation

// All samples arrive on CaptureMovie.queue in the stream's clock domain.
final class CaptureAudio {
    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000
    ])
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!
    private let enabled: RecordingAudio
    private var received = RecordingAudio()
    private var blocks: [Int: AVAudioPCMBuffer] = [:]
    private var written = 0
    private let frames = 1024
    var start: CMTime?

    init(_ enabled: RecordingAudio) {
        self.enabled = enabled
        input.expectsMediaDataInRealTime = true
    }

    func append(_ sample: CMSampleBuffer, microphone: Bool) throws {
        guard let start, microphone ? enabled.microphone : enabled.system,
              sample.isValid, sample.presentationTimeStamp.isNumeric, sample.numSamples > 0 else { return }
        let origin = Int((sample.presentationTimeStamp - start).convertScale(48_000, method: .default).value)
        var i = max(0, written - origin)
        guard i < sample.numSamples else { return }
        let invalid = LumenError("无法读取录屏音频格式。")
        guard let desc = sample.formatDescription?.audioStreamBasicDescription,
              desc.mFormatID == kAudioFormatLinearPCM, desc.mSampleRate == 48_000,
              desc.mFormatFlags & kAudioFormatFlagIsFloat != 0, desc.mBitsPerChannel == 32,
              desc.mChannelsPerFrame == (microphone ? 1 : 2) else { throw invalid }

        let mix = enabled.system && enabled.microphone
        let gain: Float = mix ? 0.5 : 1
        try sample.withAudioBufferList { list, _ in
            guard let left = list.first, let right = list.last,
                  list.count == 1 || list.count == 2,
                  let l = left.mData?.assumingMemoryBound(to: Float.self),
                  let r = right.mData?.assumingMemoryBound(to: Float.self) else { throw invalid }
            let stride = Int(left.mNumberChannels)
            guard stride == (microphone || list.count == 2 ? 1 : 2),
                  min(left.mDataByteSize, right.mDataByteSize) >= sample.numSamples * stride * 4 else { throw invalid }
            while i < sample.numSamples {
                let key = (origin + i) / frames * frames
                if blocks[key] == nil {
                    guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)) else { throw invalid }
                    pcm.frameLength = pcm.frameCapacity
                    pcm.floatChannelData![0].initialize(repeating: 0, count: frames * 2)
                    blocks[key] = pcm
                }
                let dest = blocks[key]!.floatChannelData![0]
                let limit = min(sample.numSamples, key + frames - origin)
                while i < limit {
                    let j = (origin + i - key) * 2
                    dest[j] += l[i * stride] * gain
                    dest[j + 1] += r[i * stride + stride - 1] * gain
                    i += 1
                }
            }
        }
        if microphone { received.microphone = true } else { received.system = true }
        // Allow a quarter second for the other source without blocking a silent device.
        try flush(before: origin + i - (mix ? 12_000 : 0))
    }

    private func flush(before end: Int) throws {
        guard let start else { return }
        for key in blocks.keys.sorted() where key + frames <= end {
            if !input.isReadyForMoreMediaData {
                guard blocks.count <= 48 else { throw LumenError("录屏音频写入过慢，请检查磁盘。") }
                break
            }
            let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                presentationTimeStamp: start + CMTime(value: Int64(key), timescale: 48_000), decodeTimeStamp: .invalid)
            let buffer = try CMSampleBuffer(dataBuffer: nil, formatDescription: format.formatDescription,
                numSamples: frames, sampleTimings: [timing], sampleSizes: [8])
            try buffer.setDataBuffer(fromAudioBufferList: blocks[key]!.audioBufferList)
            guard input.append(buffer) else { throw LumenError("无法写入录屏音频。") }
            blocks[key] = nil
            written = key + frames
        }
    }

    func finish() throws {
        defer { input.markAsFinished() }
        try flush(before: .max)
        guard blocks.isEmpty else { throw LumenError("录屏音频未能完整写入。") }
        if enabled.microphone && !received.microphone { throw LumenError("录屏未收到麦克风音频。") }
        if enabled.system && !received.system { throw LumenError("录屏未收到系统音频。") }
    }
}
