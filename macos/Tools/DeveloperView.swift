import SwiftUI

struct DeveloperView: View {
    unowned let panel: SearchPanel
    let tool: DeveloperTool
    @State var input: String
    @State private var mode = DeveloperTool.Mode.auto
    @State private var result: DeveloperTool.Output?
    @State private var error = ""
    @State private var copied = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                LumenBackButton(action: panel.back)
                Image(systemName: tool.icon)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(LumenStyle.primary.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
                Text(tool.hit.title).font(.system(size: 17, weight: .semibold))
                Spacer()
                if tool == .timestamp {
                    Button("当前时间") {
                        input = "now"
                        result = try? tool.convert("now", mode: .auto)
                        copied = ""
                        focused = true
                    }.buttonStyle(LumenButton(.secondary))
                } else if tool == .jwt {
                    HStack(spacing: 8) {
                        Button("从剪贴板粘贴") {
                            if let value = NSPasteboard.general.string(forType: .string) {
                                input = value
                            }
                        }.buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        if !input.isEmpty {
                            Button("清空") { input = "" }
                                .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        }
                    }
                } else {
                    LumenSegments(selection: selection, spacing: 6) { modes in
                        ForEach(options, id: \.self) { option in
                            Button { mode = option } label: {
                                Text(option.rawValue).lumenSegment(selected: option == selection, in: modes)
                            }.focusable(false)
                        }
                    }
                }
            }
            .buttonStyle(.plain).lumenPageHeader()
            Divider()
            if tool == .timestamp { timestamps }
            else if tool == .jwt { jwtView }
            else if tool == .cron { cronView }
            else { editor }
            HStack {
                if !error.isEmpty {
                    Text(error).foregroundStyle(LumenStyle.coral).lineLimit(2).help(error)
                } else if tool == .jwt {
                    Label(result == nil ? "仅本机解码，不验证签名也不上传令牌" : "\(result!.title) · 仅本机解码",
                          systemImage: result == nil ? "lock.shield" : "checkmark.circle")
                        .foregroundStyle(LumenStyle.secondary)
                } else {
                    Label(result?.title ?? tool.help, systemImage: result == nil ? "info.circle" : "checkmark.circle")
                        .foregroundStyle(LumenStyle.secondary)
                }
                Spacer()
                Button {
                    if let result { copy(result.text) }
                } label: {
                    HStack(spacing: 5) {
                        Text(!copied.isEmpty && copied == result?.text ? "已复制"
                            : tool == .jwt ? (result?.jwt?.isEncrypted == true ? "复制 Header" : "复制 Payload")
                            : "复制结果")
                        Text("⌘").lumenKey()
                        Text("↵").lumenKey()
                    }
                }
                .buttonStyle(LumenButton(.primary)).keyboardShortcut(.return, modifiers: .command)
                .disabled(result == nil)
            }.lumenFooter()
        }
        .font(.system(size: 13))
        .modifier(PageMotion(depth: 1, panel: panel))
        .onAppear { focused = tool == .timestamp || tool == .cron }
        .task(id: [input, mode.rawValue]) {
            result = nil
            copied = ""
            error = ""
            guard !input.isEmpty || tool == .timestamp else { return }
            do {
                if input.utf8.count > 4096 { try await Task.sleep(for: .milliseconds(100)) }
                let output = try await Task.detached(priority: .userInitiated) { [input, tool, selection] in
                    try tool.convert(input, mode: selection)
                }.value
                if !Task.isCancelled { result = output }
            } catch let failure {
                if !Task.isCancelled { error = failure.localizedDescription }
            }
        }
    }

    private var options: [DeveloperTool.Mode] {
        switch tool {
        case .json: [.pretty, .compact]
        case .cron: [.beijing, .utc]
        default: [.auto, .encode, .decode]
        }
    }

    private var selection: DeveloperTool.Mode {
        if tool == .json && mode == .auto { return .pretty }
        if tool == .cron && mode != .beijing && mode != .utc { return .beijing }
        return mode
    }

    private var timestamps: some View {
        VStack(spacing: 12) {
            TextField("输入秒、毫秒、now 或北京时间，如 2025-01-01 08:00:00", text: $input)
                .textFieldStyle(.plain).focused($focused)
                .font(.system(size: 16, design: .monospaced)).padding(14).lumenCard()
                .accessibilityLabel("时间戳或北京时间")
            ForEach(result?.times ?? [], id: \.label) { row in
                HStack(spacing: 14) {
                    Text(row.label).foregroundStyle(LumenStyle.secondary).frame(width: 104, alignment: .leading)
                    Text(verbatim: row.value).font(.system(size: 16, design: .monospaced)).textSelection(.enabled)
                    Spacer()
                    Button { copy(row.value) } label: {
                        Image(systemName: copied == row.value ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(copied == row.value ? LumenStyle.mint : LumenStyle.ink)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(LumenButton(.icon))
                    .accessibilityLabel("复制" + row.label).help("复制" + row.label)
                }.padding(.horizontal, 14).frame(height: 48).lumenCard()
            }
            Spacer(minLength: 0)
        }.padding(22)
    }

    private var jwtView: some View {
        let hasClaims = result?.jwt?.claims.isEmpty == false
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("JWT 令牌").font(.system(size: 12, weight: .semibold)).foregroundStyle(LumenStyle.secondary)
                PlainTextInput(text: $input, json: false)
                    .overlay(alignment: .topLeading) {
                        if input.isEmpty {
                            Text("粘贴 JWT（支持 Bearer 前缀）")
                                .foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false)
                        }
                    }
                    .frame(minHeight: 112, maxHeight: hasClaims ? 112 : .infinity)
                    .padding(8)
                    .lumenField(focused: !input.isEmpty)
                if let jwt = result?.jwt {
                    let card = VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            let statusTint = jwtStatusColor(jwt.status)
                            Text(jwt.status.label)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(statusTint)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(statusTint.opacity(0.14), in: Capsule())
                                .overlay(Capsule().strokeBorder(statusTint.opacity(0.28), lineWidth: 0.6))
                            Text(jwt.algorithm)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(LumenStyle.ink)
                                .padding(.horizontal, 7).padding(.vertical, 2.5)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            if let kid = jwt.keyID, !kid.isEmpty {
                                Text("kid: \(kid)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(LumenStyle.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                        Text(jwt.status.detail)
                            .font(.system(size: 11.5))
                            .foregroundStyle(LumenStyle.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !jwt.claims.isEmpty {
                            Divider().opacity(0.45)
                            ForEach(jwt.claims) { claim in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(claim.label)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(LumenStyle.secondary)
                                    Text(verbatim: claim.value)
                                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                                        .foregroundStyle(LumenStyle.ink)
                                        .textSelection(.enabled)
                                    if let detail = claim.detail {
                                        Text(detail)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(jwtClaimColor(claim.tone))
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(11)
                    .lumenCard()
                    if hasClaims {
                        ScrollView { card }.frame(maxHeight: .infinity)
                    } else {
                        card
                    }
                } else if !error.isEmpty {
                    LumenStatusBanner(message: error, kind: .error)
                }
            }
            .frame(width: 278)
            .padding(14)
            Divider()
            ScrollView {
                if let jwt = result?.jwt {
                    VStack(alignment: .leading, spacing: 12) {
                        jwtSection(title: "Header", badge: jwt.type, json: jwt.headerJSON)
                        if let payload = jwt.payloadJSON {
                            jwtSection(title: "Payload", badge: "JSON", json: payload)
                        } else {
                            LumenStatusBanner(message: "JWE 载荷已加密，无法在无密钥情况下解码。", kind: .warning)
                        }
                        if !jwt.isEncrypted {
                            HStack(spacing: 8) {
                                Image(systemName: "signature").foregroundStyle(LumenStyle.secondary)
                                Text(jwt.signatureBytes > 0
                                     ? "签名段：\(jwt.signatureBytes) 字节（\(jwt.algorithm)）· 未校验密钥"
                                     : "签名段为空")
                                    .font(.system(size: 12))
                                    .foregroundStyle(LumenStyle.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .lumenCard()
                        }
                    }
                    .padding(14)
                } else {
                    LumenEmptyState(
                        symbol: "key.fill",
                        tint: LumenStyle.accent,
                        title: input.isEmpty ? "粘贴 JWT 自动解码" : "等待有效 JWT",
                        subtitle: "支持标准 3 段 JWS、5 段 JWE 及 Bearer 前缀；解析完全在本机完成。"
                    )
                    .frame(maxWidth: .infinity, minHeight: 310)
                }
            }
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(0.02))
        }
    }

    private func jwtSection(title: String, badge: String, json: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(LumenStyle.ink)
                Text(badge)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(LumenStyle.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                Spacer()
                Button { copy(json) } label: {
                    Image(systemName: copied == json ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(copied == json ? LumenStyle.mint : LumenStyle.ink)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(LumenButton(.icon)).controlSize(.small)
                .accessibilityLabel("复制 \(title)").help("复制 \(title)")
            }
            CodeFragment(text: json, language: "JSON")
                .font(.system(size: 12.5, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .lumenCard()
    }

    private func jwtStatusColor(_ status: JWTDecoded.Status) -> Color {
        switch status {
        case .valid: LumenStyle.mint
        case .expired: LumenStyle.coral
        case .notBefore, .invalidDate, .unsecured, .encrypted: LumenStyle.amber
        case .noExpiry: LumenStyle.accent
        }
    }

    private func jwtClaimColor(_ tone: JWTClaim.Tone) -> Color {
        switch tone {
        case .good: LumenStyle.mint
        case .danger: LumenStyle.coral
        case .warning: LumenStyle.amber
        case .normal: LumenStyle.secondary
        }
    }

    private var cronView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("输入 5 段（分 时 日 月 周）或 6 段（含秒）Cron，如 */15 9-18 * * 1-5", text: $input)
                            .textFieldStyle(.plain)
                            .focused($focused)
                            .font(.system(size: 16, weight: .medium, design: .monospaced))
                            .accessibilityLabel("Cron 表达式")
                        if !input.isEmpty {
                            Button { input = ""; focused = true } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(LumenStyle.secondary)
                            }
                            .buttonStyle(.plain).accessibilityLabel("清空")
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .lumenField(focused: focused)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(CronExpression.presets, id: \.expression) { preset in
                                let active = input.trimmingCharacters(in: .whitespacesAndNewlines) == preset.expression
                                Button {
                                    input = preset.expression
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(preset.label).font(.system(size: 11.5, weight: .medium))
                                        Text(preset.expression).font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(active ? LumenStyle.accent : LumenStyle.secondary)
                                    }
                                    .padding(.horizontal, 9).padding(.vertical, 4.5)
                                    .background(active ? LumenStyle.selection : Color.primary.opacity(0.06), in: LumenStyle.control)
                                    .overlay(LumenStyle.control.strokeBorder(
                                        active ? LumenStyle.accent.opacity(0.55) : Color.primary.opacity(0.11),
                                        lineWidth: 0.7
                                    ))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if let cron = result?.cron {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text(cron.hasSeconds ? "6 段（含秒）" : "5 段标准")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(LumenStyle.sky)
                                .padding(.horizontal, 8).padding(.vertical, 2.5)
                                .background(LumenStyle.sky.opacity(0.14), in: Capsule())
                            Text(cron.timezoneLabel)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(LumenStyle.secondary)
                                .padding(.horizontal, 7).padding(.vertical, 2.5)
                                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            Spacer()
                            Text(verbatim: cron.normalized)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(LumenStyle.secondary)
                                .textSelection(.enabled)
                        }
                        Text(verbatim: cron.summary)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(LumenStyle.ink)
                            .textSelection(.enabled)
                        Divider().opacity(0.4)
                        HStack(spacing: 8) {
                            ForEach(cron.fields) { field in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 4) {
                                        Text(field.name)
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(LumenStyle.secondary)
                                        Spacer(minLength: 0)
                                        Text(verbatim: field.token)
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(LumenStyle.accent)
                                    }
                                    Text(verbatim: field.meaning)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(LumenStyle.ink)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 9).padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.primary.opacity(0.055), in: LumenStyle.control)
                                .overlay(LumenStyle.control.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6))
                            }
                        }
                    }
                    .padding(14)
                    .lumenCard()

                    if let warning = cron.warning {
                        LumenStatusBanner(message: warning, kind: .warning)
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text("未来 5 次触发时间（\(cron.timezoneLabel)）")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(LumenStyle.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 14).padding(.top, 11).padding(.bottom, 7)
                            ForEach(cron.nextRuns) { run in
                                Divider().opacity(0.35)
                                HStack(spacing: 12) {
                                    Text("#\(run.index)")
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(LumenStyle.accent)
                                        .frame(width: 22, alignment: .leading)
                                    Text(verbatim: run.formatted)
                                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                                        .foregroundStyle(LumenStyle.ink)
                                        .textSelection(.enabled)
                                    Text(run.weekday)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(LumenStyle.secondary)
                                    Spacer()
                                    Text(run.relative)
                                        .font(.system(size: 12))
                                        .foregroundStyle(LumenStyle.secondary)
                                        .monospacedDigit()
                                    Button { copy(run.formatted) } label: {
                                        Image(systemName: copied == run.formatted ? "checkmark" : "doc.on.doc")
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(copied == run.formatted ? LumenStyle.mint : LumenStyle.ink)
                                            .frame(width: 26, height: 26)
                                    }
                                    .buttonStyle(LumenButton(.icon)).controlSize(.small)
                                    .accessibilityLabel("复制触发时间").help("复制触发时间")
                                }
                                .padding(.horizontal, 14).frame(height: 36)
                            }
                        }
                        .lumenCard()
                    }
                } else if !error.isEmpty {
                    LumenStatusBanner(message: error, kind: .error)
                } else {
                    LumenEmptyState(
                        symbol: "timer",
                        tint: LumenStyle.accent,
                        title: "输入 Cron 表达式或选择上方示例",
                        subtitle: "支持标准 5 段、带秒 6 段、英文月份/星期缩写（MON-FRI）及 @daily 等快捷宏。"
                    )
                    .frame(maxWidth: .infinity, minHeight: 220)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
    }

    private var editor: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("输入").foregroundStyle(LumenStyle.secondary)
                    Spacer()
                    Button("清空") { input = "" }
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        .disabled(input.isEmpty)
                }.padding(.horizontal, 5)
                PlainTextInput(text: $input, json: tool == .json)
                    .overlay(alignment: .topLeading) {
                        if input.isEmpty {
                            Text(tool == .json ? "输入或粘贴 JSON" : "输入或粘贴文本、Base64")
                                .foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false)
                        }
                    }
            }.frame(maxWidth: .infinity).padding(16)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text("结果").foregroundStyle(LumenStyle.secondary)
                Group {
                    if let lines = result?.json {
                        ScrollView { JSONPreview(lines: lines) }
                    } else if let result, let language = result.language {
                        ScrollableCode(text: result.text, language: language, wrap: true)
                    } else {
                        ScrollView {
                            if let result {
                                Text(verbatim: result.text).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Text(error.isEmpty ? "输入后自动转换" : "请检查输入")
                                    .foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }.font(.system(size: 14, design: .monospaced))
            }.frame(maxWidth: .infinity).padding(16).background(Color.primary.opacity(0.02))
        }
    }

    private func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        let success = board.setString(text, forType: .string)
        copied = success ? text : ""
        error = success ? "" : "复制失败，请重试"
    }
}

private struct PlainTextInput: NSViewRepresentable {
    @Binding var text: String
    let json: Bool
    @Environment(\.colorScheme) private var scheme

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let text: Binding<String>
        let painter = CodePainter()
        init(_ text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            text.wrappedValue = editor.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let editor = scroll.documentView as! NSTextView
        scroll.drawsBackground = false
        editor.drawsBackground = false
        editor.isRichText = false
        editor.allowsUndo = true
        editor.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.setAccessibilityLabel("输入")
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView, !editor.hasMarkedText() else { return }
        if !editor.string.utf8.elementsEqual(text.utf8) {
            editor.string = text
            editor.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        }
        if json { context.coordinator.painter.update(editor, language: "JSON", dark: scheme == .dark) }
    }
}

private struct JSONPreview: View {
    let lines: JSONLines
    @State private var folded = Set<Int>()

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 3) {
            ForEach(lines.visible(folded), id: \.self) { index in
                let line = lines.text[index]
                let hidden = folded.contains(index)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if let end = lines.end[index] {
                        Button {
                            if hidden { folded.remove(index) } else { folded.insert(index) }
                        } label: {
                            Image(systemName: hidden ? "chevron.right" : "chevron.down")
                                .font(.system(size: 10, weight: .medium)).frame(width: 14)
                        }
                        .buttonStyle(.plain).accessibilityLabel(hidden ? "展开" : "折叠")
                        CodeFragment(text: String(line) + (hidden ? " … " + lines.text[end].trimmingCharacters(in: .whitespaces) : ""), language: "JSON")
                            .textSelection(.enabled)
                    } else {
                        CodeFragment(text: String(line), language: "JSON").textSelection(.enabled).padding(.leading, 18)
                    }
                }
            }
        }
    }
}

extension DeveloperView: PanelPage {
    var pageTitle: String { tool.hit.title }

    func show(restoring: NSView?, opening: Bool) {
        panel.displayTool(self, restoring: restoring)
        panel.restoreInputFocus()
    }
}
