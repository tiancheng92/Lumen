import AppKit
import ScreenCaptureKit

@MainActor @Observable
final class ScreenRecording: NSObject, SCStreamDelegate {
    enum Target: Equatable {
        case application(pid_t)
        case region(CGRect)
        case display
    }

    static let minimumSide: CGFloat = 32
    private static let background = CGColor(gray: 0.08, alpha: 1)
    let applicationPID: pid_t?
    private let url: URL
    private let finished: @MainActor (Result<URL, Error>) -> Void
    private var stream: SCStream!
    private var movie: CaptureMovie?
    private var microphone: CaptureMicrophone?
    private var starting = true
    private var failure: Error?
    private(set) var isStopping = false
    private(set) var revealOnFinish = false

    init(source: CaptureSource, target: Target, audio: RecordingAudio, overlay: KeycapPanel?,
         finished: @escaping @MainActor (Result<URL, Error>) -> Void) throws {
        let bounds = CGRect(origin: .zero, size: source.screen.frame.size)
        let config = SCStreamConfiguration()
        var size = bounds.size
        switch target {
        case .application(let pid):
            applicationPID = pid
        case .display:
            applicationPID = nil
        case .region(let rect):
            guard let aligned = Self.alignedRegion(rect),
                  let region = CaptureSource.scrollRegion(aligned, in: bounds) else {
                throw LumenError("录屏区域已不可用，请重新框选。")
            }
            applicationPID = nil
            config.sourceRect = region
            size = region.size
        }
        let filter = try source.recordingFilter(application: applicationPID)
        let scale = min(CGFloat(filter.pointPixelScale), 4096 / size.width, 2304 / size.height)
        config.width = Int(size.width * scale / 2) * 2
        config.height = Int(size.height * scale / 2) * 2
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.itur_709
        config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        config.queueDepth = 5
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.showsCursor = true
        config.capturesAudio = audio.system
        if audio.system {
            config.sampleRate = 48_000
            config.channelCount = 2
        }
        config.backgroundColor = Self.background
        url = Self.destination(in: .downloadsDirectory, at: Date())
        self.finished = finished
        super.init()
        stream = SCStream(filter: filter, configuration: config, delegate: self)
        let failed: @Sendable (Error) -> Void = { [weak self] error in
            Task { @MainActor in
                self?.failure = error
                self?.stop()
            }
        }
        let strip = overlay == nil ? 0 : max(2, Int(min(56 * scale, CGFloat(config.height) * 0.32) / 2) * 2)
        let writer = try CaptureMovie(url: url, width: config.width, height: config.height,
                                      audio: audio, keyStripHeight: strip, failed: failed)
        do {
            try stream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: writer.queue)
            if audio.system {
                try stream.addStreamOutput(writer, type: .audio, sampleHandlerQueue: writer.queue)
            }
        } catch {
            writer.finish { _ in }
            throw error
        }
        movie = writer
        overlay?.movie = writer
        stream.startCapture { [weak self] error in
            Task { @MainActor in
                guard let self, self.movie != nil else { return }
                self.starting = false
                if let error { self.finish(error) }
                else if self.isStopping { self.stopStream() }
                else if audio.microphone {
                    do {
                        guard let clock = self.stream.synchronizationClock else {
                            throw LumenError("无法同步麦克风与录屏，请重试。")
                        }
                        self.microphone = try CaptureMicrophone(movie: writer, clock: clock, failed: failed)
                        self.microphone?.start()
                    } catch {
                        self.failure = error
                        self.stop()
                    }
                }
            }
        }
    }

    func stop(reveal: Bool = false) {
        guard !isStopping else { return }
        isStopping = true
        revealOnFinish = reveal
        if !starting { stopStream() }
    }

    private func stopStream() {
        microphone?.stop()
        microphone = nil
        stream.stopCapture { [weak self] error in
            Task { @MainActor in self?.finish(error) }
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            if (error as? SCStreamError)?.code == .userStopped {
                self.revealOnFinish = true
                self.finish(nil)
            } else {
                self.finish(error)
            }
        }
    }

    private func finish(_ error: Error?) {
        guard let movie else { return }
        microphone?.stop()
        microphone = nil
        self.movie = nil
        isStopping = true
        movie.finish { [weak self] writeError in
            Task { @MainActor in
                guard let self else { return }
                if let problem = self.failure ?? writeError ?? error {
                    self.finished(.failure(problem))
                } else {
                    self.finished(.success(self.url))
                }
            }
        }
    }

    static func alignedRegion(_ rect: CGRect) -> CGRect? {
        guard !rect.isInfinite, rect.size.width >= minimumSide, rect.size.height >= minimumSide,
              rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else { return nil }
        // Never include content outside the user's selection.
        let aligned = NSIntegralRectWithOptions(rect, .alignAllEdgesInward)
        return aligned.width >= minimumSide && aligned.height >= minimumSide ? aligned : nil
    }

    static func destination(in directory: URL, at date: Date) -> URL {
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = "录屏 " + format.string(from: date)
        var url = directory.appending(path: base + ".mov")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appending(path: "\(base) (\(suffix)).mov")
            suffix += 1
        }
        return url
    }
}
