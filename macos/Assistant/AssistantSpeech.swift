import AVFoundation
import CoreAudio
import Observation
import os
import Speech

struct AssistantMicrophone: Identifiable, Sendable {
    let id: String
    let name: String
    let deviceID: AudioDeviceID

    @MainActor static func requestAccess(
        status: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio),
        request: () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) }
    ) async -> Bool {
        guard status == .notDetermined else { return status == .authorized }
        return await request()
    }

    @available(macOS 26, *)
    static func inputs() -> [Self] {
        let devices = (try? AudioHardwareSystem.shared.devices) ?? []
        return devices.compactMap { device in
            guard (try? device.isAlive) == true, (try? device.isHidden) != true,
                  (try? device.streams.contains { (try? $0.direction) == .input }) == true,
                  let uid = try? device.uid, !uid.isEmpty, let name = try? device.name else { return nil }
            return Self(id: uid, name: name, deviceID: device.id)
        }
    }

    static func preferred(_ uid: String, in inputs: [Self]) throws -> Self? {
        guard !uid.isEmpty else { return nil }
        // Bluetooth device IDs can change on reconnect. Never substitute another mic for a pinned UID.
        guard let input = inputs.first(where: { $0.id == uid }) else {
            throw LumenError("所选麦克风未连接，请连接设备或在桌面助手设置中更换输入设备。")
        }
        return input
    }
}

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
    case speechActivity(Bool?)
    case volatile(String)
    case final(String)
    case endOfSpeech
    case failed(String)
}

struct AssistantUtterance {
    private let limit: ContinuousClock.Instant
    private var lastActivity: ContinuousClock.Instant
    private var speaking: Bool?
    private var final = ""
    private(set) var transcript = ""
    private(set) var level: Float = 0

    init(start: ContinuousClock.Instant = .now) {
        limit = start + .seconds(60)
        lastActivity = start
    }

    var deadline: ContinuousClock.Instant {
        guard speaking != true, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return limit }
        return min(limit, lastActivity + .milliseconds(750))
    }

    private func words(_ text: String) -> String {
        text.filter { !$0.isWhitespace && !$0.isPunctuation }
    }

    mutating func receive(_ event: AssistantSpeechEvent, at now: ContinuousClock.Instant = .now) {
        switch event {
        case .level(let value):
            level = value
            if speaking == nil, value > 0.22 { lastActivity = now }
        case .speechActivity(nil):
            speaking = nil
            lastActivity = now
        case .speechActivity(let active?):
            if active || speaking != active { lastActivity = now }
            speaking = active
        case .volatile(let text):
            if transcript != text { lastActivity = now }
            transcript = text
        case .final(let text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            if final != text { lastActivity = now }
            final = text
            let draft = words(transcript), confirmed = words(text)
            // A finalized prefix can arrive while a later segment is still provisional.
            if draft == confirmed || !draft.hasPrefix(confirmed) { transcript = text }
        case .endOfSpeech, .failed: break
        }
    }

    var submission: String? {
        let text = (final.isEmpty ? transcript : final).trimmingCharacters(in: .whitespacesAndNewlines)
        let confirmed = words(text)
        guard !confirmed.isEmpty, confirmed.hasPrefix(words(transcript)) else { return nil }
        return text
    }
}

@MainActor protocol AssistantSpeechEngine: AnyObject, Sendable {
    var inputName: String? { get }
    func availability(locale: String) async -> AssistantSpeechAvailability
    func startListening(locale: String, microphoneUID: String) async throws -> AsyncStream<AssistantSpeechEvent>
    func finishListening() async
    func cancelListening() async
}

enum AssistantSpeech {
    @MainActor static func service() -> (any AssistantSpeechEngine)? {
        if #available(macOS 26, *) { return AppleSpeechEngine() }
        return nil
    }
}

// A settings test consumes audio events locally and has no path to submit a command.
@MainActor @Observable final class AssistantSpeechTest {
    enum Phase: Equatable { case idle, starting, listening, finishing, finished, failed(String) }
    private(set) var phase = Phase.idle
    private(set) var inputName = ""
    private(set) var transcript = ""
    private(set) var level: Float = 0
    var active: Bool { phase == .starting || phase == .listening || phase == .finishing }
    @ObservationIgnored private var service: (any AssistantSpeechEngine)?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var finalizer: Task<Void, Never>?

    func start(using service: any AssistantSpeechEngine, locale: String, microphoneUID: String,
               duration: Duration = .seconds(15)) {
        reset()
        self.service = service
        phase = .starting
        reader = Task {
            do {
                try Task.checkCancellation()
                let stream = try await service.startListening(locale: locale, microphoneUID: microphoneUID)
                try Task.checkCancellation()
                inputName = service.inputName ?? "麦克风"
                phase = .listening
                timer = Task {
                    try? await Task.sleep(for: duration)
                    if !Task.isCancelled { stop() }
                }
                for await event in stream {
                    guard !Task.isCancelled else { return }
                    switch event {
                    case .level(let value): level = value
                    case .speechActivity: break
                    case .volatile(let text), .final(let text): transcript = text
                    case .endOfSpeech: complete(.finished); return
                    case .failed(let message): complete(.failed(message)); return
                    }
                }
                if !Task.isCancelled { complete(.failed("语音测试已中断。")) }
            } catch {
                if !Task.isCancelled { complete(.failed((error as? LumenError)?.message ?? "无法开始语音测试，请检查输入设备。")) }
            }
        }
    }

    func stop() {
        if phase == .starting { reset(); return }
        guard phase == .listening, let service else { return }
        phase = .finishing
        timer?.cancel()
        finalizer = Task { await service.finishListening() }
        timer = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { complete(.failed("语音识别超时，请重试。")) }
        }
    }

    func reset() {
        guard phase != .idle else { return }
        complete(.idle)
        inputName = ""
        transcript = ""
    }

    private func complete(_ next: Phase) {
        reader?.cancel()
        timer?.cancel()
        finalizer?.cancel()
        reader = nil
        timer = nil
        finalizer = nil
        if let service {
            self.service = nil
            Task { await service.cancelListening() }
        }
        level = 0
        phase = next
    }
}

@available(macOS 26, *)
@MainActor final class AppleSpeechEngine: AssistantSpeechEngine {
    private(set) var inputName: String?
    private var audio: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var events: AsyncStream<AssistantSpeechEvent>.Continuation?
    private var reader: Task<Void, Never>?
    private var detectorReader: Task<Void, Never>?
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

    private static func inputDevice(_ node: AVAudioInputNode, select id: AudioDeviceID? = nil) throws -> AudioDeviceID {
        func configure(_ unit: AUAudioUnit) throws -> AudioDeviceID {
            if let id, unit.deviceID != id { try unit.setDeviceID(id) }
            return unit.deviceID
        }
        if #available(macOS 27, *) { return try node.withAUAudioUnit { try configure($0) } }
        return try configure(node.auAudioUnit)
    }

    func startListening(locale: String, microphoneUID: String) async throws -> AsyncStream<AssistantSpeechEvent> {
        let ready = await availability(locale: locale)
        guard case .available(let identifier) = ready else { throw LumenError(ready.message) }
        try Task.checkCancellation()
        guard await AssistantMicrophone.requestAccess() else {
            throw LumenError(AssistantSpeechAvailability.microphoneDenied.message)
        }
        try Task.checkCancellation()
        let selected = try AssistantMicrophone.preferred(microphoneUID, in: AssistantMicrophone.inputs())
        let transcriber = Self.transcriber(Locale(identifier: identifier))
        let detector = SpeechDetector(detectionOptions: .init(sensitivityLevel: .medium), reportResults: true)
        let audio = AVAudioEngine()
        let node = audio.inputNode
        let deviceID = try Self.inputDevice(node, select: selected?.deviceID)
        let unavailable = LumenError("麦克风连接已变化，请确认输入设备后重试。")
        guard deviceID != kAudioObjectUnknown, selected == nil || selected?.deviceID == deviceID else { throw unavailable }
        let device = AudioHardwareDevice(id: deviceID)
        let activeUID = try device.uid
        guard selected == nil || selected?.id == activeUID else { throw unavailable }
        inputName = (try? device.name) ?? selected?.name
        let format = node.outputFormat(forBus: 0)
        let invalidFormat = LumenError("麦克风格式不可用。")
        guard format.sampleRate > 0, format.channelCount > 0 else { throw invalidFormat }
        let shared = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber, detector], considering: format)
        try Task.checkCancellation()
        let target: AVAudioFormat
        if let shared {
            target = shared
        } else {
            LumenLog.assistant.info("speech_detector_unavailable")
            guard let fallback = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: format)
            else { throw invalidFormat }
            try Task.checkCancellation()
            target = fallback
        }
        guard let converter = AVAudioConverter(from: format, to: target) else { throw invalidFormat }
        let events = AsyncStream<AssistantSpeechEvent>.makeStream()
        let input = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(48))
        let analyzer = SpeechAnalyzer(modules: shared == nil ? [transcriber] : [transcriber, detector])
        self.input = input.continuation
        self.events = events.continuation
        self.analyzer = analyzer
        let output = events.continuation
        if shared != nil {
            detectorReader = Task {
                var last: Bool?
                do {
                    for try await result in detector.results {
                        try Task.checkCancellation()
                        if last != result.speechDetected {
                            last = result.speechDetected
                            output.yield(.speechActivity(result.speechDetected))
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    LumenLog.assistant.info("speech_detector_stopped")
                }
                if !Task.isCancelled, last == true { output.yield(.speechActivity(nil)) }
            }
        }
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
            guard try Self.inputDevice(node) == deviceID, try device.isAlive,
                  node.outputFormat(forBus: 0) == format else { throw unavailable }
            let bridge = AssistantAudioBridge(converter: converter, input: input.continuation, events: output)
            try bridge.attach(to: node, format: format)
            self.audio = audio
            try audio.start()
            guard try Self.inputDevice(node) == deviceID, try device.isAlive else { throw unavailable }
            let center = NotificationCenter.default
            for name in [Notification.Name.AVAudioEngineConfigurationChange, AVCaptureDevice.wasDisconnectedNotification] {
                observers.append(center.addObserver(forName: name, object: name == .AVAudioEngineConfigurationChange ? audio : nil,
                                                    queue: .main) { note in
                    if let disconnected = note.object as? AVCaptureDevice,
                       disconnected.uniqueID != activeUID, (try? device.isAlive) == true { return }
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
        detectorReader?.cancel()
        detectorReader = nil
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
