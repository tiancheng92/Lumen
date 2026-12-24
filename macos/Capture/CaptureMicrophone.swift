import AVFoundation

// Session configuration runs on its own queue so opening the device cannot stall video frames.
final class CaptureMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "Lumen.CaptureMicrophone", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let movie: CaptureMovie
    private let clock: CMClock
    private let failed: @Sendable (Error) -> Void
    private var active = false

    init(movie: CaptureMovie, clock: CMClock, failed: @escaping @Sendable (Error) -> Void) throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw LumenError("请在系统设置中允许 Lumen 使用麦克风。")
        }
        self.movie = movie
        self.clock = clock
        self.failed = failed
    }

    func start() {
        queue.async { [self] in
            guard !active else { return }
            active = true
            do {
                guard let device = AVCaptureDevice.default(for: .audio) else { throw LumenError("找不到可用的麦克风。") }
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw LumenError("无法连接麦克风。") }
                session.addInput(input)
                output.audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false
                ]
                guard session.canAddOutput(output) else { throw LumenError("无法采集麦克风音频。") }
                session.addOutput(output)
                output.setSampleBufferDelegate(self, queue: movie.queue)
                let center = NotificationCenter.default
                for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification,
                             AVCaptureSession.didStopRunningNotification] {
                    center.addObserver(self, selector: #selector(interrupted), name: name, object: session)
                }
                center.addObserver(self, selector: #selector(interrupted),
                                   name: AVCaptureDevice.wasDisconnectedNotification, object: device)
                session.startRunning()
                guard session.isRunning, output.connection(with: .audio)?.isActive == true else {
                    throw LumenError("麦克风启动失败，请检查输入设备。")
                }
            } catch { end(error) }
        }
    }

    func stop() { queue.async { self.end(nil) } }

    @objc private func interrupted(_ notification: Notification) {
        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error ?? LumenError("麦克风录制中断。")
        queue.async { self.end(error) }
    }

    private func end(_ error: Error?) {
        guard active else { return }
        active = false
        NotificationCenter.default.removeObserver(self)
        output.setSampleBufferDelegate(nil, queue: nil)
        session.stopRunning()
        if let error { failed(error) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        do {
            guard let source = session.synchronizationClock else { throw LumenError("无法读取麦克风时钟。") }
            let time = CMSyncConvertTime(sample.presentationTimeStamp, from: source, to: clock)
            guard time.isNumeric else { throw LumenError("无法同步麦克风和录屏。") }
            var timing = try sample.sampleTimingInfo(at: 0)
            timing.presentationTimeStamp = time
            timing.decodeTimeStamp = .invalid
            movie.appendMicrophone(try CMSampleBuffer(copying: sample, withNewTiming: [timing]))
        } catch {
            queue.async { self.end(error) }
        }
    }
}
