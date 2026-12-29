import AVFoundation
import Speech

enum AssistantSpeechAvailability: Equatable, Sendable {
    case available(locale: String)
    case assetNotInstalled(locale: String)
    case unsupportedOS
    case microphoneDenied
    case unavailable(reason: String)

    var message: String {
        switch self {
        case .available: "离线语音包已就绪"
        case .assetNotInstalled: "请先在桌面助手设置中下载离线语音包。"
        case .unsupportedOS: "语音输入需要 macOS 26 或更高版本，仍可使用文字输入。"
        case .microphoneDenied: "请允许 Lumen 访问麦克风，或使用文字输入。"
        case .unavailable(let reason): reason
        }
    }
}

enum AssistantSpeechEvent: Equatable, Sendable {
    case level(Float)
    case volatile(String)
    case final(String)
    case endOfSpeech
    case failed(String)
}

@MainActor protocol AssistantSpeechEngine: AnyObject, Sendable {
    func availability(locale: String) async -> AssistantSpeechAvailability
    func startListening(locale: String) async throws -> AsyncStream<AssistantSpeechEvent>
    func finishListening() async
    func cancelListening() async
}

enum AssistantSpeech {
    @MainActor static func service() -> (any AssistantSpeechEngine)? {
        if #available(macOS 26, *) { return AppleSpeechEngine() }
        return nil
    }
}

@available(macOS 26, *)
@MainActor final class AppleSpeechEngine: AssistantSpeechEngine {
    private var audio: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var events: AsyncStream<AssistantSpeechEvent>.Continuation?
    private var reader: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    private static func transcriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
                          attributeOptions: [])
    }

    func availability(locale: String) async -> AssistantSpeechAvailability {
        guard SpeechTranscriber.isAvailable,
              let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: locale)) else {
            return .unavailable(reason: "此设备或语言不支持本机语音识别。")
        }
        let installed = await SpeechTranscriber.installedLocales
        let status = await AssetInventory.status(forModules: [Self.transcriber(resolved)])
        guard installed.contains(resolved) || status == .installed else { return .assetNotInstalled(locale: resolved.identifier) }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized, .notDetermined: return .available(locale: resolved.identifier)
        default: return .microphoneDenied
        }
    }

    static func download(_ locale: String, progress: (Progress) -> Void) async throws {
        guard let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: locale)) else {
            throw LumenError("不支持此语音识别语言。")
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber(resolved)]) {
            try Task.checkCancellation()
            progress(request.progress)
            try await request.downloadAndInstall()
        }
    }

    func startListening(locale: String) async throws -> AsyncStream<AssistantSpeechEvent> {
        let ready = await availability(locale: locale)
        guard case .available(let identifier) = ready else { throw LumenError(ready.message) }
        try Task.checkCancellation()
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw LumenError(AssistantSpeechAvailability.microphoneDenied.message)
            }
        }
        try Task.checkCancellation()
        let transcriber = Self.transcriber(Locale(identifier: identifier))
        let audio = AVAudioEngine()
        let node = audio.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: format),
              let converter = AVAudioConverter(from: format, to: target) else { throw LumenError("麦克风格式不可用。") }
        try Task.checkCancellation()
        let events = AsyncStream<AssistantSpeechEvent>.makeStream()
        let input = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(48))
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.input = input.continuation
        self.events = events.continuation
        self.analyzer = analyzer
        let output = events.continuation
        reader = Task {
            var confirmed = ""
            do {
                for try await result in transcriber.results {
                    try Task.checkCancellation()
                    let text = String(result.text.characters)
                    if result.isFinal {
                        confirmed += text
                        output.yield(.final(confirmed))
                    } else { output.yield(.volatile(confirmed + text)) }
                }
                if !Task.isCancelled { output.yield(.endOfSpeech) }
            } catch {
                if !Task.isCancelled { output.yield(.failed("本机语音识别已中断。")) }
            }
            output.finish()
        }
        do {
            try await analyzer.start(inputSequence: input.stream)
            try Task.checkCancellation()
            try AssistantSafety.checkContextAllowed(targetBundleID: nil, launcher: nil)
            let bridge = AssistantAudioBridge(converter: converter, input: input.continuation, events: output)
            try bridge.attach(to: node, format: format)
            self.audio = audio
            try audio.start()
            let center = NotificationCenter.default
            for name in [Notification.Name.AVAudioEngineConfigurationChange, AVCaptureDevice.wasDisconnectedNotification] {
                observers.append(center.addObserver(forName: name, object: name == .AVAudioEngineConfigurationChange ? audio : nil,
                                                    queue: .main) { note in
                    if let device = note.object as? AVCaptureDevice, !device.hasMediaType(.audio) { return }
                    output.yield(.failed("麦克风连接已中断。"))
                })
            }
            return events.stream
        } catch {
            await cancelListening()
            throw error
        }
    }

    private func stopAudio() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        audio?.stop()
        audio?.inputNode.removeTap(onBus: 0)
        audio = nil
        input?.finish()
        input = nil
    }

    func finishListening() async {
        guard audio != nil else { return }
        stopAudio()
        do { try await analyzer?.finalizeAndFinishThroughEndOfInput() }
        catch { events?.yield(.failed("无法完成语音识别。")) }
    }

    func cancelListening() async {
        stopAudio()
        reader?.cancel()
        reader = nil
        events?.finish()
        events = nil
        let current = analyzer
        analyzer = nil
        await current?.cancelAndFinishNow()
    }
}

// All converter and level state is confined to queue. A tap buffer never escapes its callback.
@available(macOS 26, *)
private final class AssistantAudioBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Lumen.assistant.audio", qos: .userInitiated)
    private let converter: AVAudioConverter
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let events: AsyncStream<AssistantSpeechEvent>.Continuation
    private var lastLevel = ContinuousClock.now
    private var level: Float = 0

    init(converter: AVAudioConverter, input: AsyncStream<AnalyzerInput>.Continuation,
         events: AsyncStream<AssistantSpeechEvent>.Continuation) {
        self.converter = converter
        self.input = input
        self.events = events
    }

    func attach(to node: AVAudioInputNode, format: AVAudioFormat) throws {
        if #available(macOS 27, *) {
            try node.installAudioTap(onBus: 0, bufferSize: 1600, format: format) { [self] buffer, _ in
                queue.sync { convert(AVAudioPCMBuffer(copying: buffer)) }
            }
        } else {
            node.installTap(onBus: 0, bufferSize: 1600, format: format) { [self] buffer, _ in
                queue.sync { convert(buffer) }
            }
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        if let samples = buffer.floatChannelData?[0], lastLevel.duration(to: .now) >= .milliseconds(35) {
            var sum: Float = 0
            for i in 0..<frames { sum += samples[i] * samples[i] }
            let db = 10 * log10(max(1e-8, sum / Float(frames)))
            level = level * 0.5 + min(1, max(0, (db + 55) / 50)) * 0.5
            events.yield(.level(level))
            lastLevel = .now
        }
        let format = converter.outputFormat
        let count = ceil(Double(frames) * format.sampleRate / buffer.format.sampleRate)
        guard let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count) + 16) else {
            events.yield(.failed("无法分配语音缓冲区。"))
            return
        }
        var sent = false
        let status = converter.convert(to: result, error: nil) { _, state in
            if sent { state.pointee = .noDataNow; return nil }
            sent = true
            state.pointee = .haveData
            return buffer
        }
        if status == .error { events.yield(.failed("麦克风音频转换失败。")) }
        else if result.frameLength > 0 {
            if case .dropped = input.yield(AnalyzerInput(buffer: result)) {
                events.yield(.failed("语音处理积压，请重试。"))
            }
        }
    }
}
