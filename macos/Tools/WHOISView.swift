import SwiftUI

struct WHOISView: View {
    unowned let panel: SearchPanel
    @State private var flow = WHOISFlow()
    @State var input: String
    @State private var showRaw = false
    @FocusState private var focused: Bool

    private static let presets = ["apple.com", "github.com", "1.1.1.1"]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                LumenBackButton(action: panel.back)
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Color(red: 0.16, green: 0.44, blue: 0.78).gradient,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
                Text("WHOIS 查询").font(.system(size: 17, weight: .semibold))
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(LumenStyle.secondary)
                    TextField("输入域名或公网 IP，如 apple.com 或 1.1.1.1", text: $input)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5, design: .monospaced))
                        .focused($focused)
                        .onSubmit { submit() }
                        .accessibilityLabel("域名或公网 IP")
                    if !input.isEmpty {
                        Button {
                            input = ""
                            flow.lookup("")
                            focused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(LumenStyle.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空输入")
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .lumenField(focused: focused)
                .frame(maxWidth: .infinity)
                if let result = flow.result, result.isDomain {
                    Button("查证书") {
                        panel.present(TLSInspectorView(panel: panel, input: result.target.query))
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                    .help("检测 \(result.target.query) 的 HTTPS / TLS 证书")
                }
                Button { submit() } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(LumenButton(.icon))
                .keyboardShortcut("r", modifiers: .command)
                .disabled(flow.loading || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("重新查询")
                .help("重新查询  ⌘R")
            }
            .buttonStyle(.plain)
            .lumenPageHeader()
            Divider()
            content
            HStack {
                if !flow.copied.isEmpty {
                    Label("已复制到剪贴板", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(LumenStyle.mint)
                } else if let result = flow.result {
                    Text("数据源：\(result.servers.joined(separator: " → ")) · \(result.latencyMs) ms")
                        .foregroundStyle(LumenStyle.secondary)
                } else {
                    Text("直连权威 WHOIS 服务器（TCP 43），自动跟踪注册商跳转")
                        .foregroundStyle(LumenStyle.secondary)
                }
                Spacer()
                if let result = flow.result, !result.rawText.isEmpty {
                    Button(showRaw ? "隐藏原文" : "原始报文") {
                        showRaw.toggle()
                    }
                    .buttonStyle(LumenButton(.secondary))
                }
                Button { flow.copySummary() } label: {
                    HStack(spacing: 5) {
                        Text(flow.result != nil && flow.copied == flow.result?.summary ? "已复制" : "复制摘要")
                        Text("⌘").lumenKey()
                        Text("↵").lumenKey()
                    }
                }
                .buttonStyle(LumenButton(.primary))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(flow.result == nil)
            }
            .lumenFooter()
        }
        .font(.system(size: 13))
        .modifier(PageMotion(depth: 1, panel: panel))
        .onAppear {
            if flow.result == nil && flow.error.isEmpty,
               !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                flow.lookup(input)
            }
            focused = true
        }
        .onDisappear {
            flow.cancel()
        }
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: 12) {
                if flow.loading && flow.result == nil {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在查询 WHOIS 注册记录…")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(LumenStyle.secondary)
                        Spacer()
                    }
                    .padding(18)
                    .lumenCard()
                } else if !flow.error.isEmpty && flow.result == nil {
                    VStack(alignment: .leading, spacing: 12) {
                        LumenStatusBanner(message: flow.error, kind: .error)
                        HStack {
                            Spacer()
                            Button("重试") { submit() }
                                .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        }
                    }
                    .padding(16)
                    .lumenCard()
                } else if let result = flow.result {
                    if !flow.error.isEmpty {
                        LumenStatusBanner(message: flow.error, kind: .warning)
                    }
                    if let note = result.referralNote {
                        LumenStatusBanner(message: note, kind: .info)
                    }
                    heroCard(result)
                    if !result.statuses.isEmpty {
                        statusesCard(result.statuses, isDomain: result.isDomain)
                    }
                    if !result.nameServers.isEmpty {
                        nameServersCard(result.nameServers)
                    }
                    if showRaw && !result.rawText.isEmpty {
                        rawCard(result.rawText)
                    }
                } else {
                    emptyView
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyView: some View {
        VStack(spacing: 16) {
            LumenEmptyState(
                symbol: "doc.text.magnifyingglass",
                tint: LumenStyle.sky,
                title: "域名与公网 IP WHOIS 速查",
                subtitle: "查看注册商、注册与到期倒计时、EPP 状态、Name Servers、网段归属及原始 WHOIS 报文。"
            )
            HStack(spacing: 8) {
                Text("试试：")
                    .font(.system(size: 12))
                    .foregroundStyle(LumenStyle.secondary)
                ForEach(Self.presets, id: \.self) { sample in
                    Button(sample) {
                        input = sample
                        submit()
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func heroCard(_ result: WHOISResult) -> some View {
        let tint: Color = result.notFound ? LumenStyle.sky
            : !result.hasStructuredRecord ? LumenStyle.amber
            : result.isExpired ? LumenStyle.coral
            : (result.daysRemaining ?? 999) <= 30 ? LumenStyle.amber
            : LumenStyle.mint

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(result.statusBadge)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 9).padding(.vertical, 3.5)
                    .background(tint.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 0.7))
                Text(result.isDomain ? "域名" : "公网 IP")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(LumenStyle.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2.5)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                if !result.dnssec.isEmpty {
                    Text("DNSSEC · \(result.dnssec)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(LumenStyle.secondary)
                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                Spacer(minLength: 0)
                if flow.loading {
                    ProgressView().controlSize(.small).scaleEffect(0.75)
                }
            }

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: result.displayTitle)
                        .font(.system(size: 19, weight: .semibold, design: .monospaced))
                        .foregroundStyle(LumenStyle.ink)
                        .textSelection(.enabled)
                    if !result.registrar.isEmpty {
                        Text(verbatim: result.registrar)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(LumenStyle.secondary)
                            .textSelection(.enabled)
                    } else if !result.description.isEmpty {
                        Text(verbatim: result.description)
                            .font(.system(size: 13))
                            .foregroundStyle(LumenStyle.secondary)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 8)
                copyButton(value: result.target.query, label: "复制查询目标")
            }

            if !result.notFound {
                Divider().opacity(0.45)
                if result.isDomain {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)],
                              alignment: .leading, spacing: 12) {
                        metaCell(icon: "building.2", title: "注册商 (Registrar)",
                                 value: result.registrar.isEmpty ? "—" : result.registrar)
                        metaCell(icon: "person.text.rectangle", title: "注册组织 / 国家",
                                 value: orgCountryText(result))
                        metaCell(icon: "calendar", title: "注册时间",
                                 value: result.createdDisplay.isEmpty ? "—" : result.createdDisplay)
                        metaCell(icon: "hourglass", title: "到期时间",
                                 value: result.expiryDisplay.isEmpty ? "—" : result.expiryDisplay,
                                 tint: result.isExpired ? LumenStyle.coral
                                     : (result.daysRemaining ?? 999) <= 30 ? LumenStyle.amber : LumenStyle.ink)
                        if !result.updatedDisplay.isEmpty {
                            metaCell(icon: "clock.arrow.circlepath", title: "最近更新", value: result.updatedDisplay)
                        }
                        if !result.abuseEmail.isEmpty {
                            metaCell(icon: "envelope", title: "滥用举报邮箱", value: result.abuseEmail)
                        }
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)],
                              alignment: .leading, spacing: 12) {
                        metaCell(icon: "network", title: "网段范围",
                                 value: result.networkRange.isEmpty ? "—" : result.networkRange)
                        metaCell(icon: "point.3.connected.trianglepath.dotted", title: "CIDR",
                                 value: result.cidr.isEmpty ? "—" : result.cidr)
                        metaCell(icon: "building.2", title: "归属组织",
                                 value: orgCountryText(result))
                        metaCell(icon: "calendar", title: "分配 / 更新时间",
                                 value: [result.createdDisplay, result.updatedDisplay]
                                     .filter { !$0.isEmpty }.joined(separator: " · ").ifEmpty("—"))
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .lumenCard()
    }

    private func statusesCard(_ statuses: [String], isDomain: Bool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("\(isDomain ? "域名状态" : "网段状态") (\(statuses.count))", systemImage: "checkmark.seal")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(LumenStyle.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(statuses, id: \.self) { status in
                    Text(verbatim: status)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(LumenStyle.ink.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .lumenCard()
    }

    private func nameServersCard(_ servers: [String]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("域名服务器 (Name Servers · \(servers.count))", systemImage: "server.rack")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LumenStyle.secondary)
                Spacer()
                Button("复制全部") { flow.copy(servers.joined(separator: "\n")) }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(servers, id: \.self) { ns in
                    Button { flow.copy(ns) } label: {
                        HStack(spacing: 5) {
                            Text(verbatim: ns)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(LumenStyle.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            if flow.copied == ns {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(LumenStyle.mint)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4.5)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(flow.copied == ns ? LumenStyle.mint.opacity(0.5) : Color.primary.opacity(0.1), lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                    .help("点击复制 \(ns)")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .lumenCard()
    }

    private func rawCard(_ raw: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("原始 WHOIS 报文", systemImage: "doc.plaintext")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LumenStyle.secondary)
                Spacer()
                Button("复制原文") { flow.copy(raw) }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
            }
            Text(verbatim: raw)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(LumenStyle.ink.opacity(0.88))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .lumenCard()
    }

    private func submit() {
        showRaw = false
        flow.lookup(input)
    }

    private func orgCountryText(_ result: WHOISResult) -> String {
        let parts = [result.registrantOrg, result.registrantCountry].filter { !$0.isEmpty }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private func metaCell(icon: String, title: String, value: String, tint: Color = LumenStyle.ink) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: icon)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(LumenStyle.secondary)
            Text(verbatim: value)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(tint)
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copyButton(value: String, label: String) -> some View {
        let isCopied = flow.copied == value
        return Button { flow.copy(value) } label: {
            Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isCopied ? LumenStyle.mint : LumenStyle.ink)
                .frame(width: 30, height: 30)
        }
        .buttonStyle(LumenButton(.icon))
        .accessibilityLabel(label)
        .help(isCopied ? "已复制" : label)
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}

extension WHOISView: PanelPage {
    var pageTitle: String { "WHOIS 查询" }

    func show(restoring: NSView?, opening: Bool) {
        panel.displayTool(self, restoring: restoring)
        panel.restoreInputFocus()
    }
}
