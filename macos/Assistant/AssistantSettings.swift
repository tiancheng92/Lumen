import AVFoundation
import Carbon.HIToolbox
import SwiftUI

enum AssistantSettingsLinks {
    @MainActor static func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) {
            NSWorkspace.shared.open(url)
        }
    }
}

struct AssistantSettings<ShortcutRow: View>: View {
    let launcher: Launcher
    let register: (Shortcut?, LauncherKey) throws -> Void
    let shortcut: ShortcutRow
    private var engine: AssistantEngine { launcher.assistant }
    @State private var vocab = ""
    @State private var error: String?
    @State private var speech: AssistantSpeechAvailability = .unsupportedOS
    @State private var progress: Progress?
    @State private var download: Task<Void, Never>?
    @State private var microphones = [AssistantMicrophone]()
    @State private var mic = AVAuthorizationStatus.notDetermined
    @State private var requestingMic = false
    @State private var ax = false
    @State private var screen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsSection(title: "桌面助手", topSpacing: 0) {
                Toggle(isOn: Binding(get: { engine.config.enabled }, set: enable)) {
                    settingsCaption("启用桌面助手", "按需唤起，关闭悬浮条后清空会话。")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).frame(minHeight: 60)
                Divider()
                shortcut.disabled(!engine.config.enabled)
                Divider()
                interruptRow.disabled(!engine.config.enabled)
                if let error { settingsNotice(error, kind: .error).padding(.bottom, 10) }
            }
            modelCard
            speechCard
            SettingsSection(title: "安全与控制权限") {
                Picker("确认策略", selection: setting(\.confirmPolicy)) {
                    Text("平衡 · 高风险确认").tag(AssistantConfirmPolicy.balanced)
                    Text("严格 · 每次操作确认").tag(AssistantConfirmPolicy.strict)
                }.pickerStyle(.segmented).padding(.vertical, 14)
                Divider()
                Stepper("单次任务最多 \(engine.config.maxSteps) 步", value: setting(\.maxSteps), in: 1...20)
                    .frame(minHeight: 48)
                Divider()
                permission("辅助功能", "排列窗口、读取控件与操作桌面。", ax, "Privacy_Accessibility")
                Divider()
                permission("屏幕录制", "仅看屏、视觉定位和屏幕指导时需要。", screen, "Privacy_ScreenCapture")
            }
            SettingsSection(title: "自定义专有名词词表", footer: "用逗号或换行分隔，帮助模型纠正中英混说中的近音错字。") {
                VStack(alignment: .trailing, spacing: 10) {
                    TextField("Ghostty, Redis, GitHub, Kubernetes", text: $vocab, axis: .vertical)
                        .lineLimit(3...7).textFieldStyle(.plain).padding(10).lumenField()
                    Button("保存词表") {
                        do { try update(\.customVocab, AssistantConfig.parseVocab(vocab)) }
                        catch { self.error = error.localizedDescription }
                    }.buttonStyle(LumenButton(.secondary))
                }.padding(.vertical, 14)
            }
        }
        .onAppear {
            let config = engine.config
            vocab = config.customVocab.joined(separator: "\n")
            refreshPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if note.object is SettingsWindow { refreshPermissions() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if note.object is SettingsWindow, engine.speechTest.phase == .listening { engine.speechTest.reset() }
        }
        .task(id: engine.config.speechLocale) { await refreshSpeech() }
        .onChange(of: engine.speechTest.phase) { _, _ in refreshMicrophone() }
        .onDisappear { engine.speechTest.reset(); download?.cancel(); progress?.cancel() }
    }

    private var interruptRow: some View {
        let key = engine.config.interruptShortcut
        func apply(_ choice: Shortcut?) {
            guard choice != key else { error = nil; return }
            do {
                if let choice {
                    if let owner = launcher.shortcutOwner(for: choice) {
                        throw LumenError("\(choice.title) 已被「\(owner)」占用。")
                    }
                    UnregisterEventHotKey(try choice.register(id: AssistantGuard.interruptID))
                }
                try update(\.interruptShortcut, choice)
            } catch { self.error = error.localizedDescription }
        }
        return HStack(spacing: 8) {
            settingsCaption("快速中断", key == nil ? "在 0.4 秒内连按两次 Esc，停止助手并收起悬浮条。"
                : "仅在悬浮条打开时生效。快捷键被占用时改用双按 Esc。")
            Spacer(minLength: 8)
            ShortcutRecorder(shortcut: key, onChange: { apply($0) }, label: "快速中断快捷键",
                             defaultTitle: AssistantConfig.defaultInterruptTitle)
            if launcher.hotkeys[.assistant] != nil { Color.clear.frame(width: 30, height: 1) }
            Button { apply(nil) } label: {
                Image(systemName: "arrow.counterclockwise").frame(width: 30, height: 30)
            }.buttonStyle(LumenButton(.icon)).disabled(key == nil)
                .accessibilityLabel("恢复默认快速中断快捷键").help("恢复为双按 Esc")
        }
        .padding(.vertical, 8)
        .frame(minHeight: SettingsLayout.rowHeight)
    }

    private var modelCard: some View {
        SettingsSection(title: "助手模型", footer: "使用支持工具调用的模型。看屏需支持图像输入，指令和观察结果会发送给所选来源。") {
            ModelSelectionView(store: launcher.store, usage: .assistant, configure: { launcher.showSettings(.model) },
                               changed: engine.reloadSettings)
            Divider()
            Picker("推理强度", selection: setting(\.reasoningEffort)) {
                Text("智能 · 推荐").tag(AssistantReasoningEffort.auto)
                Text("极速").tag(AssistantReasoningEffort.none)
                Text("轻度思考").tag(AssistantReasoningEffort.low)
            }.pickerStyle(.segmented).padding(.vertical, 14)
        }
        .overlay(alignment: .topTrailing) { AssistantSourceBadge(config: engine.config).padding(.top, 4) }
    }

    private var speechCard: some View {
        SettingsSection(title: "语音识别") {
            if #available(macOS 26, *) {
                HStack(spacing: 10) {
                    Toggle("启用语音输入", isOn: setting(\.voiceEnabled)).toggleStyle(.switch).fixedSize()
                    Spacer(minLength: 0)
                    Text("识别语言")
                    Picker("识别语言", selection: setting(\.speechLocale)) {
                        Text("简体中文 · 中英混说").tag("zh_CN")
                        Text("繁体中文").tag("zh_TW")
                        Text("English").tag("en_US")
                    }.labelsHidden().disabled(download != nil || engine.speechTest.active).frame(width: 214)
                }.frame(minHeight: 48)
                Divider()
                microphonePicker.disabled(engine.speechTest.active)
                Divider()
                if case .available = speech {
                    AssistantSpeechTestRow(engine: engine, availability: speech)
                        .disabled(requestingMic)
                } else {
                    HStack {
                        Text(speech.message).font(.caption).foregroundStyle(LumenStyle.secondary)
                        Spacer()
                        if let progress { ProgressView(progress).frame(maxWidth: 160) }
                        else if case .assetNotInstalled = speech {
                            Button("下载离线语音包") {
                                download = Task {
                                    defer { progress = nil; download = nil }
                                    do {
                                        try await AppleSpeechEngine.download(engine.config.speechLocale) { progress = $0 }
                                        await refreshSpeech()
                                    } catch { if !Task.isCancelled { self.error = "语音包下载失败，请稍后重试。" } }
                                }
                            }.disabled(download != nil)
                        }
                    }.frame(minHeight: 44)
                }
                Divider()
                microphonePermission
            } else { settingsNotice(speech.message, kind: .info).padding(.vertical, 14) }
        }
    }

    @available(macOS 26, *)
    private var microphonePicker: some View {
        let selected = engine.config.microphoneUID
        let missing = !selected.isEmpty && !microphones.contains { $0.id == selected }
        return HStack(spacing: 8) {
            settingsCaption("输入设备", missing ? "请连接所选麦克风或切换输入设备。" : "连接 AirPods 后可选择耳机麦克风，仅对助手生效。")
            Spacer(minLength: 4)
            Picker("输入设备", selection: setting(\.microphoneUID)) {
                Text("跟随系统默认").tag("")
                if missing { Text("所选设备未连接").tag(selected) }
                ForEach(microphones) { input in Text(verbatim: input.name).tag(input.id) }
            }.labelsHidden().frame(maxWidth: 214)
            Button { microphones = AssistantMicrophone.inputs() } label: {
                Image(systemName: "arrow.clockwise").frame(width: 26, height: 26)
            }.buttonStyle(LumenButton(.icon)).help("刷新输入设备").accessibilityLabel("刷新输入设备")
        }
        .padding(.vertical, 10)
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            microphones = AssistantMicrophone.inputs()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            microphones = AssistantMicrophone.inputs()
        }
    }

    private var microphonePermission: some View {
        let needsRequest = mic == .notDetermined
        let badge = switch mic {
        case .notDetermined: "未申请"
        case .denied: "已拒绝"
        case .restricted: "受限制"
        default: "未授权"
        }
        return settingsPermissionRow(
            title: "麦克风",
            detail: needsRequest ? "申请权限不会开始收音。" : "仅收音时使用，录音不保存。",
            granted: mic == .authorized, deniedText: requestingMic ? "等待授权" : badge,
            actionTitle: needsRequest ? "请求授权…" : "系统设置…"
        ) {
            guard needsRequest else { AssistantSettingsLinks.open("Privacy_Microphone"); return }
            guard !requestingMic, SessionActivity.current.active else { return }
            requestingMic = true
            Task {
                _ = await AssistantMicrophone.requestAccess()
                requestingMic = false
                refreshMicrophone()
            }
        }.disabled(requestingMic || engine.speechTest.active)
    }

    private func permission(_ title: String, _ detail: String, _ granted: Bool, _ pane: String) -> some View {
        settingsPermissionRow(title: title, detail: detail, granted: granted, actionTitle: "系统设置…") {
            AssistantSettingsLinks.open(pane)
        }
    }

    private func refreshPermissions() {
        if #available(macOS 26, *) { microphones = AssistantMicrophone.inputs() }
        refreshMicrophone()
        ax = AXIsProcessTrusted()
        screen = CGPreflightScreenCaptureAccess()
    }

    private func refreshMicrophone() {
        mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic == .denied || mic == .restricted {
            if case .available = speech { speech = .microphoneDenied }
        } else if speech == .microphoneDenied {
            engine.speechTest.reset()
            speech = .available(locale: engine.config.speechLocale)
        }
    }

    private func refreshSpeech() async {
        if let service = AssistantSpeech.service() {
            let status = await service.availability(locale: engine.config.speechLocale)
            if !Task.isCancelled { speech = status }
        }
    }

    private func setting<T>(_ path: WritableKeyPath<AssistantConfig, T>) -> Binding<T> {
        Binding(get: { engine.config[keyPath: path] }, set: { value in
            do { try update(path, value) } catch { self.error = error.localizedDescription }
        })
    }

    private func update<T>(_ path: WritableKeyPath<AssistantConfig, T>, _ value: T) throws {
        var config = engine.config
        config[keyPath: path] = value
        try launcher.store.saveAssistantConfig(config)
        try engine.reloadSettings()
        error = nil
    }

    private func enable(_ enabled: Bool) {
        do {
            try update(\.enabled, enabled)
            if enabled {
                let key = try LauncherKey.assistant.saved(in: launcher.store) ?? LauncherKey.assistant.fallback
                try register(key, .assistant)
            } else { try register(nil, .assistant) }
        } catch { self.error = error.localizedDescription }
    }
}

@available(macOS 26, *)
struct AssistantSpeechTestRow: View {
    let engine: AssistantEngine
    let availability: AssistantSpeechAvailability
    private var test: AssistantSpeechTest { engine.speechTest }

    private var hint: String {
        if engine.state != .idle { return "请先关闭助手悬浮条。" }
        switch test.phase {
        case .starting: return "正在准备麦克风…"
        case .listening: return "请说话，最多收音 15 秒。按 Esc 取消。"
        case .finishing: return "正在完成识别…"
        case .finished: return test.transcript.isEmpty ? "没有识别到语音，请检查麦克风或识别语言。" : "测试完成，仅在本机显示。"
        default: return "测试内容只在本机显示，不发送给模型，也不执行指令。"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                settingsCaption(test.inputName.isEmpty ? availability.message : test.inputName, hint)
                Spacer(minLength: 0)
                if test.active {
                    Button("停止测试", action: test.stop).disabled(test.phase == .finishing)
                } else {
                    if test.phase != .idle {
                        Button("清除", action: test.reset)
                    }
                    Button(test.phase == .idle ? "语音测试" : "重新测试") {
                        guard engine.state == .idle else { return }
                        test.start(using: AppleSpeechEngine(), locale: engine.config.speechLocale,
                                   microphoneUID: engine.config.microphoneUID)
                    }.disabled(engine.state != .idle)
                }
            }.buttonStyle(LumenButton(.secondary))
            if test.phase == .listening {
                HStack {
                    Text("输入音量").font(.caption).foregroundStyle(LumenStyle.secondary)
                    ProgressView(value: test.level).tint(LumenStyle.mint).accessibilityLabel("输入音量")
                }
            }
            if !test.transcript.isEmpty {
                Text(verbatim: test.transcript).lineLimit(4).truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10).lumenField()
            }
            if case .failed(let message) = test.phase { settingsNotice(message, kind: .error) }
        }.padding(.vertical, 9)
    }
}
