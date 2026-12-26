import AVFoundation
import CoreImage
import ScreenCaptureKit

// ScreenCaptureKit delivers frames on queue; finalization runs behind any pending frames.
final class CaptureMovie: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "Lumen.CaptureMovie", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let audio: CaptureAudio?
    private let failed: @Sendable (Error) -> Void
    private var failure: Error?
    private var finishing = false
    private var lastFrame: CMSampleBuffer?
    private var lastTime = CMTime.invalid
    private var keys = [(cap: KeycapImage, image: CIImage)]()
    private var animateKeys = false
    private var redraw: DispatchWorkItem?
    private let size: CGSize
    private let stripHeight: CGFloat
    private lazy var graphite = CIImage(color: CIColor(red: 0.048, green: 0.058, blue: 0.093))
    private lazy var stripDivider = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 0.14))
    // Both 420v buffers are already Rec. 709. A second transfer conversion lifts midtones.
    private lazy var context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
    private var pool: CVPixelBufferPool?

    init(url: URL, width: Int, height: Int, audio: RecordingAudio, keyStripHeight: Int = 0,
         failed: @escaping @Sendable (Error) -> Void) throws {
        self.failed = failed
        let outputHeight = height + keyStripHeight
        size = CGSize(width: width, height: outputHeight)
        stripHeight = CGFloat(keyStripHeight)
        self.audio = audio.system || audio.microphone ? CaptureAudio(audio) : nil
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: outputHeight > 2304 ? AVVideoCodecType.hevc : .h264,
            AVVideoWidthKey: width, AVVideoHeightKey: outputHeight,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(1_000_000, width * height * 6),
                AVVideoAllowFrameReorderingKey: false
            ]
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw LumenError("无法为当前录屏尺寸创建视频编码器。") }
        writer.add(input)
        if let audio = self.audio {
            guard writer.canAdd(audio.input) else { throw LumenError("无法创建录屏音频编码器。") }
            writer.add(audio.input)
        }
        guard writer.startWriting() else { throw writer.error ?? LumenError("无法创建录屏文件。") }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { appendAudio(sample); return }
        guard type == .screen,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              info.first?[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
        appendVideo(sample)
    }

    func appendMicrophone(_ sample: CMSampleBuffer) {
        appendAudio(sample, microphone: true)
    }

    func appendAudio(_ sample: CMSampleBuffer, microphone: Bool = false) {
        guard let audio, !finishing, failure == nil else { return }
        guard writer.status == .writing else { fail(); return }
        do { try audio.append(sample, microphone: microphone) }
        catch { fail(error) }
    }

    func appendVideo(_ sample: CMSampleBuffer) {
        guard !finishing, failure == nil else { return }
        guard writer.status == .writing else { fail(); return }
        guard sample.isValid, sample.imageBuffer != nil, sample.presentationTimeStamp.isNumeric else { return }
        let time = sample.presentationTimeStamp
        if let lastFrame {
            guard time > lastFrame.presentationTimeStamp else { return }
            self.lastFrame = sample
            guard input.isReadyForMoreMediaData else { return }
            // The capture timestamp can precede a synthetic key frame delivered just before it.
            appendFrame(sample, at: max(time, lastTime + CMTime(value: 1, timescale: 600)))
        } else {
            writer.startSession(atSourceTime: time)
            audio?.start = time
            lastFrame = sample
            appendFrame(sample, at: time)
        }
    }

    func updateKeys(_ caps: [KeycapImage], animated: Bool = false) {
        guard stripHeight > 0 else { return }
        queue.async { [self] in
            guard !finishing, failure == nil, !caps.isEmpty || !keys.isEmpty else { return }
            animateKeys = animated
            let margin = min(stripHeight, size.width) * 0.08
            let width = caps.reduce(0) { $0 + $1.width } + KeycapImage.gap * CGFloat(max(0, caps.count - 1))
            let scale = min((size.width - 2 * margin) / max(1, width), (stripHeight - 2 * margin) / KeycapImage.height)
            var x = size.width - margin - width * scale
            let y = (stripHeight - KeycapImage.height * scale) / 2
            keys = caps.map { cap in
                let s = KeycapImage.height * scale / CGFloat(cap.image.height)
                let transform = CGAffineTransform(translationX: x, y: y).scaledBy(x: s, y: s)
                x += (cap.width + KeycapImage.gap) * scale
                return (cap, CIImage(cgImage: cap.image).transformed(by: transform))
            }
            redrawKeys()
        }
    }

    // New screen frames supersede this fallback while the key strip animates.
    private func scheduleRedraw() {
        redraw?.cancel()
        let next = DispatchWorkItem { [weak self] in self?.redrawKeys() }
        redraw = next
        queue.asyncAfter(deadline: .now() + .milliseconds(17), execute: next)
    }

    private func redrawKeys() {
        guard !finishing, failure == nil, let lastFrame else { return }
        guard writer.status == .writing else { fail(); return }
        guard input.isReadyForMoreMediaData else { scheduleRedraw(); return }
        appendFrame(lastFrame, at: max(CMClock.hostTimeClock.time, lastTime + CMTime(value: 1, timescale: 600)))
    }

    private func appendFrame(_ frame: CMSampleBuffer, at time: CMTime) {
        redraw?.cancel()
        redraw = nil
        do {
            let sample: CMSampleBuffer
            let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
            if stripHeight > 0, let source = frame.imageBuffer {
                let output = try composite(source, at: time.seconds)
                sample = try CMSampleBuffer(imageBuffer: output, formatDescription: CMVideoFormatDescription(imageBuffer: output),
                                            sampleTiming: timing)
            } else if time != frame.presentationTimeStamp {
                sample = try CMSampleBuffer(copying: frame, withNewTiming: [timing])
            } else {
                sample = frame
            }
            guard input.append(sample) else { fail(); return }
            lastTime = time
            if animateKeys && !finishing && keys.contains(where: { $0.cap.isAnimating(at: time.seconds) }) {
                scheduleRedraw()
            }
        } catch { fail(error) }
    }

    private func composite(_ source: CVPixelBuffer, at time: Double) throws -> CVPixelBuffer {
        if pool == nil {
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: Int(size.width), kCVPixelBufferHeightKey: Int(size.height),
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        var result: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &result) == kCVReturnSuccess, let result else {
            throw LumenError("无法创建录屏按键提示的图像缓冲区。")
        }
        CVBufferPropagateAttachments(source, result)
        CVBufferRemoveAttachment(result, kCVImageBufferCleanApertureKey)
        var strip = graphite
        for (cap, image) in keys {
            let opacity = animateKeys ? cap.opacity(at: time) : 1
            guard opacity > 0 else { continue }
            var layer = image
            if opacity < 1 {
                let inset = (1 - opacity) * 0.04
                let transform = CGAffineTransform(translationX: image.extent.midX * inset, y: image.extent.midY * inset)
                    .scaledBy(x: 1 - inset, y: 1 - inset)
                layer = image.transformed(by: transform)
                    .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity)])
            }
            strip = layer.composited(over: strip)
        }
        strip = stripDivider.cropped(to: CGRect(x: 0, y: stripHeight - 1, width: size.width, height: 1))
            .composited(over: strip)
            .cropped(to: CGRect(x: 0, y: 0, width: size.width, height: stripHeight))
        let screen = CIImage(cvPixelBuffer: source).transformed(by: CGAffineTransform(translationX: 0, y: stripHeight))
        context.render(screen.composited(over: strip), to: result,
                       bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpace(name: CGColorSpace.itur_709))
        return result
    }

    private func fail(_ problem: Error? = nil) {
        let error = writer.error ?? problem ?? LumenError("录屏写入失败，请检查磁盘空间。")
        failure = error
        failed(error)
    }

    func finish(_ completion: @escaping @Sendable (Error?) -> Void) {
        let stop = CMClock.hostTimeClock.time
        queue.async { [self] in
            guard !finishing else { return }
            finishing = true
            guard writer.status == .writing, lastTime.isNumeric, let lastFrame else {
                writer.cancelWriting()
                completion(failure ?? writer.error ?? LumenError("录屏结束前未收到画面。"))
                return
            }
            // A static screen may produce only one frame. Repeat it at the stop time.
            let end = max(stop, lastTime + CMTime(value: 1, timescale: 60))
            if failure == nil, input.isReadyForMoreMediaData { appendFrame(lastFrame, at: end) }
            self.lastFrame = nil
            guard writer.status == .writing else { completion(writer.error ?? LumenError("录屏写入失败。")); return }
            input.markAsFinished()
            do { try audio?.finish() }
            catch { failure = failure ?? error }
            guard writer.status == .writing else { completion(writer.error ?? failure ?? LumenError("录屏写入失败。")); return }
            writer.endSession(atSourceTime: end)
            writer.finishWriting { [self] in
                completion(writer.status == .completed ? failure : writer.error ?? LumenError("无法完成录屏文件。"))
            }
        }
    }
}
