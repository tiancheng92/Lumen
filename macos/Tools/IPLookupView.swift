import SwiftUI

struct IPLookupBody: View {
    let flow: IPLookupFlow
    var onUseEgress: (() -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                localCard
                geoCard
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var localCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "wifi")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(LumenStyle.mint)
                    .frame(width: 28, height: 28)
                    .background(LumenStyle.mint.opacity(0.16), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("本机内网 IP")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(LumenStyle.secondary)
                        if let primary = flow.primaryLocalIP {
                            Text(primary.label)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(LumenStyle.mint)
                                .padding(.horizontal, 7).padding(.vertical, 1.5)
                                .background(LumenStyle.mint.opacity(0.13), in: Capsule())
                        }
                    }
                    if let primary = flow.primaryLocalIP {
                        Text(verbatim: primary.address)
                            .font(.system(size: 17, weight: .semibold, design: .monospaced))
                            .foregroundStyle(LumenStyle.ink)
                            .textSelection(.enabled)
                    } else {
                        Text("未检测到活跃局域网接口")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(LumenStyle.secondary)
                    }
                }
                Spacer(minLength: 8)
                if let primary = flow.primaryLocalIP {
                    LookupCopyButton(clipboard: flow.clipboard, value: primary.address, label: "复制本机内网 IP")
                }
            }
            let secondary = Array(flow.localAddresses.dropFirst().prefix(4))
            if !secondary.isEmpty {
                Divider().opacity(0.45)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(secondary) { item in
                            LocalInterfaceChip(item: item, copied: flow.copied == item.address) {
                                flow.clipboard.copy(item.address)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .lumenCard()
    }

    private var geoCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !flow.validationHint.isEmpty {
                LumenStatusBanner(message: flow.validationHint, kind: .warning)
                if let onUseEgress {
                    HStack {
                        Spacer()
                        Button("查询本机出口 IP", action: onUseEgress)
                            .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                    }
                }
            } else if flow.waitingForCompleteInput {
                HStack(spacing: 10) {
                    Image(systemName: "network")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(LumenStyle.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("继续输入完整的 IPv4 或 IPv6 地址")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(LumenStyle.ink)
                        Text("输入完整地址后将自动查询地域与运营商，清空则查询本机出口 IP。")
                            .font(.system(size: 12))
                            .foregroundStyle(LumenStyle.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 18)
            } else if flow.loading && flow.info == nil {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在查询 IP 地域信息…")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(LumenStyle.secondary)
                    Spacer()
                }
                .padding(.vertical, 26)
            } else if !flow.error.isEmpty && flow.info == nil {
                VStack(alignment: .leading, spacing: 12) {
                    LumenStatusBanner(message: flow.error, kind: .error)
                    HStack {
                        Spacer()
                        Button("重新查询") { flow.refresh() }
                            .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                    }
                }
                .padding(.vertical, 6)
            } else if let info = flow.info {
                geoDetails(info)
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("准备查询本机出口 IP…")
                        .font(.system(size: 13))
                        .foregroundStyle(LumenStyle.secondary)
                    Spacer()
                }
                .padding(.vertical, 22)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .lumenCard()
    }

    @ViewBuilder
    private func geoDetails(_ info: IPGeoInfo) -> some View {
        let badgeTint: Color = info.specialRange != nil ? LumenStyle.amber
            : info.isEgress ? LumenStyle.sky : LumenStyle.accent
        let badgeText = info.specialRange != nil ? "本地保留地址"
            : info.isEgress ? "本机出口 IP" : "指定 IP 查询"

        HStack(spacing: 8) {
            Text(badgeText)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(badgeTint)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(badgeTint.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(badgeTint.opacity(0.28), lineWidth: 0.6))
            Text(info.isIPv6 ? "IPv6" : "IPv4")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(LumenStyle.secondary)
                .padding(.horizontal, 7).padding(.vertical, 2.5)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            ForEach(info.tags, id: \.self) { tag in
                Text(tag)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(LumenStyle.amber)
                    .padding(.horizontal, 7).padding(.vertical, 2.5)
                    .background(LumenStyle.amber.opacity(0.13), in: Capsule())
            }
            Spacer(minLength: 0)
            if flow.loading {
                ProgressView().controlSize(.small).scaleEffect(0.75)
            }
            Text("数据源 · \(info.source)")
                .font(.system(size: 11.5))
                .foregroundStyle(LumenStyle.secondary)
            Button { flow.refresh() } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(LumenButton(.icon)).controlSize(.small)
            .disabled(flow.loading)
            .accessibilityLabel("刷新 IP 查询")
            .help("刷新 IP 地域信息")
        }

        if !flow.error.isEmpty {
            LumenStatusBanner(message: flow.error, kind: .warning)
        }

        HStack(alignment: .center, spacing: 10) {
            if !info.flagEmoji.isEmpty {
                Text(info.flagEmoji).font(.system(size: 26)).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: info.ip)
                    .font(.system(size: info.isIPv6 ? 17 : 21, weight: .semibold, design: .monospaced))
                    .foregroundStyle(LumenStyle.ink)
                    .textSelection(.enabled)
                Text(verbatim: info.locationText)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(LumenStyle.secondary)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            LookupCopyButton(clipboard: flow.clipboard, value: info.ip, label: "复制 IP 地址")
        }
        .padding(.vertical, 2)

        Divider().opacity(0.45)

        if let special = info.specialRange {
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(LumenStyle.amber)
                Text(special.detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(LumenStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)
        } else {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)],
                      alignment: .leading, spacing: 12) {
                LookupMetaCell(icon: "globe", title: "国家 / 地区", value: info.countryDisplay)
                LookupMetaCell(icon: "mappin.and.ellipse", title: "省市 / 位置", value: info.regionCityText)
                LookupMetaCell(icon: "antenna.radiowaves.left.and.right", title: "运营商 / ISP", value: info.ispDisplay)
                LookupMetaCell(icon: "building.2", title: "ASN / 组织", value: info.asnDisplay)
            }
            if info.timezoneDisplay != nil || info.coordinatesDisplay != nil {
                Divider().opacity(0.35)
                HStack(spacing: 18) {
                    if let tz = info.timezoneDisplay {
                        Label(tz, systemImage: "clock")
                            .font(.system(size: 12))
                            .foregroundStyle(LumenStyle.secondary)
                            .textSelection(.enabled)
                    }
                    if let coords = info.coordinatesDisplay {
                        Label(coords, systemImage: "location")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(LumenStyle.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

private struct LocalInterfaceChip: View {
    let item: LocalIPAddress
    let copied: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(item.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(LumenStyle.secondary)
                Text(verbatim: item.address)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(LumenStyle.ink)
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(copied ? LumenStyle.mint : LumenStyle.secondary)
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Color.primary.opacity(hovered ? 0.11 : 0.06), in: LumenStyle.control)
            .overlay(LumenStyle.control.strokeBorder(
                copied ? LumenStyle.mint.opacity(0.5) : Color.primary.opacity(hovered ? 0.2 : 0.11),
                lineWidth: 0.7
            ))
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("点击复制 \(item.address)")
    }
}

struct IPLookupView: LookupPage {
    let command = Hit.ipLookup
    unowned let panel: SearchPanel
    let flow: IPLookupFlow
    @State var input: String
    @State private var suppressNextOnChange = false

    private func resetToEgress() {
        if !input.isEmpty {
            suppressNextOnChange = true
            input = ""
        }
        flow.submit("")
    }

    var body: some View {
        VStack(spacing: 0) {
            LookupHeader(panel: panel, command: command, input: $input,
                         prompt: "输入 IPv4 / IPv6，留空查本机出口 IP", label: "IP 地址",
                         refresh: "刷新", loading: flow.loading, submit: { flow.submit(input) }, clear: resetToEgress) {
                if !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("本机出口") { resetToEgress() }
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
            }
            Divider()
            IPLookupBody(flow: flow, onUseEgress: resetToEgress)
            lookupFooter(footerMessage, clipboard: flow.clipboard, summary: flow.info?.summary, title: "复制信息")
        }
        .font(.system(size: 13))
        .modifier(PageMotion(depth: 1, panel: panel))
        .onAppear { flow.updateInline(input) }
        .onChange(of: input) { _, next in
            if suppressNextOnChange {
                suppressNextOnChange = false
                return
            }
            flow.updateInline(next)
        }
        .onDisappear { flow.cancel() }
    }

    private var footerMessage: String {
        guard let info = flow.info else { return "支持 IPv4 / IPv6 查询，私有局域网 IP 仅本地识别" }
        return info.isEgress ? "当前展示本机出口 IP 与活跃内网 IP" : "清空输入框可随时切回本机出口 IP"
    }
}
