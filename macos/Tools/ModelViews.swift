import SwiftUI

struct ModelSettings: View {
    let store: Store
    let changed: () throws -> Void
    @State private var sources = [ModelSource]()
    @State private var selected: ModelSource?
    @State private var sourceName = ""
    @State private var address = ""
    @State private var token = ""
    @State private var savedToken = false
    @State private var legacy = false
    @State private var confirmDelete = false
    @State private var confirmReplace = false
    @State private var status = ""
    @State private var failed = false
    @State private var test: Task<Void, Never>?
    @FocusState private var focused: Field?

    private enum Field { case source, address, token }
    private var keepToken: Bool { savedToken && selected?.url == address && token.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Label("OpenAI 兼容来源", systemImage: "network").font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Menu("使用预设") {
                    Button("oMLX") { preset("http://127.0.0.1:10086/v1") }
                    Button("Ollama") { preset("http://127.0.0.1:11434/v1") }
                    Button("LM Studio") { preset("http://127.0.0.1:1234/v1") }
                    Button("DeepSeek") { preset("https://api.deepseek.com") }
                    Button("OpenAI") { preset("https://api.openai.com/v1") }
                }.menuStyle(.borderlessButton).fixedSize()
                Button { load(nil); focused = .source } label: { Label("添加来源", systemImage: "plus") }
                    .buttonStyle(LumenButton(.secondary)).disabled(selected == nil && sources.isEmpty)
            }
            if !sources.isEmpty {
                HStack {
                    Menu {
                        ForEach(sources) { source in
                            Button { load(source) } label: {
                                if selected?.id == source.id { Label(source.title, systemImage: "checkmark") }
                                else { Text(verbatim: source.title) }
                            }
                        }
                    } label: {
                        Label(selected?.title ?? "新来源", systemImage: "server.rack").lineLimit(1)
                    }.frame(maxWidth: 240, alignment: .leading).accessibilityLabel("选择来源")
                    Spacer()
                    if let selected {
                        Button { confirmDelete = true } label: { Label("删除来源", systemImage: "trash") }
                            .buttonStyle(LumenButton(.secondary)).foregroundStyle(LumenStyle.coral)
                            .alert("删除来源「" + selected.title + "」？", isPresented: $confirmDelete) {
                                Button("取消", role: .cancel) {}
                                Button("删除", role: .destructive) {
                                    do {
                                        try store.removeSource(id: selected.id)
                                        try changed()
                                        try reload()
                                    } catch { fail(error) }
                                }
                            } message: { Text("此来源和 Token 将被移除，使用它的功能会清空模型选择。") }
                    }
                }
            }
            if legacy {
                HStack(spacing: 12) {
                    settingsNotice("迁移旧 Token 需读取一次钥匙串，也可直接重新填写。", kind: .info)
                    Spacer()
                    Button("迁移旧 Token") {
                        do {
                            _ = try store.modelKey(migrate: true)
                            legacy = false
                            resetTest()
                            status = "旧 Token 已迁移"
                        } catch { fail(error) }
                    }.buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }.padding(14).lumenCard()
            }
            VStack(spacing: 12) {
                LabeledContent {
                    TextField("例如 deepseek 或 oMLX", text: $sourceName)
                        .textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 30)
                        .lumenField(focused: focused == .source).focused($focused, equals: .source)
                        .accessibilityLabel("来源名称")
                } label: { fieldLabel("来源名称") }
                Divider()
                LabeledContent {
                    TextField("https://api.openai.com/v1", text: Binding(get: { address }, set: {
                        if $0 != address { resetTest(); token = ""; address = $0 }
                    }))
                    .textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 30)
                    .lumenField(focused: focused == .address).focused($focused, equals: .address)
                    .accessibilityLabel("Base URL")
                } label: { fieldLabel("Base URL") }
                Divider()
                LabeledContent {
                    HStack(spacing: 8) {
                        SecureField(keepToken ? (legacy ? "请迁移或重新填写" : "已保存，留空继续使用") : "无需鉴权的服务可留空",
                                    text: Binding(get: { token }, set: { resetTest(); token = $0 }))
                            .textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 30)
                            .lumenField(focused: focused == .token).focused($focused, equals: .token)
                            .accessibilityLabel("Token")
                        if keepToken {
                            Button {
                                resetTest()
                                savedToken = false
                                status = "保存后移除 Token"
                            } label: {
                                Image(systemName: "trash").foregroundStyle(LumenStyle.secondary).frame(width: 30, height: 30)
                            }.buttonStyle(LumenButton(.icon)).help("移除已保存的 Token").accessibilityLabel("移除已保存的 Token")
                        }
                    }
                } label: { fieldLabel("Token") }
            }.padding(16).lumenCard()
            settingsNotice("在「翻译」和「桌面助手」中分别选择模型。测试连接只请求模型列表。", kind: .info)
            if let selected, address != selected.url {
                settingsNotice("更换 Base URL 需要重新填写 Token。保存后，使用此来源的功能需重新选择模型。")
            }
            HStack(spacing: 10) {
                if test != nil { ProgressView().controlSize(.small) }
                Text(status).foregroundStyle(failed ? LumenStyle.coral : LumenStyle.mint)
                    .font(.system(size: 12.5, weight: .medium)).lineLimit(2).help(status)
                Spacer(minLength: 5)
                Button(test == nil ? "测试连接" : "取消测试") {
                    if test != nil { resetTest() } else { testConnection() }
                }.buttonStyle(LumenButton(.secondary)).disabled(address.isEmpty || (legacy && keepToken))
                Button("保存来源") {
                    if legacy { confirmReplace = true } else { save() }
                }
                .buttonStyle(LumenButton(.primary)).disabled(legacy && keepToken)
                .alert("替换未迁移的旧 Token？", isPresented: $confirmReplace) {
                    Button("取消", role: .cancel) {}
                    Button("替换并保存", role: .destructive) { save() }
                } message: { Text("保存后将无法再从旧配置恢复 Token。此操作不会访问钥匙串。") }
            }.controlSize(.large)
        }
        .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        .onAppear { do { try reload() } catch { fail(error) } }
        .onDisappear { resetTest(); token = "" }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title).font(.system(size: 13.5, weight: .medium)).frame(width: 72, alignment: .leading)
    }

    private func fail(_ error: Error) {
        status = error.localizedDescription
        failed = true
    }

    private func resetTest() {
        test?.cancel()
        test = nil
        status = ""
        failed = false
    }

    private func load(_ source: ModelSource?) {
        resetTest()
        selected = source
        sourceName = source?.title ?? ""
        address = source?.url ?? ""
        token = ""
        savedToken = source?.hasKey ?? false
        legacy = false
        if source?.id == ModelSource.original {
            do { legacy = try store.hasLegacyModelKey() }
            catch { fail(error) }
        }
    }

    private func reload(id: String? = nil) throws {
        sources = try store.modelSources()
        load(sources.first { $0.id == id } ?? sources.first)
    }

    private func preset(_ url: String) {
        if let selected, selected.url != url { load(nil) }
        if address != url { resetTest(); token = ""; address = url }
        if sourceName.isEmpty { sourceName = ModelSource.suggestedName(url) }
    }

    private func secret() throws -> String {
        if keepToken, let selected { return try store.sourceKey(selected) }
        return try ModelClient.validatedKey(token)
    }

    private func testConnection() {
        resetTest()
        test = Task {
            do {
                try Task.checkCancellation()
                let list = try await ModelClient.listModels(url: address, key: secret())
                try Task.checkCancellation()
                status = "连接成功 · 返回 \(list.ids.count) 个模型"
            } catch {
                guard !Task.isCancelled else { return }
                fail(error)
            }
            test = nil
        }
    }

    private func save() {
        resetTest()
        do {
            let id = try store.saveSource(id: selected?.id, title: sourceName, url: address, key: secret(), replacingLegacy: legacy)
            try changed()
            try reload(id: id)
            status = "来源已保存"
        } catch { fail(error) }
    }
}

struct ModelSelectionView: View {
    let store: Store
    let usage: ModelUsage
    let configure: () -> Void
    var changed: () throws -> Void = {}
    @State private var sources = [ModelSource]()
    @State private var current: ModelChoice?
    @State private var pendingRemote: ModelChoice?
    @State private var error: String?
    @State private var picking = false
    @State private var test: Task<Void, Never>?
    @State private var tested = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button { picking = true } label: {
                    HStack {
                        Label(current?.displayName ?? "选择来源和模型", systemImage: "cpu")
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Image(systemName: "chevron.down")
                    }
                }.buttonStyle(LumenButton(.secondary)).disabled(sources.isEmpty)
                    .help(current?.displayName ?? (sources.isEmpty ? "请先添加来源" : "选择来源和模型"))
                    .popover(isPresented: $picking) {
                        if let source = current?.source ?? sources.first {
                            ModelPicker(store: store, sources: sources, current: current, select: select, source: source)
                        }
                    }
                Button(sources.isEmpty ? "添加来源…" : "管理来源…", action: configure)
                    .buttonStyle(LumenButton(.secondary))
            }
            if let current {
                HStack(spacing: 8) {
                    if test != nil { ProgressView().controlSize(.small) }
                    Text(tested ? "模型已响应" : "测试会发送简短请求，可能产生费用。")
                        .font(.caption).foregroundStyle(tested ? LumenStyle.mint : LumenStyle.secondary)
                    Spacer()
                    Button(test == nil ? "测试模型" : "取消测试") {
                        if test != nil { resetTest() } else { testModel(current) }
                    }.buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
            }
            if let error { settingsNotice(error, kind: .error) }
        }.padding(.vertical, 10)
            .onAppear { do { try reload() } catch { self.error = error.localizedDescription } }
            .onDisappear { pendingRemote = nil; resetTest() }
            .alert("确认将桌面助手连接到远程服务？", isPresented: Binding(
                get: { pendingRemote != nil }, set: { if !$0 { pendingRemote = nil } }
            ), presenting: pendingRemote) { choice in
                Button("取消", role: .cancel) {}
                Button("确认使用远程来源") { apply(choice) }
            } message: { choice in
                let host = URL(string: choice.source.url)?.host() ?? "远程服务"
                Text(verbatim: "使用远程来源「\(choice.source.title)」时，你的指令、窗口控件文本与屏幕截图可能会发送到 \(host)。如更注重隐私，建议选择本机模型（如 oMLX / Ollama）。")
            }
    }

    private func reload() throws {
        current = try store.selectedModel(usage)
        sources = try store.modelSources()
    }

    private func select(_ choice: ModelChoice?) {
        picking = false
        resetTest()
        if let choice, choice.requiresRemoteConfirmation(for: usage) {
            pendingRemote = choice
            return
        }
        apply(choice)
    }

    private func apply(_ choice: ModelChoice?) {
        do {
            try store.selectModel(choice, for: usage)
            try changed()
            try reload()
        } catch { self.error = error.localizedDescription }
    }

    private func resetTest() {
        test?.cancel()
        test = nil
        tested = false
        error = nil
    }

    private func testModel(_ choice: ModelChoice) {
        resetTest()
        test = Task {
            do {
                try Task.checkCancellation()
                guard try store.selectedModel(usage) == choice else { throw LumenError("模型配置已更改，请重新选择。") }
                switch usage {
                case .assistant:
                    let config = try store.assistantConfig()
                    let client = try AssistantModelClient(config: config, key: store.assistantModelKey())
                    let tools = AssistantTools.schemas(for: .act).filter { $0.name == "finish_task" }
                    let reply = try await client.complete([AssistantMessage(.user, "Call finish_task with summary OK.")],
                        mode: .act, tools: tools, choice: .required,
                        effort: config.reasoningEffort.resolvedEffort(mode: .act, recovering: false), test: true)
                    guard reply.toolCalls.first?.name == "finish_task" else {
                        throw LumenError("模型已响应，但没有按要求调用工具。")
                    }
                case .translation:
                    let model = try store.translationModel()
                    _ = try await model.client.complete(instruction: "Reply with OK only.", text: "ping", purpose: .connectionTest)
                }
                try Task.checkCancellation()
                tested = true
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            test = nil
        }
    }
}

private struct ModelPicker: View {
    let store: Store
    let sources: [ModelSource]
    let current: ModelChoice?
    let select: (ModelChoice?) -> Void
    @State var source: ModelSource
    @State private var models = [String]()
    @State private var query = ""
    @State private var loading = true
    @State private var error: String?
    @State private var refresh = 0

    private var manual: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Picker("来源", selection: Binding(get: { source.id }, set: { id in
                    guard let next = sources.first(where: { $0.id == id }) else { return }
                    source = next
                    query = ""
                    models = []
                    refresh += 1
                })) {
                    ForEach(sources) { Text(verbatim: $0.title).tag($0.id) }
                }
                if loading { ProgressView().controlSize(.small) }
                Button { refresh += 1 } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 26, height: 26)
                }.buttonStyle(LumenButton(.icon)).disabled(loading)
                    .accessibilityLabel("刷新模型列表").help("刷新模型列表")
            }
            Text(verbatim: source.url).font(.caption).foregroundStyle(LumenStyle.secondary)
                .lineLimit(1).truncationMode(.middle).help(source.url)
            SettingsSearchField(prompt: "搜索模型或手动填写模型 ID", query: $query)
            if let error { settingsNotice(error) }
            let results = models.filter { manual.isEmpty || $0.localizedCaseInsensitiveContains(manual) }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(results, id: \.self) { id in
                        let choice = ModelChoice(source: source, model: id)
                        Button { select(choice) } label: {
                            HStack {
                                Text(verbatim: choice.displayName).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                if choice == current { Image(systemName: "checkmark").foregroundStyle(LumenStyle.accent) }
                            }.padding(.horizontal, 10).frame(height: 30).lumenRow(selected: choice == current)
                        }.buttonStyle(.plain).help(choice.displayName)
                    }
                    if results.isEmpty && !loading {
                        Text("没有匹配的模型，可手动填写 ID。").font(.caption).foregroundStyle(LumenStyle.secondary).padding(.top, 8)
                    }
                }
            }.id(query)
            Divider()
            HStack {
                if current != nil {
                    Button("清除选择") { select(nil) }.buttonStyle(LumenButton(.secondary))
                }
                Spacer()
                if !manual.isEmpty && !models.contains(manual) {
                    let choice = ModelChoice(source: source, model: manual)
                    Button("使用 " + choice.displayName) { select(choice) }
                        .lineLimit(1).truncationMode(.middle).buttonStyle(LumenButton(.primary)).help(choice.displayName)
                }
            }.frame(height: 30)
        }
        .padding(14).frame(width: 415, height: 356)
        .background(LumenStyle.background)
        .task(id: refresh) {
            loading = true
            error = nil
            do {
                let list = try await ModelClient.listModels(url: source.url, key: store.sourceKey(source))
                try Task.checkCancellation()
                models = list.ids
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}
