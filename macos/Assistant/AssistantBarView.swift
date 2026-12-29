import SwiftUI

struct AssistantSourceBadge: View {
    let config: AssistantConfig

    var body: some View {
        if !config.modelName.isEmpty {
            let local = ModelClient.isLoopback(config.modelURL)
            let color = local ? LumenStyle.secondary : LumenStyle.amber
            Text(local ? "本机" : "远程")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(color.opacity(0.12), in: Capsule()).fixedSize()
                .accessibilityLabel(local ? "本机模型" : "远程模型")
                .help(URL(string: config.modelURL)?.host() ?? config.displayName)
        }
    }
}

struct AssistantBarView: View {
    let launcher: Launcher
    let interruptTitle: String
    private var engine: AssistantEngine { launcher.assistant }
    @State private var draft = ""
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let size = engine.state.panelSize
        VStack(spacing: 0) {
            if size.height > 54 {
                card.padding(.horizontal, 16).padding(.top, 16).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 8) {
                mark.help(engine.config.displayName)
                LumenSegments(selection: engine.mode, spacing: 1) { group in
                    ForEach(AssistantMode.allCases, id: \.self) { mode in
                        Button(mode.title) { engine.select(mode) }
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 38, height: 27)
                            .lumenSegment(selected: engine.mode == mode, in: group)
                    }
                }.disabled(!canSwitch)
                content.frame(maxWidth: .infinity, alignment: .leading)
                AssistantSourceBadge(config: engine.config)
                Button { engine.abort(reason: .closed) } label: {
                    Image(systemName: "stop.fill").foregroundStyle(LumenStyle.coral)
                        .frame(width: 28, height: 28).background(LumenStyle.coral.opacity(0.13), in: Circle())
                }.help("停止并关闭（\(interruptTitle)）").accessibilityLabel("停止并关闭").accessibilityHint(interruptTitle)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .frame(height: 54)
        }
        .font(.system(size: 13))
        .foregroundStyle(LumenStyle.ink)
        .frame(width: size.width, height: size.height)
        .lumenPanel(launcher.appearance)
    }

    private var canSwitch: Bool {
        switch engine.state {
        case .listening, .inputText, .showingAnswer, .failed: true
        default: false
        }
    }

    private var mark: some View {
        let busy = !canSwitch && engine.state != .idle
        let level: Float = if case .listening(_, _, let level) = engine.state { level } else { 0 }
        return Image(nsImage: LumenMark.template(size: 23)).foregroundStyle(LumenStyle.spectrum)
            .scaleEffect(reduceMotion ? 1 : 1 + CGFloat(level) * 0.15)
            .animation(reduceMotion ? nil : .linear(duration: 0.06), value: level)
            .rotationEffect(.degrees(busy && !reduceMotion ? 360 : 0))
            .animation(busy && !reduceMotion ? .linear(duration: 2).repeatForever(autoreverses: false) : nil, value: busy)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var content: some View {
        switch engine.state {
        case .inputText(_, let initial):
            HStack(spacing: 5) {
                TextField("输入指令，按回车提交", text: $draft)
                    .textFieldStyle(.plain).focused($focused)
                    .onSubmit { engine.submit(draft) }
                    .onAppear { draft = initial; focused = true }
                if #available(macOS 26, *), engine.config.voiceEnabled {
                    icon("mic.fill", "切换为语音") { engine.listen(using: AppleSpeechEngine()) }
                }
            }
        case .listening(_, let text, let level):
            HStack(spacing: 6) {
                HStack(spacing: 2) {
                    ForEach(0..<7, id: \.self) { i in
                        let scale = CGFloat([5, 12, 19, 24, 17, 11, 6][i])
                        Capsule().fill(LumenStyle.spectrum).frame(width: 3, height: 4 + scale * CGFloat(level))
                    }
                }.animation(reduceMotion ? nil : .linear(duration: 0.06), value: level).accessibilityHidden(true)
                Text(text.isEmpty ? "请说话…" : "收音中").lineLimit(1)
                Spacer(minLength: 1)
                icon("keyboard", "改用文字") { engine.input(text) }
                icon("checkmark.circle.fill", "结束收音并提交") { engine.finishSpeech() }
            }
        case .thinking(_, let step, let limit, let title), .acting(let step, let limit, let title),
             .verifying(let step, let limit, let title):
            VStack(spacing: 4) {
                HStack {
                    Text(verbatim: title).lineLimit(1)
                    Spacer()
                    Text("\(step)/\(limit)").font(.caption.monospacedDigit()).foregroundStyle(LumenStyle.secondary)
                }
                ProgressView(value: Double(step), total: Double(limit)).controlSize(.small)
            }
        case .streamingAnswer: Text("正在回答…").foregroundStyle(LumenStyle.secondary)
        case .showingAnswer, .failed:
            Button {
                if case .failed(_, .switchToTextInput(let draft)) = engine.state { engine.input(draft) }
                else { engine.input() }
            } label: { Label("继续输入", systemImage: "keyboard") }
        case .awaitingConfirmation: Text("等待确认").foregroundStyle(LumenStyle.secondary)
        case .pausedByUser: Text("控制已暂停")
        case .idle: EmptyView()
        }
    }

    @ViewBuilder private var card: some View {
        switch engine.state {
        case .listening(_, let text, _):
            Text(verbatim: text).font(.system(size: 15, weight: .medium))
                .lineLimit(2).truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        case .pausedByUser(_, _, let reason):
            VStack(alignment: .leading, spacing: 12) {
                LumenStatusBanner(message: reason)
                HStack {
                    Spacer()
                    Button("结束") { engine.abort(reason: .closed) }.buttonStyle(LumenButton(.secondary))
                    Button("继续") { engine.resume() }.buttonStyle(LumenButton(.primary))
                }
            }
        case .awaitingConfirmation(let pending):
            VStack(alignment: .leading, spacing: 8) {
                Label(pending.title, systemImage: "exclamationmark.shield.fill").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if let target = pending.targetApp { Text(verbatim: "目标应用 · " + target).bold() }
                        if !pending.detail.isEmpty { Text(verbatim: pending.detail).textSelection(.enabled) }
                        Text(verbatim: pending.riskReason).foregroundStyle(LumenStyle.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("取消（\(interruptTitle)）") { engine.abort(reason: .escape) }.buttonStyle(LumenButton(.secondary))
                    Button("确认执行 (↩)") { engine.confirm(pending) }.buttonStyle(LumenButton(.primary))
                }
            }.padding(12).background(LumenStyle.amber.opacity(0.08), in: LumenStyle.card)
                .overlay(LumenStyle.card.strokeBorder(LumenStyle.amber, lineWidth: 1))
        case .streamingAnswer(let mode, let text):
            VStack(alignment: .leading, spacing: 10) {
                Label(mode.title, systemImage: "sparkles").font(.headline)
                ScrollViewReader { reader in
                    ScrollView {
                        Text(verbatim: text).lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading).id("answer")
                    }
                    .onChange(of: text) { reader.scrollTo("answer", anchor: .bottom) }
                }
            }.padding(12).lumenCard()
        case .showingAnswer(let result):
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(result.mode.title, systemImage: "sparkles").font(.headline)
                    Text(verbatim: engine.config.displayName).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("复制") {
                        let board = NSPasteboard.general
                        board.clearContents()
                        board.setString([result.title, result.body].compactMap { $0 }.joined(separator: "\n"), forType: .string)
                    }.buttonStyle(LumenButton(.secondary))
                    icon("xmark", "关闭回答") { engine.abort(reason: .closed) }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: result.title).font(.system(size: 15, weight: .semibold))
                        if let body = result.body { Text(verbatim: body).lineSpacing(4) }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
            }.padding(12).lumenCard()
        case .failed(let message, let recovery):
            VStack(alignment: .leading, spacing: 8) {
                LumenStatusBanner(message: message)
                if case .switchToTextInput(let draft) = recovery {
                    if !draft.isEmpty { Text("已保留识别文字。点「继续输入」检查后再提交。").font(.caption) }
                } else if let recovery {
                    Button(recovery == .openAssistantSettings ? "桌面助手设置…" : "打开系统设置…") {
                        engine.abort(reason: .closed)
                        if case .openPrivacyPane(let pane) = recovery { AssistantSettingsLinks.open(pane) }
                        else { launcher.showSettings(.assistant) }
                    }.buttonStyle(LumenButton(.secondary))
                }
            }
        default: EmptyView()
        }
    }

    private func icon(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 26, height: 28) }
            .buttonStyle(LumenButton(.icon)).help(label).accessibilityLabel(label)
    }
}
