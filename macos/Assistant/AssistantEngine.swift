import AVFoundation
import Observation
import os

enum AssistantState: Equatable {
    case idle
    case listening(mode: AssistantMode, transcript: String, level: Float)
    case inputText(mode: AssistantMode, draft: String)
    case thinking(mode: AssistantMode, step: Int, maxSteps: Int, summary: String)
    case streamingAnswer(mode: AssistantMode, text: String)
    case awaitingConfirmation(PendingConfirmation)
    case acting(step: Int, maxSteps: Int, actionTitle: String)
    case verifying(step: Int, maxSteps: Int, actionTitle: String)
    case pausedByUser(step: Int, maxSteps: Int, reason: String)
    case showingAnswer(AssistantOutcome)
    case failed(message: String, recovery: RecoveryAction?)
}

struct PendingConfirmation: Identifiable, Equatable, Sendable {
    let id = UUID()
    let epoch: UInt64
    let toolCall: AssistantToolCall
    let title: String
    let detail: String
    let targetApp: String?
    let riskReason: String
}

struct AssistantOutcome: Equatable, Sendable {
    let mode: AssistantMode
    let title: String
    let body: String?
    let stepsExecuted: Int
    var autoDismissAfter: Duration?
}

enum RecoveryAction: Equatable, Sendable {
    case openAssistantSettings
    case openPrivacyPane(String)
    case switchToTextInput(String)
}

@MainActor @Observable final class AssistantEngine {
    static let maxVisionInferences = 6
    enum StopReason { case escape, closed, sessionInactive, appTerminating, disabled }
    private let store: Store
    let tools: AssistantTools
    let speechTest = AssistantSpeechTest()
    private let session: URLSession?
    private(set) var config: AssistantConfig
    private(set) var mode: AssistantMode = .act
    private(set) var sessionEpoch: UInt64 = 0
    private(set) var state: AssistantState = .idle {
        didSet { onStateChange?(state) }
    }
    @ObservationIgnored var onStateChange: ((AssistantState) -> Void)?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var finishTask: Task<Void, Never>?
    @ObservationIgnored private var speech: (any AssistantSpeechEngine)?
    @ObservationIgnored private var listeningStarted = false
    @ObservationIgnored private var confirmation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var clarification = ""
    @ObservationIgnored private var conversation: [AssistantMessage] = []
    @ObservationIgnored private var requestText = ""
    @ObservationIgnored private var completedActions = [String]()
    @ObservationIgnored private var currentAction: String?
    @ObservationIgnored private var steps = 0
    @ObservationIgnored private var visionCalls = 0
    @ObservationIgnored private var fallbackUsed = false

    init(store: Store, tools: AssistantTools = AssistantTools(), session: URLSession? = nil) {
        self.store = store
        self.tools = tools
        self.session = session
        config = (try? store.assistantConfig()) ?? AssistantConfig()
        tools.engine = self
    }

    func reloadSettings() throws {
        let next = try store.assistantConfig()
        if state != .idle || speechTest.phase != .idle { abort(reason: .disabled) }
        config = next
    }

    private func invalidate() {
        sessionEpoch &+= 1
        speechTest.reset()
        stopTasks()
        confirmation?.resume(returning: false)
        confirmation = nil
        tools.reset()
    }

    private func stopTasks() {
        runTask?.cancel()
        runTask = nil
        finishTask?.cancel()
        finishTask = nil
        listeningStarted = false
        if let speech {
            self.speech = nil
            Task { await speech.cancelListening() }
        }
    }

    func abort(reason: StopReason) {
        invalidate()
        clarification = ""
        conversation.removeAll()
        requestText = ""
        completedActions.removeAll()
        currentAction = nil
        state = .idle
    }

    var canTakeOver: Bool {
        guard mode == .act else { return false }
        switch state {
        case .acting, .verifying: return true
        case .thinking: return steps > 0
        default: return false
        }
    }

    func pauseByUser(_ reason: String = "检测到手动鼠标操作，已暂停控制。") {
        guard canTakeOver else { return }
        invalidate()
        state = .pausedByUser(step: steps, maxSteps: config.maxSteps, reason: reason)
    }

    func resume() {
        guard case .pausedByUser = state else { return }
        let previous = completedActions.joined(separator: "，")
        let interrupted = currentAction ?? "无"
        begin(requestText + "\n手动接管后继续。先重新观察，不要重复已经完成的操作。" +
            AssistantSafety.observation("已执行：\(previous)。可能中断的步骤：\(interrupted)。"))
    }

    func wake() {
        guard config.enabled else { return }
        speechTest.reset()
        guard !config.modelName.isEmpty else {
            state = .failed(message: "请先在桌面助手设置中选择来源和模型。", recovery: .openAssistantSettings)
            return
        }
        if config.voiceEnabled, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let service = AssistantSpeech.service() {
            listen(using: service)
        } else { input() }
    }

    func input(_ draft: String = "") {
        invalidate()
        state = .inputText(mode: mode, draft: draft)
    }

    func select(_ next: AssistantMode) {
        guard next != mode else { return }
        if case .listening(_, let text, let level) = state {
            tools.clearPrefetch()
            mode = next
            state = .listening(mode: next, transcript: text, level: level)
        } else {
            mode = next
            input()
        }
    }

    func listen(using service: any AssistantSpeechEngine) {
        guard config.voiceEnabled, config.enabled else { return }
        invalidate()
        let epoch = sessionEpoch
        speech = service
        state = .listening(mode: mode, transcript: "", level: 0)
        runTask = Task {
            do {
                try tools.check()
                let availability = await service.availability(locale: config.speechLocale)
                try validate(epoch)
                guard case .available = availability else {
                    invalidate()
                    state = .failed(message: availability.message,
                                    recovery: availability == .microphoneDenied ? .openPrivacyPane("Privacy_Microphone") : .openAssistantSettings)
                    return
                }
                let stream = try await service.startListening(locale: config.speechLocale, microphoneUID: config.microphoneUID)
                try validate(epoch)
                listeningStarted = true
                var utterance = AssistantUtterance()
                var warmed = false
                var deadline = utterance.deadline
                var timer = speechTimer(until: deadline, epoch: epoch)
                defer { timer.cancel() }
                for await event in stream {
                    try validate(epoch)
                    utterance.receive(event)
                    switch event {
                    case .volatile(let text):
                        if !warmed, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            warmed = true
                            tools.prefetch(mode: mode, epoch: epoch)
                        }
                    case .endOfSpeech:
                        if let text = utterance.submission { submit(text) }
                        else { input(utterance.transcript) }
                        return
                    case .failed(let message):
                        invalidate()
                        state = .failed(message: message, recovery: .switchToTextInput(utterance.transcript))
                        return
                    case .level, .speechActivity, .final: break
                    }
                    let next = utterance.deadline
                    if next != deadline, finishTask == nil {
                        timer.cancel()
                        deadline = next
                        timer = speechTimer(until: deadline, epoch: epoch)
                    }
                    state = .listening(mode: mode, transcript: utterance.transcript, level: utterance.level)
                }
                if epoch == sessionEpoch, !Task.isCancelled { input(utterance.transcript) }
            } catch {
                guard epoch == sessionEpoch, !Task.isCancelled else { return }
                if error is CancellationError { abort(reason: .sessionInactive); return }
                invalidate()
                let denied = AVCaptureDevice.authorizationStatus(for: .audio) == .denied
                state = .failed(message: (error as? LumenError)?.message ?? "语音输入不可用，请使用文字输入。",
                                recovery: denied ? .openPrivacyPane("Privacy_Microphone") : .openAssistantSettings)
            }
        }
    }

    private func speechTimer(until deadline: ContinuousClock.Instant, epoch: UInt64) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(until: deadline)
            guard !Task.isCancelled, sessionEpoch == epoch else { return }
            finishSpeech()
        }
    }

    func finishSpeech() {
        guard let speech, finishTask == nil else { return }
        guard listeningStarted else { input(); return }
        let epoch = sessionEpoch
        finishTask = Task {
            guard !Task.isCancelled, sessionEpoch == epoch else { return }
            do { try validate(epoch) } catch { abort(reason: .sessionInactive); return }
            await speech.finishListening()
        }
    }

    private func validate(_ epoch: UInt64) throws {
        guard !Task.isCancelled, epoch == sessionEpoch, config.enabled else { throw CancellationError() }
        try tools.check()
    }

    func confirm(_ pending: PendingConfirmation) {
        guard case .awaitingConfirmation(let live) = state, live.id == pending.id, live.epoch == sessionEpoch else { return }
        confirmation?.resume(returning: true)
        confirmation = nil
    }

    func submit(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard config.enabled, !text.isEmpty else { return }
        requestText = clarification.isEmpty ? text : clarification + "\n用户补充：" + text
        clarification = ""
        completedActions = []
        steps = 0
        visionCalls = 0
        fallbackUsed = false
        begin(requestText)
    }

    private func begin(_ instruction: String) {
        // The final transcript continues the listening session and may reuse its read-only sample.
        if case .listening = state, listeningStarted { stopTasks() } else { invalidate() }
        let epoch = sessionEpoch
        currentAction = nil
        state = .thinking(mode: mode, step: min(steps + 1, config.maxSteps), maxSteps: config.maxSteps, summary: "理解指令")
        runTask = Task {
            do {
                try validate(epoch)
                guard instruction.utf8.count <= 16384 else { throw LumenError("指令过长，请缩短后重试。") }
                guard !config.modelName.isEmpty else { throw LumenError("请先选择桌面助手模型。") }
                guard try store.assistantConfig() == config else { throw LumenError("模型配置已更改，请重新选择。") }
                let key = try store.assistantModelKey()
                let client = try session.map { try AssistantModelClient(config: config, key: key, session: $0) }
                    ?? AssistantModelClient(config: config, key: key)
                try await run(instruction, client: client, epoch: epoch)
            } catch {
                guard epoch == sessionEpoch, !Task.isCancelled else { return }
                if error is CancellationError { abort(reason: .sessionInactive); return }
                tools.reset()
                if error is AssistantVision.PermissionDenied {
                    state = .failed(message: "请允许 Lumen 录制屏幕以观察画面。", recovery: .openPrivacyPane("Privacy_ScreenCapture"))
                } else if error is WindowAccess.PermissionDenied {
                    state = .failed(message: "请允许 Lumen 使用辅助功能。", recovery: .openPrivacyPane("Privacy_Accessibility"))
                } else {
                    let message = (error as? LumenError)?.message ?? (error as? ModelClient.ResponseTooLarge)?.errorDescription
                    state = .failed(message: message ?? "无法完成桌面操作，请检查权限和目标窗口。", recovery: .openAssistantSettings)
                }
            }
        }
    }

    private func preview(_ events: AsyncStream<AssistantStreamEvent>, epoch: UInt64) async throws {
        var text = ""
        var lastUpdate: ContinuousClock.Instant?
        for await event in events {
            guard !Task.isCancelled, sessionEpoch == epoch else { return }
            switch event {
            case .textDelta(let delta) where mode == .ask:
                text += delta
                if let lastUpdate, lastUpdate.duration(to: .now) < .milliseconds(40) { continue }
                try validate(epoch)
                lastUpdate = .now
                state = .streamingAnswer(mode: mode, text: text)
            case .toolCallStarted(_, _, let name) where mode != .ask:
                guard case .thinking(_, let step, let limit, _) = state,
                      let title = AssistantTools.progressTitles[name] else { continue }
                try validate(epoch)
                state = .thinking(mode: mode, step: step, maxSteps: limit, summary: "准备\(title)…")
            default: break
            }
        }
    }

    private func run(_ instruction: String, client: AssistantModelClient, epoch: UInt64) async throws {
        let schemas = AssistantTools.schemas(for: mode)
        let system = AssistantPromptBuilder.systemPrompt(mode: mode, catalog: try tools.catalog(), vocab: config.customVocab)
        var history = [AssistantMessage(.system, system)] + conversation + [AssistantMessage(.user, instruction)]
        if mode == .guide, let data = try await tools.initialGuideFrame() {
            try validate(epoch)
            history[history.count - 1].parts.append(.image(data: data, mimeType: "image/jpeg"))
        }
        var verifier = AssistantVerifier()
        var retried = false
        var recovering = false
        let limit = config.maxSteps
        while true {
            try validate(epoch)
            let reporting = steps == limit
            let context = AssistantPromptBuilder.turnContext(front: try tools.context(), step: steps, maxSteps: limit)
            let last = history.count - 1
            // Only the newly appended user message or tool reply gets this turn's metadata.
            if case .text(let text) = history[last].parts.first {
                history[last].parts[0] = .text(history[last].role == .tool ? text + "\n" + context : context + "\n" + text)
            }
            state = .thinking(mode: mode, step: min(steps + 1, limit), maxSteps: limit,
                              summary: reporting ? "汇总结果" : steps == 0 ? "理解指令" : "核对下一步")
            try validate(epoch)
            if history[last].hasImage {
                guard visionCalls < Self.maxVisionInferences else { throw LumenError("已达看屏推理上限。") }
                visionCalls += 1
            }
            let trackFocus = mode == .act && steps > 0
            let focus = trackFocus ? tools.focus() : nil
            let effort = config.reasoningEffort.resolvedEffort(mode: mode, recovering: recovering)
            let choice: AssistantToolChoice = mode != .act ? .auto : (reporting ? .function("finish_task") : .required)
            let start = ContinuousClock.now
            let events = AsyncStream<AssistantStreamEvent>.makeStream()
            async let progress: Void = preview(events.stream, epoch: epoch)
            let response = try await client.complete(history, mode: mode, tools: schemas, choice: choice, effort: effort) {
                events.continuation.yield($0)
            }
            events.continuation.finish()
            try await progress
            try validate(epoch)
            recovering = false
            if trackFocus && focus != tools.focus() {
                pauseByUser("前台窗口发生变化，已暂停。请检查弹窗或切回目标后继续。")
                return
            }
            if history[last].hasImage { history[last].releaseImage() }
            let elapsed = start.duration(to: .now).components
            let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            LumenLog.assistant.info("model_response ms=\(ms) steps=\(self.steps)")
            if response.toolCalls.isEmpty {
                if mode == .act && !reporting && !retried {
                    retried = true
                    recovering = true
                    history.append(AssistantMessage(.user, "请直接调用工具，不要口头声称已执行。"))
                    continue
                }
                let title = mode == .act ? (completedActions.isEmpty ? "未执行任何桌面操作" : "未执行后续操作") : "回答"
                show(title, response.text, steps: steps)
                return
            }
            guard response.toolCalls.filter({ $0.name != "finish_task" && $0.name != "ask_user" }).count <= limit - steps else {
                throw LumenError("已达到任务步数上限，请核对当前进度。")
            }
            guard response.toolCalls.filter({ $0.name.hasPrefix("vision_") }).count <= 1,
                  response.toolCalls.allSatisfy({ call in
                      (!reporting || call.name == "finish_task") && schemas.contains { $0.name == call.name }
                  }) else {
                throw AssistantTools.invalid
            }
            var calls = response.toolCalls
            if mode == .guide, calls.map(\.name) == ["finish_task", "guide_annotate"] { calls.reverse() }
            history.append(AssistantMessage(.assistant, response.text, calls: calls))
            var latestImage: Data?
            for call in calls {
                try validate(epoch)
                let canObserve = visionCalls < Self.maxVisionInferences
                if call.name == "vision_capture" && !canObserve {
                    throw LumenError("已达看屏推理上限，已停止继续截图。")
                }
                let before = mode == .act ? tools.focus() : nil
                let action = try await tools.prepare(call, mode: mode, canObserve: canObserve)
                try validate(epoch)
                guard mode == .act || action.risk == .readOnly else { throw AssistantTools.invalid }
                if action.risk.requiresConfirmation(config.confirmPolicy) {
                    let pending = PendingConfirmation(epoch: epoch, toolCall: call, title: action.title, detail: action.detail,
                        targetApp: action.target, riskReason: action.risk == .high ? action.reason : "严格模式下需要确认跨应用操作")
                    let allowed = await withCheckedContinuation { continuation in
                        confirmation = continuation
                        state = .awaitingConfirmation(pending)
                    }
                    guard allowed else { return }
                    try validate(epoch)
                }
                let terminal = call.name == "finish_task" || call.name == "ask_user"
                if !terminal {
                    steps += 1
                    state = .acting(step: steps, maxSteps: limit, actionTitle: action.title)
                }
                try validate(epoch)
                guard action.risk == .readOnly || before == tools.focus() else {
                    pauseByUser("确认期间目标窗口发生变化，请检查后继续。")
                    return
                }
                currentAction = action.title
                if action.risk != .readOnly { tools.clearPrefetch() }
                var result = try await action.perform()
                try validate(epoch)
                if case .verify(let verify) = result {
                    state = .verifying(step: steps, maxSteps: limit, actionTitle: action.title)
                    try validate(epoch)
                    let check = try await verify()
                    try validate(epoch)
                    recovering = !check.changed
                    do {
                        try verifier.record(call, result: check)
                        let text = (check.changed ? "已观察到变化。\n" : "未观察到变化，请核实目标或更换方式。\n") + check.text
                        result = check.image.map { .image(text, $0) } ?? .observation(text)
                    } catch {
                        guard call.name.hasPrefix("ax_"), !fallbackUsed, canObserve, steps < limit,
                              let data = try await tools.fallback() else { throw error }
                        try validate(epoch)
                        fallbackUsed = true
                        recovering = true
                        result = .image("辅助功能操作后无变化。请根据截图尝试一次视觉定位，不要重复控件操作。", data)
                    }
                }
                currentAction = nil
                if case .handoff = result {
                    if epoch == sessionEpoch { abort(reason: .closed) }
                    return
                }
                try validate(epoch)
                switch result {
                case .observation(let observation), .image(let observation, _):
                    state = .verifying(step: steps, maxSteps: limit, actionTitle: action.title)
                    if action.risk != .readOnly {
                        completedActions.append(action.title + " " + (action.target ?? ""))
                    }
                    history.append(AssistantMessage(.tool, AssistantSafety.observation(observation), replyTo: call))
                    if case .image(_, let data) = result { latestImage = data }
                case .question(let question):
                    clarification = instruction
                    show("需要补充信息", question, steps: steps)
                    return
                case .answer(let summary, let answer):
                    if mode == .act && completedActions.isEmpty {
                        show("未执行任何桌面操作", answer ?? summary, steps: steps)
                    } else { show(summary, answer, steps: steps, dismiss: mode == .act && answer == nil) }
                    return
                case .handoff, .verify: return
                }
            }
            // OpenAI requires every tool reply before the next user message.
            if let latestImage {
                var image = AssistantMessage(.user, AssistantSafety.observation("最新桌面截图，仅作观察。"))
                image.parts.append(.image(data: latestImage, mimeType: "image/jpeg"))
                history.append(image)
            }
        }
    }

    private func show(_ title: String, _ body: String?, steps: Int, dismiss: Bool = false) {
        tools.releaseObservation()
        let reply = [title, body].compactMap { $0 }.joined(separator: "\n")
        conversation.append(AssistantMessage(.user, String(requestText.prefix(1000))))
        conversation.append(AssistantMessage(.assistant, AssistantSafety.observation(String(reply.prefix(1500)))))
        if conversation.count > 6 { conversation.removeFirst(2) }
        let delay: Duration? = dismiss ? .milliseconds(2500) : nil
        state = .showingAnswer(AssistantOutcome(mode: mode, title: title, body: body, stepsExecuted: steps, autoDismissAfter: delay))
        if let delay {
            let epoch = sessionEpoch
            finishTask = Task {
                try? await Task.sleep(for: delay)
                if epoch == sessionEpoch && !Task.isCancelled { abort(reason: .closed) }
            }
        }
    }
}
