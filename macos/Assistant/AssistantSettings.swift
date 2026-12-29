import AVFoundation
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
    @State private var mic = false
    @State private var ax = false
    @State private var screen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsSection(title: "桌面助手", topSpacing: 0) {
                Toggle(isOn: Binding(get: { engine.config.enabled }, set: enable)) {
                    settingsCaption("启用桌面助手", "按需唤起。按 Esc 停止操作，关闭悬浮条清空会话。")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).frame(minHeight: 60)
                Divider()
                shortcut.disabled(!engine.config.enabled)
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
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshPermissions() }
        .task(id: engine.config.speechLocale) { await refreshSpeech() }
        .onDisappear { download?.cancel(); progress?.cancel() }
    }

    private var modelCard: some View {
        SettingsSection(title: "助手模型", footer: "使用支持工具调用的模型。看屏需支持图像输入，指令和观察结果会发送给所选来源。") {
            ModelSelectionView(store: launcher.store, usage: .assistant, configure: { launcher.showSettings(.model) },
                               changed: engine.reloadSettings)
            Divider()
            Picker("推理强度", selection: setting(\.reasoningEffort)) {
                Text("关闭思考 · 推荐").tag(AssistantReasoningEffort.none)
                Text("轻度思考").tag(AssistantReasoningEffort.low)
            }.pickerStyle(.segmented).padding(.vertical, 14)
        }
    }

    private var speechCard: some View {
        SettingsSection(title: "语音识别") {
            if #available(macOS 26, *) {
                Toggle(isOn: setting(\.voiceEnabled)) {
                    Text("启用语音输入").frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).frame(minHeight: 48)
                Divider()
                microphonePicker
                Divider()
                HStack {
                    Text("识别语言")
                    Spacer()
                    Picker("识别语言", selection: setting(\.speechLocale)) {
                        Text("简体中文 · 中英混说").tag("zh_CN")
                        Text("繁体中文").tag("zh_TW")
                        Text("English").tag("en_US")
                    }.labelsHidden().disabled(download != nil).frame(width: 214)
                }.frame(minHeight: 44)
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
                Divider()
                permission("麦克风", "仅收音时使用，录音不保存。", mic, "Privacy_Microphone")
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

    private func permission(_ title: String, _ detail: String, _ granted: Bool, _ pane: String) -> some View {
        settingsPermissionRow(title: title, detail: detail, granted: granted, actionTitle: "系统设置…") {
            AssistantSettingsLinks.open(pane)
        }
    }

    private func refreshPermissions() {
        if #available(macOS 26, *) { microphones = AssistantMicrophone.inputs() }
        mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        ax = AXIsProcessTrusted()
        screen = CGPreflightScreenCaptureAccess()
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
