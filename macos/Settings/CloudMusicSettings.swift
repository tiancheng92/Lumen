import SwiftUI

struct CloudMusicSettings: View {
    let store: Store
    let music: CloudMusicPlayer
    let open: Bool
    @State private var qrCode: CGImage?
    @State private var scanned = false
    @State private var notice = ""
    @State private var failure = false
    @State private var operation: Task<Void, Never>?

    private var statusText: String {
        if !notice.isEmpty { return notice }
        if music.restoringAccount { return "正在恢复登录状态…" }
        if music.account != nil {
            if let summary = music.accountSummary, summary != "已登录" { return "已登录 · \(summary)" }
            return "已登录"
        }
        return "尚未登录"
    }

    private var statusColor: Color {
        if failure { return LumenStyle.coral }
        if music.account != nil { return LumenStyle.mint }
        if operation != nil || music.restoringAccount { return LumenStyle.amber }
        return LumenStyle.secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsSectionTitle("账号连接", top: 0)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    CloudMusicIcon(size: 36)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("网易云音乐账号").font(.system(size: 14, weight: .semibold))
                            if music.account != nil {
                                Text("原生直连")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(LumenStyle.accent)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(LumenStyle.accent.opacity(0.14), in: Capsule())
                                    .overlay(Capsule().strokeBorder(LumenStyle.accent.opacity(0.28), lineWidth: 0.6))
                            }
                        }
                        HStack(spacing: 6) {
                            if operation != nil || music.restoringAccount {
                                ProgressView().controlSize(.small)
                            } else {
                                Circle().fill(statusColor).frame(width: 6.5, height: 6.5)
                            }
                            Text(statusText)
                                .font(.system(size: 12))
                                .foregroundStyle(failure ? LumenStyle.coral : LumenStyle.secondary)
                                .lineLimit(2)
                        }
                    }

                    Spacer(minLength: 8)

                    if operation != nil {
                        Button("取消") { cancel() }.buttonStyle(LumenButton(.secondary))
                    } else if music.account != nil {
                        Button("退出登录") {
                            failure = !music.disconnectAccount()
                            notice = failure ? "无法清除登录状态，请重试退出登录。" : "已退出登录"
                        }
                        .buttonStyle(LumenButton(.secondary))
                    } else if !music.restoringAccount {
                        Button("扫码登录", action: startLogin).buttonStyle(LumenButton(.primary))
                    }
                }
                .padding(.vertical, 14)

                Divider()

                Text("扫码登录后，可直接播放黑胶 VIP 完整曲库、每日推荐与我的歌单，无需打开官方客户端。")
                    .font(.system(size: 12))
                    .foregroundStyle(LumenStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 12)

                if let qrCode {
                    Divider()
                    VStack(spacing: 10) {
                        Image(decorative: qrCode, scale: 1).interpolation(.none).resizable()
                            .frame(width: 168, height: 168).padding(12)
                            .background(.white, in: LumenStyle.card)
                            .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
                            .accessibilityLabel("网易云音乐登录二维码")
                        HStack(spacing: 6) {
                            Circle()
                                .fill(scanned ? Color.green : LumenStyle.amber)
                                .frame(width: 6, height: 6)
                            Text(scanned ? "已扫码，请在手机上确认登录" : "请使用网易云音乐 App 扫码授权")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(LumenStyle.secondary)
                        }
                        .padding(.horizontal, 11).padding(.vertical, 4)
                        .background(.primary.opacity(0.06), in: Capsule())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                }
            }
            .padding(.horizontal, 16)
            .lumenCard()

            Label("登录态加密保存在本机数据库，重启或更新后会自动恢复。", systemImage: "lock.shield")
                .font(.system(size: 12))
                .foregroundStyle(LumenStyle.secondary)

            settingsSectionTitle("播放与桌面字幕")

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    settingsCaption("音频规格", "默认按当前账号支持的最高规格播放，失败时自动降级")
                    Spacer()
                    Picker("音频规格", selection: Binding(get: { music.audioQuality }, set: { music.setAudioQuality($0) })) {
                        ForEach(CloudMusicQuality.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .labelsHidden().pickerStyle(.menu)
                    .frame(width: SettingsLayout.pickerWidth)
                }
                .padding(.vertical, 8)
                .frame(minHeight: SettingsLayout.rowHeight)

                Divider()

                HStack(spacing: 12) {
                    settingsCaption("播放模式", "在每日推荐或歌单中播放结束后自动切歌")
                    Spacer()
                    Picker("播放模式", selection: Binding(get: { music.playMode }, set: { music.setPlayMode($0) })) {
                        ForEach(CloudMusicPlayer.PlayMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden().pickerStyle(.menu)
                    .frame(width: SettingsLayout.pickerWidth)
                }
                .padding(.vertical, 8)
                .frame(minHeight: SettingsLayout.rowHeight)

                Divider()

                HStack(spacing: 12) {
                    settingsCaption("桌面歌词字幕", "默认悬浮在屏幕右下角，支持拖动调整位置")
                    Spacer()
                    Toggle("桌面歌词字幕", isOn: Binding(
                        get: { music.lyricsEnabled },
                        set: { music.setLyricsEnabled($0) }
                    ))
                    .labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary)
                }
                .padding(.vertical, 8)
                .frame(minHeight: SettingsLayout.rowHeight)

                Divider()

                HStack(spacing: 12) {
                    settingsCaption("双语中文译文", "外语歌曲在原歌词下方同步显示中文翻译")
                    Spacer()
                    Toggle("双语中文译文", isOn: Binding(
                        get: { music.lyricsTranslationEnabled },
                        set: { music.setLyricsTranslationEnabled($0) }
                    ))
                    .labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary)
                    .disabled(!music.lyricsEnabled)
                }
                .padding(.vertical, 8)
                .frame(minHeight: SettingsLayout.rowHeight)
                .opacity(music.lyricsEnabled ? 1 : 0.55)

                if music.hasCustomLyricsPosition {
                    Divider()
                    HStack(spacing: 12) {
                        settingsCaption("字幕位置", "已拖动到自定义位置")
                        Spacer()
                        Button("恢复右下角默认位置") { music.resetLyricsPosition() }
                            .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                    }
                    .padding(.vertical, 8)
                    .frame(minHeight: SettingsLayout.rowHeight)
                }
            }
            .padding(.horizontal, 16)
            .lumenCard()

            settingsSectionTitle("播放器快捷键")

            VStack(spacing: 0) {
                settingsKeyHint("播放或暂停", "⌘", "↵")
                Divider()
                settingsKeyHint("上一首", "⌘", "←")
                Divider()
                settingsKeyHint("下一首", "⌘", "→")
                Divider()
                settingsKeyHint("返回上一级或关闭面板", "Esc")
            }
            .padding(.horizontal, 16)
            .lumenCard()
        }
        .task(id: open) {
            guard open else { cancel(); return }
            notice = ""
            failure = false
            music.restoreAccountIfNeeded()
        }
        .onDisappear { cancel() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: SessionActivity.locked)) { _ in cancel() }
    }

    private func startLogin() {
        cancel()
        failure = false
        notice = "正在获取登录二维码…"
        operation = Task {
            defer { operation = nil }
            do {
                let challenge = try await CloudMusicWeb.beginLogin()
                try Task.checkCancellation()
                guard let image = LumenStyle.qrCode(challenge.url) else {
                    throw LumenError("无法生成登录二维码，请稍后重试。")
                }
                qrCode = image
                scanned = false
                notice = "请使用网易云音乐 App 扫码确认"
                let deadline = ContinuousClock.now + .seconds(120)
                while .now < deadline {
                    try await Task.sleep(for: .seconds(2))
                    let status = try await CloudMusicWeb.pollLogin(key: challenge.key)
                    try Task.checkCancellation()
                    switch status {
                    case .waiting:
                        continue
                    case .scanned:
                        scanned = true
                        notice = "已扫码，请在手机上确认登录"
                    case .authorized(let session):
                        try store.saveMusicWebSession(session.currentSession)
                        music.setAccount(session)
                        qrCode = nil
                        scanned = false
                        failure = false
                        notice = ""
                        return
                    }
                }
                throw LumenError("二维码已过期，请重新扫码。")
            } catch {
                guard !Task.isCancelled else { return }
                qrCode = nil
                scanned = false
                failure = true
                notice = (error as? LumenError)?.message ?? "登录失败，请检查网络后重试。"
            }
        }
    }

    private func cancel() {
        operation?.cancel()
        operation = nil
        qrCode = nil
        scanned = false
        notice = ""
        failure = false
    }
}
