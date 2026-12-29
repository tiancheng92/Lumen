import SwiftUI

struct WHOISView: LookupPage {
    unowned let panel: SearchPanel
    let command = Hit.whoisLookup
    @State private var flow = DomainLookup(WHOISService.lookup)
    @State private var clipboard = LookupClipboard()
    @State var input: String
    @State private var showRaw = false

    var body: some View {
        VStack(spacing: 0) {
            LookupHeader(panel: panel, command: command, input: $input,
                         prompt: "输入域名或公网 IP，如 apple.com 或 1.1.1.1", label: "域名或公网 IP",
                         refresh: "重新查询", loading: flow.loading, submit: submit, clear: {
                input = ""
                flow.submit("")
            }) {
                if let result = flow.result, result.isDomain {
                    Button("查证书") {
                        panel.present(TLSInspectorView(panel: panel, input: result.target.query))
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                    .help("检测 \(result.target.query) 的 HTTPS / TLS 证书")
                }
            }
            Divider()
            LookupResults(flow: flow, progress: "正在查询 WHOIS 注册记录…", retry: submit) { result in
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
            } empty: {
                LookupExamples(symbol: "doc.text.magnifyingglass", tint: LumenStyle.sky,
                               title: "域名与公网 IP WHOIS 速查",
                               subtitle: "查看注册商、注册与到期倒计时、EPP 状态、Name Servers、网段归属及原始 WHOIS 报文。",
                               presets: ["apple.com", "github.com", "1.1.1.1"]) { sample in
                    input = sample
                    submit()
                }
            }
            lookupFooter(footerMessage, clipboard: clipboard, summary: flow.result?.summary, title: "复制摘要") {
                if let result = flow.result, !result.rawText.isEmpty {
                    Button(showRaw ? "隐藏原文" : "原始报文") {
                        showRaw.toggle()
                    }
                    .buttonStyle(LumenButton(.secondary))
                }
            }
        }
        .font(.system(size: 13))
        .modifier(PageMotion(depth: 1, panel: panel))
        .onAppear {
            if flow.result == nil && flow.error.isEmpty { flow.submit(input) }
        }
        .onDisappear { flow.cancel() }
    }

    private var footerMessage: String {
        guard let result = flow.result else { return "直连权威 WHOIS 服务器（TCP 43），自动跟踪注册商跳转" }
        return "数据源：\(result.servers.joined(separator: " → ")) · \(result.latencyMs) ms"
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
                LookupCopyButton(clipboard: clipboard, value: result.target.query, label: "复制查询目标")
            }

            if !result.notFound {
                Divider().opacity(0.45)
                if result.isDomain {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)],
                              alignment: .leading, spacing: 12) {
                        LookupMetaCell(icon: "building.2", title: "注册商 (Registrar)",
                                       value: result.registrar.isEmpty ? "—" : result.registrar)
                        LookupMetaCell(icon: "person.text.rectangle", title: "注册组织 / 国家",
                                       value: orgCountryText(result))
                        LookupMetaCell(icon: "calendar", title: "注册时间",
                                       value: result.createdDisplay.isEmpty ? "—" : result.createdDisplay)
                        LookupMetaCell(icon: "hourglass", title: "到期时间",
                                       value: result.expiryDisplay.isEmpty ? "—" : result.expiryDisplay,
                                 tint: result.isExpired ? LumenStyle.coral
                                     : (result.daysRemaining ?? 999) <= 30 ? LumenStyle.amber : LumenStyle.ink)
                        if !result.updatedDisplay.isEmpty {
                            LookupMetaCell(icon: "clock.arrow.circlepath", title: "最近更新", value: result.updatedDisplay)
                        }
                        if !result.abuseEmail.isEmpty {
                            LookupMetaCell(icon: "envelope", title: "滥用举报邮箱", value: result.abuseEmail)
                        }
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)],
                              alignment: .leading, spacing: 12) {
                        LookupMetaCell(icon: "network", title: "网段范围",
                                       value: result.networkRange.isEmpty ? "—" : result.networkRange)
                        LookupMetaCell(icon: "point.3.connected.trianglepath.dotted", title: "CIDR",
                                       value: result.cidr.isEmpty ? "—" : result.cidr)
                        LookupMetaCell(icon: "building.2", title: "归属组织",
                                       value: orgCountryText(result))
                        LookupMetaCell(icon: "calendar", title: "分配 / 更新时间",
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
                Button("复制全部") { clipboard.copy(servers.joined(separator: "\n")) }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
            }
            LookupNameGrid(clipboard: clipboard, names: servers, minimum: 180)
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
                Button("复制原文") { clipboard.copy(raw) }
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
        flow.submit(input)
    }

    private func orgCountryText(_ result: WHOISResult) -> String {
        let parts = [result.registrantOrg, result.registrantCountry].filter { !$0.isEmpty }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}
