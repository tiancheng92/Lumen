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
    @State private var address = ""
    @State private var name = ""
    @State private var key = ""
    @State private var stored = false
    @State private var remote = false
    @State private var warning = false
    @State private var models: [String] = []
    @State private var picking = false
    @State private var vocab = ""
    @State private var error: String?
    @State private var status = ""
    @State private var request: Task<Void, Never>?
    @State private var speech: AssistantSpeechAvailability = .unsupportedOS
    @State private var progress: Progress?
    @State private var download: Task<Void, Never>?
    @State private var mic = false
    @State private var ax = false
    @State private var screen = false

    var body: some View {
        Group {
            SettingsSection(title: "桌面助手", topSpacing: 0) {
                Toggle(isOn: Binding(get: { engine.config.enabled }, set: enable)) {
                    settingsCaption("启用桌面助手", "按需唤起。按 Esc 停止操作，关闭悬浮条清空会话。")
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
            address = config.modelURL
            name = config.modelName
            remote = config.allowRemote
            stored = (try? launcher.store.get("assistant_model_key").isEmpty) == false
            vocab = config.customVocab.joined(separator: "\n")
            refreshPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshPermissions() }
        .task(id: engine.config.speechLocale) { await refreshSpeech() }
        .onDisappear { cancelRequest(); download?.cancel(); progress?.cancel(); key = "" }
    }

    private var modelCard: some View {
        SettingsSection(title: "独立模型服务", footer: "与翻译模型分开配置。更换地址需重新填写密钥。测试连接仅发送一条固定短消息。") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ForEach(["oMLX", "Ollama", "LM Studio"], id: \.self) { preset in
                        let port = preset == "oMLX" ? "10086" : preset == "Ollama" ? "11434" : "1234"
                        Button(preset) { changeAddress("http://127.0.0.1:\(port)/v1") }
                            .buttonStyle(LumenButton(.secondary)).help("127.0.0.1:" + port)
                    }
                }
                LabeledContent("接口地址") {
                    TextField("http://127.0.0.1:10086/v1", text: Binding(get: { address }, set: changeAddress))
                        .textFieldStyle(.plain).padding(8).lumenField().accessibilityLabel("助手接口地址")
                }
                LabeledContent("API Key") {
                    SecureField(stored ? "密钥已保存，留空继续使用" : "无鉴权的本机服务可留空", text: $key)
                        .textFieldStyle(.plain).padding(8).lumenField().accessibilityLabel("助手 API Key")
                        .onChange(of: key) { cancelRequest(); models = [] }
                    if stored {
                        Button("移除") { stored = false; key = ""; cancelRequest(); status = "保存后移除密钥" }
                    }
                }
                LabeledContent("模型名称") {
                    TextField("选择模型或输入模型 ID", text: $name)
                        .textFieldStyle(.plain).padding(8).lumenField().accessibilityLabel("助手模型名称")
                        .onChange(of: name) { cancelRequest() }
                    Button("选择") { picking = true }.disabled(models.isEmpty)
                        .popover(isPresented: $picking) { ModelPicker(models: models, name: $name, picking: $picking) }
                    Button("刷新") { connect(list: true) }.disabled(request != nil)
                }
                Toggle("允许连接远程 HTTPS 服务", isOn: Binding(get: { remote }, set: { enabled in
                    cancelRequest()
                    if enabled { warning = true } else { remote = false }
                })).toggleStyle(.switch)
                    .alert("允许将桌面观测数据发送到远程服务？", isPresented: $warning) {
                        Button("取消", role: .cancel) {}
                        Button("允许远程 HTTPS", role: .destructive) { remote = true }
                    } message: { Text("开启后，指令、窗口标题、控件文本与截图可能离开本机。请仅连接可信服务。") }
                if engine.config.allowRemote {
                    settingsNotice("已保存的配置允许远程 HTTPS。更改地址或关闭远程连接后，请保存配置。")
                }
                HStack {
                    if request != nil { ProgressView().controlSize(.small) }
                    Text(verbatim: status).font(.caption).foregroundStyle(LumenStyle.secondary)
                    Spacer()
                    Button(request == nil ? "测试连接" : "取消") {
                        if request == nil { connect(list: name.isEmpty) } else { cancelRequest() }
                    }.buttonStyle(LumenButton(.secondary))
                    Button("保存配置", action: saveModel).buttonStyle(LumenButton(.primary)).disabled(request != nil)
                }
                Divider()
                Picker("推理强度", selection: setting(\.reasoningEffort)) {
                    Text("关闭思考 · 推荐").tag(AssistantReasoningEffort.none)
                    Text("轻度思考").tag(AssistantReasoningEffort.low)
                }.pickerStyle(.segmented)
                Text("本机实测关闭思考响应更快，视觉定位更准确。").font(.caption).foregroundStyle(LumenStyle.secondary)
            }.padding(.vertical, 14)
        }
    }

    private var speechCard: some View {
        SettingsSection(title: "语音识别") {
            if #available(macOS 26, *) {
                Toggle("启用语音输入", isOn: setting(\.voiceEnabled)).toggleStyle(.switch).frame(minHeight: 48)
                Picker("识别语言", selection: setting(\.speechLocale)) {
                    Text("简体中文 · 中英混说").tag("zh_CN")
                    Text("繁体中文").tag("zh_TW")
                    Text("English").tag("en_US")
                }.disabled(download != nil)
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

    private func permission(_ title: String, _ detail: String, _ granted: Bool, _ pane: String) -> some View {
        settingsPermissionRow(title: title, detail: detail, granted: granted, actionTitle: "系统设置…") {
            AssistantSettingsLinks.open(pane)
        }
    }

    private func refreshPermissions() {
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

    private func changeAddress(_ url: String) {
        guard address != url else { return }
        cancelRequest()
        address = url
        key = ""
        stored = false
        models = []
    }

    private func credential() throws -> String {
        if key.isEmpty && stored && address == engine.config.modelURL {
            guard try launcher.store.get("assistant_model_url") == address else { throw LumenError("请重新打开设置。") }
            return try launcher.store.assistantModelKey()
        }
        return key
    }

    private func cancelRequest() {
        request?.cancel()
        request = nil
        status = ""
    }

    private func connect(list: Bool) {
        cancelRequest()
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            do {
                var config = engine.config
                config.modelURL = address
                config.modelName = name
                config.allowRemote = remote
                let client = try AssistantModelClient(config: config, key: credential())
                if list {
                    let ids = try await client.models()
                    try Task.checkCancellation()
                    models = ids
                    status = "找到 \(ids.count) 个模型"
                    picking = !ids.isEmpty
                } else {
                    _ = try await client.complete([AssistantMessage(.user, "请回答 OK")], mode: .ask, tools: [], choice: .none, test: true)
                    try Task.checkCancellation()
                    status = "连接成功"
                }
            } catch { if !Task.isCancelled { status = error.localizedDescription } }
        }
    }

    private func saveModel() {
        do {
            let secret = try credential()
            try launcher.store.saveAssistantModel(url: address, name: name, key: secret, allowRemote: remote)
            try engine.reloadSettings()
            address = engine.config.modelURL
            name = engine.config.modelName
            key = ""
            stored = !secret.isEmpty
            status = "配置已保存"
        } catch { status = error.localizedDescription }
    }
}
