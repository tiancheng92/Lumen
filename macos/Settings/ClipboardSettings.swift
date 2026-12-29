import ApplicationServices
import SwiftUI

struct ClipboardSettings<Shortcut: View>: View {
    let history: ClipboardHistory
    unowned let window: SettingsWindow
    let shortcut: Shortcut
    @State private var error: String?
    @State private var confirmClear = false
    @State private var pendingMigration: (days: Int, limits: ClipboardLimits)?
    @State private var pendingRetention: (days: Int, ids: [UUID])?
    @State private var pendingLimits: (value: ClipboardLimits, ids: [UUID])?
    @State private var canPaste = false

    private var busy: Bool { history.loading || history.cleaning }

    private var historyStatus: String {
        if history.loading { return "正在加载历史…" }
        if history.cleaning { return "正在清理历史…" }
        return "本机已保存 \(history.clips.count) 条\(history.enabled ? "" : " · 已暂停")"
    }

    private func update(_ work: () throws -> Void) {
        do { try work(); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private var retentionPicker: some View {
        HStack(spacing: 12) {
            settingsCaption("保留时间", "仅清理未置顶的记录。取消置顶后重新计时。")
            Spacer()
            Picker("保留时间", selection: Binding(get: { history.retentionDays }, set: { days in
                guard days != history.retentionDays else { return }
                let ids = history.expiredIDs(after: days)
                if ids.isEmpty { update { try history.setRetentionDays(days) } }
                else { pendingRetention = (days, ids) }
            })) {
                ForEach(ClipboardHistory.retentionOptions, id: \.self) { days in
                    Text(days == 0 ? "不限时间" : "\(days) 天").tag(days)
                }
            }
            .labelsHidden().pickerStyle(.menu).frame(width: SettingsLayout.pickerWidth)
            .alert("清理已过期的记录？", isPresented: Binding(
                get: { pendingRetention != nil }, set: { if !$0 { pendingRetention = nil } }
            ), presenting: pendingRetention) { pending in
                Button("取消", role: .cancel) {}
                Button("清理并保存", role: .destructive) {
                    update { try history.setRetentionDays(pending.days, confirming: pending.ids) }
                }
            } message: { pending in
                Text("保留 \(pending.days) 天将立即删除 \(pending.ids.count) 条未置顶记录。此操作无法撤销。")
            }
        }
        .padding(.vertical, 8)
        .frame(minHeight: SettingsLayout.rowHeight)
    }

    private var limitPickers: some View {
        func choice(_ field: WritableKeyPath<ClipboardLimits, Int>) -> Binding<Int> {
            Binding(get: { history.limits[keyPath: field] }, set: { selection in
                var next = history.limits
                next[keyPath: field] = selection
                guard next != history.limits else { return }
                let ids = next.excess(in: history.clips)
                if ids.isEmpty { update { try history.setLimits(next) } }
                else { pendingLimits = (next, ids) }
            })
        }
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                settingsCaption("记录条数上限", "超出后从最早的未置顶记录开始清理。")
                Spacer()
                Picker("记录条数上限", selection: choice(\.count)) {
                    ForEach(ClipboardLimits.counts, id: \.self) { n in
                        Text(n == 0 ? "不限" : "\(n) 条").tag(n)
                    }
                }.labelsHidden().pickerStyle(.menu).frame(width: SettingsLayout.pickerWidth)
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)
            Divider()
            HStack(spacing: 12) {
                settingsCaption("内容容量上限", "按未置顶的原始内容计算，不含索引和数据库开销。")
                Spacer()
                Picker("内容容量上限", selection: choice(\.mebibytes)) {
                    ForEach(ClipboardLimits.sizes, id: \.self) { n in
                        Text(n == 0 ? "不限" : n < 1024 ? "\(n) MiB" : "\(n / 1024) GiB").tag(n)
                    }
                }.labelsHidden().pickerStyle(.menu).frame(width: SettingsLayout.pickerWidth)
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)
            Divider()
            HStack(spacing: 12) {
                settingsCaption("本机数据库", "包含历史、索引、其他设置及写入日志。已释放的空间可供复用。")
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: history.store.databaseBytes, countStyle: .file))
                    .font(.system(size: 13, weight: .medium)).monospacedDigit()
                    .foregroundStyle(LumenStyle.secondary)
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)
        }
        .alert("清理超出上限的记录？", isPresented: Binding(
            get: { pendingLimits != nil }, set: { if !$0 { pendingLimits = nil } }
        ), presenting: pendingLimits) { pending in
            Button("取消", role: .cancel) {}
            Button("清理并保存", role: .destructive) {
                update { try history.setLimits(pending.value, confirming: pending.ids) }
            }
        } message: { pending in
            Text("将永久删除最早的 \(pending.ids.count) 条未置顶记录。置顶记录和系统剪贴板不受影响。")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ForEach(ClipboardStyle.allCases, id: \.self) { style in
                    ClipboardStyleCard(style: style, selected: history.style == style) {
                        update { try history.setStyle(style) }
                    }
                }
            }
            .disabled(busy).opacity(busy ? 0.55 : 1)
            VStack(spacing: 0) {
                if history.hasLegacyClips {
                    HStack(spacing: 12) {
                        settingsCaption("旧版剪贴板历史", history.retentionDays == 0 && !history.limits.active
                                ? "迁移需读取一次钥匙串。暂不迁移也能记录新内容。"
                                : "迁移需读取钥匙串，迁入后按保留时间和上限清理。")
                        Spacer()
                        Button("迁移旧记录") {
                            let current = (days: history.retentionDays, limits: history.limits)
                            if current.days > 0 || current.limits.active { pendingMigration = current }
                            else { history.load(migratingWith: current) }
                        }
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        .disabled(busy)
                        .alert("迁移并按当前设置清理历史？", isPresented: Binding(
                            get: { pendingMigration != nil }, set: { if !$0 { pendingMigration = nil } }
                        ), presenting: pendingMigration) { pending in
                            Button("取消", role: .cancel) {}
                            Button("迁移并清理", role: .destructive) { history.load(migratingWith: pending) }
                        } message: { pending in
                            let (days, limits) = pending
                            let time = days == 0 ? "不限时间" : "保留 \(days) 天"
                            let count = limits.count == 0 ? "不限条数" : "最多 \(limits.count) 条"
                            let size = limits.mebibytes == 0 ? "不限容量" : "最多 \(limits.mebibytes) MiB"
                            Text("当前设置为\(time)、\(count)、\(size)。迁移后会永久删除过期或超出上限的未置顶记录。若要全部保留，请先将三项都设为不限。")
                        }
                    }
                    .padding(.vertical, 8)
                    .frame(minHeight: SettingsLayout.rowHeight)
                    Divider()
                }
                HStack(spacing: 10) {
                    settingsCaption("记录剪贴板历史", historyStatus)
                    Spacer()
                    Button("清空历史…") { confirmClear = true }
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        .disabled(busy || history.clips.isEmpty)
                        .alert("清空剪贴板历史？", isPresented: $confirmClear) {
                            Button("取消", role: .cancel) {}
                            Button("清空历史", role: .destructive) { update { try history.clear() } }
                        } message: {
                            Text(history.hasLegacyClips
                                 ? "仅删除当前可见的历史（含置顶）。未迁移的旧记录和系统剪贴板内容会保留。"
                                 : "所有历史记录（含置顶）将永久删除。系统剪贴板中的当前内容会保留。")
                        }
                    Toggle("记录剪贴板历史", isOn: Binding(get: { history.enabled }, set: { value in
                        update { try history.setEnabled(value) }
                    }))
                    .labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary)
                    .accessibilityLabel("记录剪贴板历史")
                    .disabled(history.cleaning)
                }
                .padding(.vertical, 8)
                .frame(minHeight: SettingsLayout.rowHeight)
                Divider()
                retentionPicker.disabled(busy).opacity(busy ? 0.55 : 1)
                Divider()
                limitPickers.disabled(busy).opacity(busy ? 0.55 : 1)
                Divider()
                shortcut
                Divider()
                settingsPermissionRow(
                    title: "自动粘贴",
                    detail: canPaste ? "选择记录后可直接粘贴到原应用" : "需要辅助功能权限，也可用 ⌘V 手动粘贴",
                    granted: canPaste,
                    actionTitle: "打开辅助功能…"
                ) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }.padding(.horizontal, 16).lumenCard()
            if let error = error ?? history.error {
                settingsNotice(error, kind: .error)
            }
            Label("历史仅保存在本机。复制敏感内容前，建议先暂停记录。", systemImage: "lock.shield")
                .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
        }
        .onAppear {
            history.load()
            canPaste = AXIsProcessTrusted()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
            canPaste = AXIsProcessTrusted()
        }
    }
}

private struct ClipboardStyleCard: View {
    let style: ClipboardStyle
    let selected: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ClipboardPreview(style: style).accessibilityHidden(true)
                HStack {
                    Text(style == .list ? "Raycast 列表" : "Paste 卡片")
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? LumenStyle.accent : LumenStyle.secondary)
                }.padding(.horizontal, 4)
            }
            .padding(9)
            .background {
                if selected {
                    LumenStyle.card.fill(LumenStyle.selection)
                } else {
                    LinearGradient(colors: [LumenStyle.cardSurface, LumenStyle.cardSurface.opacity(0.66)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .clipShape(LumenStyle.card)
                        .overlay(LumenStyle.card.fill(hovered ? Color.white.opacity(0.04) : .clear))
                }
            }
            .overlay(
                LumenStyle.card.strokeBorder(
                    selected ? AnyShapeStyle(LumenStyle.accent)
                        : AnyShapeStyle(LumenStyle.rim.opacity(hovered ? 1 : 0.63)),
                    lineWidth: selected ? 1.2 : 0.8
                )
            )
            .contentShape(LumenStyle.card)
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ClipboardPreview: View {
    let style: ClipboardStyle

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                Capsule().frame(width: 37, height: 3)
                Spacer()
                Image(systemName: "ellipsis")
            }.font(.system(size: 7, weight: .semibold)).foregroundStyle(LumenStyle.secondary)
            if style == .list {
                Divider()
                HStack(spacing: 8) {
                    VStack(spacing: 1) {
                        row("photo", LumenStyle.accent, 56, selected: true)
                        row("link", .blue, 38)
                        row("text.alignleft", ClipKind.text.tint, 48)
                    }
                    Divider()
                    photo
                }
            } else {
                HStack(spacing: 6) {
                    tile(.image) { photo }
                    tile(.text) {
                        VStack(alignment: .leading, spacing: 3) {
                            Capsule().frame(height: 3)
                            Capsule().frame(height: 3)
                            Capsule().frame(width: 22, height: 3)
                        }.foregroundStyle(.white.opacity(0.55)).padding(.horizontal, 8)
                    }
                    tile(.link) {
                        Image(systemName: "link").font(.system(size: 16, weight: .medium)).foregroundStyle(LumenStyle.amber)
                    }
                }
            }
        }
        .padding(8).frame(maxWidth: .infinity).frame(height: 68)
        .background(LumenStyle.background.opacity(0.82), in: LumenStyle.control)
        .overlay(LumenStyle.control.strokeBorder(.white.opacity(0.08), lineWidth: 0.6))
    }

    private var photo: some View {
        Color.blue.opacity(0.24)
            .overlay(Image(systemName: "mountain.2.fill").font(.system(size: 19)).foregroundStyle(.white.opacity(0.88)))
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func row(_ icon: String, _ tint: Color, _ length: CGFloat, selected: Bool = false) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 8)).foregroundStyle(tint).frame(width: 10)
            Capsule().fill(.white.opacity(selected ? 0.85 : 0.4)).frame(width: length, height: 3)
            Spacer()
        }
        .padding(.horizontal, 4).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(selected ? LumenStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func tile(_ kind: ClipKind, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: kind.symbol).font(.system(size: 7, weight: .bold))
                Capsule().frame(width: 16, height: 3)
                Spacer()
            }.padding(.horizontal, 5).frame(height: 13)
                .background(kind.cardHeader)
            content().frame(maxWidth: .infinity, maxHeight: .infinity).padding(2)
        }
        .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}
