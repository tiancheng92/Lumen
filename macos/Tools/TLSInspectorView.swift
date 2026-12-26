import SwiftUI

struct TLSInspectorView: View {
    unowned let panel: SearchPanel
    @State private var flow = TLSInspectorFlow()
    @State var input: String
    @State private var showAllSANs = false
    @FocusState private var focused: Bool

    private static let presets = ["apple.com", "github.com", "cloudflare.com"]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                LumenBackButton(action: panel.back)
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Color(red: 0.08, green: 0.56, blue: 0.42).gradient,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
                Text("HTTPS 证书速查").font(.system(size: 17, weight: .semibold))
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(LumenStyle.secondary)
                    TextField("输入域名或地址，如 github.com 或 host:8443", text: $input)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5, design: .monospaced))
                        .focused($focused)
                        .onSubmit { submit() }
                        .accessibilityLabel("域名或主机地址")
                    if !input.isEmpty {
                        Button {
                            input = ""
                            flow.inspect("")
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
                if let host = flow.result?.target.host {
                    Button("查 WHOIS") {
                        panel.present(WHOISView(panel: panel, input: host))
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                    .help("查看 \(host) 的 WHOIS 注册信息")
                }
                Button { submit() } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(LumenButton(.icon))
                .keyboardShortcut("r", modifiers: .command)
                .disabled(flow.loading || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("重新检测")
                .help("重新检测  ⌘R")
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
                    Text("证书链共 \(result.chain.count) 级 · 握手 \(result.latencyMs) ms · 过期或自签证书同样可查看")
                        .foregroundStyle(LumenStyle.secondary)
                } else {
                    Text("基于 macOS 原生 Network 与 Security 框架直接握手检测")
                        .foregroundStyle(LumenStyle.secondary)
                }
                Spacer()
                Button { flow.copySummary() } label: {
                    HStack(spacing: 5) {
                        Text(flow.result != nil && flow.copied == flow.result?.summary ? "已复制" : "复制报告")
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
                flow.inspect(input)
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
                        Text("正在建立 TLS 握手并解析证书链…")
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
                    heroCard(result)
                    if let leaf = result.leaf, !leaf.allSANs.isEmpty {
                        sanCard(leaf)
                    }
                    chainCard(result)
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
                symbol: "lock.shield.fill",
                tint: LumenStyle.mint,
                title: "输入域名速查 HTTPS / TLS 证书",
                subtitle: "一键查看系统信任状态、到期倒计时、TLS 协议版本、SHA-256 指纹、SAN 域名与完整证书链。"
            )
            HStack(spacing: 8) {
                Text("试试：")
                    .font(.system(size: 12))
                    .foregroundStyle(LumenStyle.secondary)
                ForEach(Self.presets, id: \.self) { host in
                    Button(host) {
                        input = host
                        submit()
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func heroCard(_ result: TLSInspectionResult) -> some View {
        let tint = healthColor(result.health)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label(result.statusLabel, systemImage: healthSymbol(result.health))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 9).padding(.vertical, 3.5)
                    .background(tint.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(tint.opacity(0.30), lineWidth: 0.7))
                if !result.protocolVersion.isEmpty {
                    Text(result.protocolVersion)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(LumenStyle.sky)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(LumenStyle.sky.opacity(0.13), in: Capsule())
                }
                Text("\(result.latencyMs) ms")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(LumenStyle.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                Spacer(minLength: 0)
                if flow.loading {
                    ProgressView().controlSize(.small).scaleEffect(0.75)
                }
            }

            if let leaf = result.leaf {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: result.target.displayAddress)
                            .font(.system(size: 19, weight: .semibold, design: .monospaced))
                            .foregroundStyle(LumenStyle.ink)
                            .textSelection(.enabled)
                        Text("主体 CN：\(leaf.commonName)" + (leaf.organization.isEmpty ? "" : " · \(leaf.organization)"))
                            .font(.system(size: 13))
                            .foregroundStyle(LumenStyle.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    copyButton(value: leaf.sha256Fingerprint, label: "复制 SHA-256 指纹")
                }

                if let trustError = result.trustError, !trustError.isEmpty, !result.trusted {
                    LumenStatusBanner(message: trustError, kind: .warning)
                }

                Divider().opacity(0.45)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)],
                          alignment: .leading, spacing: 12) {
                    metaCell(icon: "checkmark.seal", title: "签发机构 (Issuer)",
                             value: leaf.issuerDisplay.isEmpty ? "—" : leaf.issuerDisplay)
                    metaCell(icon: "key.fill", title: "公钥与算法",
                             value: leaf.keyDescription.isEmpty ? "—" : leaf.keyDescription)
                    metaCell(icon: "calendar.badge.clock", title: "生效时间",
                             value: leaf.notBefore.map(TLSInspectionResult.formatDate) ?? "—")
                    metaCell(icon: "hourglass", title: "到期时间",
                             value: expiryText(leaf, at: result.inspectedAt),
                             tint: result.health == .healthy ? LumenStyle.ink : tint)
                }

                Divider().opacity(0.35)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Label("SHA-256 指纹", systemImage: "touchid")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(LumenStyle.secondary)
                        Spacer()
                        if !result.cipherSuite.isEmpty {
                            Text(verbatim: result.cipherSuite)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(LumenStyle.secondary)
                                .lineLimit(1)
                        }
                    }
                    Text(verbatim: leaf.sha256Fingerprint)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(LumenStyle.ink.opacity(0.88))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .lumenCard()
    }

    private func sanCard(_ leaf: TLSCertificateSummary) -> some View {
        let all = leaf.allSANs
        let limit = showAllSANs ? all.count : min(all.count, 16)
        let visible = Array(all.prefix(limit))
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("备用名称 (SAN · \(all.count))", systemImage: "list.bullet.rectangle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LumenStyle.secondary)
                Spacer()
                if all.count > 16 {
                    Button(showAllSANs ? "收起" : "展开全部 \(all.count) 项") {
                        showAllSANs.toggle()
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
                Button("复制全部") { flow.copy(all.joined(separator: "\n")) }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(visible, id: \.self) { name in
                    Button { flow.copy(name) } label: {
                        HStack(spacing: 5) {
                            Text(verbatim: name)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(LumenStyle.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            if flow.copied == name {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(LumenStyle.mint)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4.5)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(flow.copied == name ? LumenStyle.mint.opacity(0.5) : Color.primary.opacity(0.1), lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                    .help("点击复制 \(name)")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .lumenCard()
    }

    private func chainCard(_ result: TLSInspectionResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("证书链 (\(result.chain.count))", systemImage: "link")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(LumenStyle.secondary)
            ForEach(result.chain) { cert in
                let isSelfIssuedRoot = cert.index == result.chain.count - 1 && result.chain.count > 1
                    && !cert.issuerName.isEmpty
                    && cert.commonName == cert.issuerName
                    && cert.organization == cert.issuerOrganization
                let role = cert.index == 0 ? "站点证书" : isSelfIssuedRoot ? "根证书" : "中间证书"
                HStack(alignment: .top, spacing: 10) {
                    Text("\(cert.index + 1)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(cert.index == 0 ? LumenStyle.mint : LumenStyle.secondary)
                        .frame(width: 22, height: 22)
                        .background((cert.index == 0 ? LumenStyle.mint : Color.primary).opacity(0.12), in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(verbatim: cert.commonName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(LumenStyle.ink)
                                .textSelection(.enabled)
                            Text(role)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(LumenStyle.secondary)
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                        HStack(spacing: 10) {
                            if !cert.issuerName.isEmpty {
                                Text("签发者：\(cert.issuerName)")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(LumenStyle.secondary)
                            }
                            if !cert.keyDescription.isEmpty {
                                Text(cert.keyDescription)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(LumenStyle.secondary)
                            }
                            if let after = cert.notAfter {
                                Text("至 \(TLSInspectionResult.formatDate(after))")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(cert.isExpired(at: result.inspectedAt) ? LumenStyle.coral : LumenStyle.secondary)
                            }
                        }
                    }
                    Spacer(minLength: 4)
                }
                if cert.index < result.chain.count - 1 {
                    Divider().opacity(0.35)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .lumenCard()
    }

    private func submit() {
        showAllSANs = false
        flow.inspect(input)
    }

    private func expiryText(_ leaf: TLSCertificateSummary, at now: Date) -> String {
        guard let notAfter = leaf.notAfter else { return "—" }
        let formatted = TLSInspectionResult.formatDate(notAfter)
        guard let days = leaf.daysRemaining(from: now) else { return formatted }
        if days < 0 { return "\(formatted)（已过期 \(abs(days)) 天）" }
        return "\(formatted)（剩 \(days) 天）"
    }

    private func healthColor(_ health: TLSInspectionResult.Health) -> Color {
        switch health {
        case .healthy: LumenStyle.mint
        case .expiringSoon: LumenStyle.amber
        case .untrusted, .expired: LumenStyle.coral
        }
    }

    private func healthSymbol(_ health: TLSInspectionResult.Health) -> String {
        switch health {
        case .healthy: "checkmark.shield.fill"
        case .expiringSoon: "exclamationmark.shield.fill"
        case .untrusted, .expired: "xmark.shield.fill"
        }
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

extension TLSInspectorView: PanelPage {
    var pageTitle: String { "HTTPS 证书速查" }

    func show(restoring: NSView?, opening: Bool) {
        panel.displayTool(self, restoring: restoring)
        panel.restoreInputFocus()
    }
}
