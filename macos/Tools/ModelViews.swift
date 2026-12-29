import SwiftUI

struct ModelSettings: View {
    let store: Store
    let changed: () throws -> Void
    @State private var sources = [ModelSource]()
    @State private var selected: ModelSource?
    @State private var sourceName = ""
    @State private var confirmDelete = false
    @State private var address = ""
    @State private var original = ""
    @State private var name = ""
    @State private var key = ""
    @State private var savedKey = false
    @State private var legacy = false
    @State private var confirmReplace = false
    @State private var status = ""
    @State private var failed = false
    @State private var models: [String] = []
    @State private var catalogStatus = ""
    @State private var catalogFailed = false
    @State private var lookup: Task<Void, Never>?
    @State private var test: Task<Void, Never>?
    @State private var picking = false
    @FocusState private var focusedField: Field?

    private enum Field { case address, key, name }

    private var keepKey: Bool { savedKey && address == original && key.isEmpty }
    private var model: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var url: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("OpenAI 兼容接口", systemImage: "network").font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Menu("使用预设") {
                    Button("oMLX") { preset("http://127.0.0.1:10086/v1", "") }
                    Button("Ollama") { preset("http://127.0.0.1:11434/v1", "") }
                    Button("LM Studio") { preset("http://127.0.0.1:1234/v1", "") }
                    Button("DeepSeek · Flash") { preset("https://api.deepseek.com", "deepseek-flash") }
                    Button("DeepSeek · Pro") { preset("https://api.deepseek.com", "deepseek-v4-pro") }
                    Button("OpenAI") { preset("https://api.openai.com/v1", "") }
                }
                .menuStyle(.borderlessButton).tint(LumenStyle.ink).fixedSize()
                .padding(.horizontal, 10).frame(height: 26)
                .background(Color.primary.opacity(0.075), in: LumenStyle.control)
                .overlay(LumenStyle.control.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.7))
            }
            HStack(spacing: 10) {
                Menu {
                    ForEach(sources) { source in
                        Button(source.title + "/" + source.model) { load(source) }
                    }
                } label: {
                    Label(selected?.title ?? "新来源", systemImage: "server.rack")
                }
                .disabled(sources.isEmpty).frame(maxWidth: 240)
                Spacer()
                Button { load(nil) } label: { Label("添加来源", systemImage: "plus") }
                    .buttonStyle(LumenButton(.secondary))
                if let selected {
                    Button { confirmDelete = true } label: { Image(systemName: "trash").frame(width: 28, height: 28) }
                        .buttonStyle(LumenButton(.icon)).accessibilityLabel("删除来源")
                        .alert("删除来源「" + selected.title + "」？", isPresented: $confirmDelete) {
                            Button("取消", role: .cancel) {}
                            Button("删除", role: .destructive) {
                                do {
                                    try store.removeSource(id: selected.id)
                                    try changed()
                                    sources = try store.modelSources()
                                    load(sources.first)
                                } catch { failed = true; status = error.localizedDescription }
                            }
                        } message: { Text("此来源的配置及密钥将被移除，正在使用它的功能将清空模型选择。") }
                }
            }
            if legacy {
                HStack(spacing: 12) {
                    settingsNotice("迁移旧密钥需读取一次钥匙串，也可直接重新填写。", kind: .info)
                    Spacer()
                    Button("迁移旧密钥") {
                        do {
                            _ = try store.modelKey(migrate: true)
                            legacy = false
                            cancelTest()
                            status = "旧密钥已迁移"
                            if keepKey { fetch() }
                        } catch { failed = true; status = error.localizedDescription }
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
                .padding(.horizontal, 14).padding(.vertical, 10).lumenCard()
            }
            VStack(spacing: 12) {
                LabeledContent {
                    TextField("例如 deepseek 或 oMLX", text: $sourceName)
                        .textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 30)
                        .lumenField().accessibilityLabel("来源名称")
                } label: { fieldLabel("来源名称") }
                Divider()
                LabeledContent {
                    TextField("https://api.openai.com/v1", text: Binding(get: { address }, set: changeAddress))
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 10).frame(height: 30)
                        .lumenField(focused: focusedField == .address)
                        .focused($focusedField, equals: .address)
                        .accessibilityLabel("接口地址")
                } label: { fieldLabel("接口地址") }
                Divider()
                LabeledContent {
                    HStack(spacing: 8) {
                        SecureField(keepKey ? (legacy ? "请迁移或重新填写" : "密钥已保存，留空继续使用") : "无鉴权的本地服务可留空",
                                    text: Binding(get: { key }, set: changeKey))
                            .textFieldStyle(.plain)
                            .padding(.horizontal, 10).frame(height: 30)
                            .lumenField(focused: focusedField == .key)
                            .accessibilityLabel("API Key")
                            .focused($focusedField, equals: .key)
                            .onSubmit { fetch() }
                            .onChange(of: focusedField == .key) { _, active in
                                if !active && !key.isEmpty && lookup == nil && catalogStatus.isEmpty { fetch() }
                            }
                        if keepKey {
                            Button {
                                savedKey = false
                                resetConnection()
                                status = "保存后移除密钥"
                            } label: {
                                Image(systemName: "trash").foregroundStyle(LumenStyle.secondary)
                                    .frame(width: 30, height: 30)
                            }
                            .buttonStyle(LumenButton(.icon))
                            .help("移除已保存的密钥").accessibilityLabel("移除已保存的密钥")
                        }
                    }
                } label: { fieldLabel("API Key") }
                Divider()
                LabeledContent {
                    HStack(spacing: 8) {
                        TextField("选择模型或手动填写 ID", text: $name)
                            .textFieldStyle(.plain)
                            .padding(.horizontal, 10).frame(height: 30)
                            .lumenField(focused: focusedField == .name)
                            .focused($focusedField, equals: .name)
                            .accessibilityLabel("模型名称")
                            .onChange(of: name) { _, _ in cancelTest() }
                        Button {
                            picking = true
                        } label: {
                            HStack(spacing: 5) {
                                Text(models.isEmpty ? "选择模型" : "选择模型 (\(models.count))")
                                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            }
                        }
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        .disabled(models.isEmpty)
                        .popover(isPresented: $picking, arrowEdge: .bottom) {
                            ModelPicker(models: models, name: $name, picking: $picking)
                        }
                        Button { fetch() } label: {
                            Image(systemName: "arrow.clockwise").frame(width: 30, height: 30)
                        }
                        .buttonStyle(LumenButton(.icon))
                        .help("刷新模型列表").accessibilityLabel("刷新模型列表")
                        .disabled(url.isEmpty || lookup != nil)
                    }
                } label: { fieldLabel("模型名称") }
                HStack(spacing: 6) {
                    if lookup != nil { ProgressView().controlSize(.small) }
                    Text(catalogStatus.isEmpty ? "填写地址和密钥后自动获取模型。更换地址需重新填写密钥。" : catalogStatus)
                        .foregroundStyle(catalogFailed ? LumenStyle.amber : LumenStyle.secondary)
                        .lineLimit(2).help(catalogStatus)
                    Spacer(minLength: 0)
                }.font(.system(size: 12))
            }
            .padding(16).lumenCard()
            Label(model.isEmpty ? "测试连接会请求模型列表，不发送剪贴板内容。" :
                    "测试会向所选模型发送一条简短消息，可能计费。不会发送剪贴板内容。",
                  systemImage: "lock.shield")
                .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
            HStack(spacing: 10) {
                if test != nil { ProgressView().controlSize(.small) }
                Text(status)
                    .foregroundStyle(failed ? LumenStyle.coral : LumenStyle.mint)
                    .font(.system(size: 12.5, weight: .medium)).lineLimit(2).help(status)
                Spacer(minLength: 5)
                Button(test == nil ? "测试连接" : "取消测试") {
                    if test != nil { cancelTest() }
                    else if model.isEmpty { fetch() }
                    else { testConnection() }
                }
                .buttonStyle(LumenButton(.secondary))
                .disabled(url.isEmpty || (model.isEmpty && lookup != nil))
                Button("保存配置") {
                    if legacy { confirmReplace = true } else { save() }
                }
                .buttonStyle(LumenButton(.primary)).disabled(legacy && keepKey)
                .alert("替换未迁移的旧密钥？", isPresented: $confirmReplace) {
                    Button("取消", role: .cancel) {}
                    Button("替换并保存", role: .destructive) { save() }
                } message: {
                    Text("保存后将无法再从旧配置恢复 API Key。此操作不会访问钥匙串。")
                }
            }.controlSize(.large)
        }
        .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        .onAppear {
            do {
                sources = try store.modelSources()
                load(sources.first)
            } catch { failed = true; status = error.localizedDescription }
        }
        .onDisappear { resetConnection() }
    }

    private func load(_ source: ModelSource?) {
        resetConnection()
        selected = source
        sourceName = source?.title ?? ""
        original = source?.url ?? ""
        address = original
        name = source?.model ?? ""
        key = ""
        savedKey = source?.hasKey ?? false
        models = source?.models ?? []
        legacy = false
        if source?.id == ModelSource.original {
            do { legacy = try store.hasLegacyModelKey() }
            catch { failed = true; status = error.localizedDescription }
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title).font(.system(size: 13.5, weight: .medium)).frame(width: 66, alignment: .leading)
    }

    private func cancelTest() {
        test?.cancel()
        test = nil
        status = ""
        failed = false
    }

    private func resetConnection() {
        cancelTest()
        lookup?.cancel()
        lookup = nil
        picking = false
        models = []
        catalogStatus = ""
        catalogFailed = false
    }

    private func preset(_ url: String, _ model: String) {
        if let selected, selected.url != url { load(nil) }
        changeAddress(url)
        if sourceName.isEmpty { sourceName = ModelSource.suggestedName(url) }
        name = model
    }

    private func changeAddress(_ value: String) {
        guard value != address else { return }
        resetConnection()
        key = ""
        address = value
        if keepKey && !legacy { fetch(delayed: true) }
    }

    private func changeKey(_ value: String) {
        guard value != key else { return }
        let pasted = value.count > key.count + 1
        resetConnection()
        key = value
        // Wait for a paste, Return or focus loss before sending a hand-typed key.
        if (pasted && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || (keepKey && !legacy) {
            fetch(delayed: true)
        }
    }

    private func secret() throws -> String {
        guard keepKey else { return key.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let selected, selected.url == address else { throw LumenError("请重新输入密钥。") }
        return try store.sourceKey(selected)
    }

    private func requestKey() throws -> String {
        let value = try secret()
        let host = URL(string: url)?.host?.lowercased() ?? ""
        guard !value.isEmpty || ["localhost", "127.0.0.1", "[::1]"].contains(host) else {
            throw LumenError("请先填写 API Key。")
        }
        return value
    }

    private func fetch(delayed: Bool = false) {
        lookup?.cancel()
        guard !url.isEmpty else { return }
        catalogFailed = false
        catalogStatus = "正在获取模型列表…"
        lookup = Task {
            do {
                if delayed { try await Task.sleep(for: .milliseconds(500)) }
                try Task.checkCancellation()
                let list = try await ModelClient.listModels(url: url, key: requestKey())
                try Task.checkCancellation()
                models = list.ids
                switch list.source {
                case .user:
                    catalogStatus = models.isEmpty ? "当前账号暂无可用模型，可手动填写 ID。" : "连接成功 · 当前账号可用 \(models.count) 个模型"
                case .publicCatalog:
                    catalogStatus = models.isEmpty ? "公共列表为空，可手动填写 ID。" : "已回退到公共列表（\(models.count) 个），请选择模型测试实际权限。"
                case .standard:
                    catalogStatus = models.isEmpty ? "连接成功，服务未返回模型，可手动填写 ID。" : "连接成功 · 已获取 \(models.count) 个模型"
                }
            } catch {
                guard !Task.isCancelled else { return }
                models = []
                catalogFailed = true
                catalogStatus = "获取失败 · " + error.localizedDescription
            }
            lookup = nil
        }
    }

    private func testConnection() {
        failed = false
        status = "正在测试模型…"
        test = Task {
            do {
                try Task.checkCancellation()
                let client = try ModelClient(url: url, name: model, key: requestKey())
                _ = try await client.complete(instruction: "Reply with OK only.", text: "ping", purpose: .connectionTest)
                try Task.checkCancellation()
                status = "连接成功，模型已响应"
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                status = error.localizedDescription
            }
            test = nil
        }
    }

    private func save() {
        cancelTest()
        do {
            let secret = try secret()
            _ = try ModelClient(url: url, name: model, key: secret)
            let id = try store.saveSource(id: selected?.id, title: sourceName, url: url, model: model,
                                          models: models, key: secret, replacingLegacy: legacy)
            try changed()
            sources = try store.modelSources()
            load(sources.first { $0.id == id })
            status = "配置已保存"
        } catch { failed = true; status = error.localizedDescription }
    }
}

struct ModelPicker: View {
    let models: [String]
    @Binding var name: String
    @Binding var picking: Bool
    @State private var filter = ""
    @FocusState private var focused: Bool

    var body: some View {
        let results = filter.isEmpty ? models : models.filter { $0.localizedCaseInsensitiveContains(filter) }
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(focused ? LumenStyle.accent : LumenStyle.secondary)
                TextField("搜索模型 ID", text: $filter).textFieldStyle(.plain).focused($focused)
                    .onSubmit { if let first = results.first { choose(first) } }
                if !filter.isEmpty {
                    Button { filter = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10).frame(height: 30)
            .lumenField(focused: focused)
            if results.isEmpty {
                Text("没有匹配的模型").font(.system(size: 12.5)).foregroundStyle(LumenStyle.secondary)
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(results, id: \.self) { id in
                            Button { choose(id) } label: {
                                HStack {
                                    Text(verbatim: id).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    if name == id { Image(systemName: "checkmark").foregroundStyle(LumenStyle.accent) }
                                }
                                .padding(.horizontal, 10).frame(height: 30)
                                .lumenRow(selected: name == id)
                            }.buttonStyle(.plain).help(id)
                        }
                    }
                }.id(filter)
            }
        }
        .padding(10).frame(width: 335, height: min(300, 62 + CGFloat(models.count * 32)))
        .background(LumenStyle.background)
        .onAppear { focused = true }
    }

    private func choose(_ id: String) {
        name = id
        picking = false
    }
}

struct ModelSelectionView: View {
    let store: Store
    let usage: ModelUsage
    let configure: () -> Void
    var changed: () throws -> Void = {}
    @State private var choices = [ModelChoice]()
    @State private var current: ModelChoice?
    @State private var error: String?
    @State private var picking = false
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button { query = ""; picking = true } label: {
                    HStack {
                        Label(current?.displayName ?? "选择来源和模型", systemImage: "cpu")
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Image(systemName: "chevron.down")
                    }
                }.buttonStyle(LumenButton(.secondary)).disabled(choices.isEmpty)
                    .help(current?.displayName ?? "请先添加模型来源")
                    .popover(isPresented: $picking) {
                        VStack(spacing: 8) {
                            SettingsSearchField(prompt: "搜索来源或模型", query: $query)
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(choices.filter { query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) },
                                            id: \.self) { choice in
                                        Button {
                                            select(choice)
                                        } label: {
                                            HStack {
                                                Text(verbatim: choice.displayName).lineLimit(1).truncationMode(.middle)
                                                Spacer()
                                                if current == choice { Image(systemName: "checkmark") }
                                            }.padding(8).contentShape(Rectangle())
                                        }.buttonStyle(.plain).help(choice.displayName)
                                    }
                                }
                            }
                            if current != nil { Button("清除选择") { select(nil) } }
                        }.padding(12).frame(width: 380, height: 290)
                    }
                Button("管理来源…", action: configure).buttonStyle(LumenButton(.secondary))
            }
            if let error { settingsNotice(error, kind: .error) }
        }.padding(.vertical, 10).onAppear(perform: reload)
    }

    private func reload() {
        do {
            current = try store.selectedModel(usage)
            choices = try store.modelSources().flatMap(\.choices)
            if let current, !choices.contains(current) { choices.insert(current, at: 0) }
        } catch { self.error = error.localizedDescription }
    }

    private func select(_ choice: ModelChoice?) {
        picking = false
        do {
            try store.selectModel(choice, for: usage)
            try changed()
            error = nil
            reload()
        } catch { self.error = error.localizedDescription }
    }
}
