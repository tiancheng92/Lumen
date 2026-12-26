import SwiftUI

struct CloudMusicGlyph: View {
    var size: CGFloat = 24

    var body: some View {
        let scale = size / 24.0
        Path { path in
            let cx: CGFloat = 11.9, cy: CGFloat = 13.0, r: CGFloat = 6.65
            let steps = 48
            let startDeg: CGFloat = 240
            let endDeg: CGFloat = -18
            for i in 0...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let rad = (startDeg + (endDeg - startDeg) * t) * .pi / 180
                let pt = CGPoint(x: (cx + r * cos(rad)) * scale, y: (cy + r * sin(rad)) * scale)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * scale, y: y * scale) }
            path.addCurve(to: p(11.6, 8.75), control1: p(17.42, 8.48), control2: p(14.6, 7.8))
            path.addCurve(to: p(9.3, 13.4), control1: p(9.3, 9.45), control2: p(8.65, 11.4))
            path.addCurve(to: p(13.6, 15.0), control1: p(10.0, 15.35), control2: p(12.1, 16.05))
            path.addCurve(to: p(13.7, 10.2), control1: p(14.95, 14.05), control2: p(14.45, 12.45))
            path.addCurve(to: p(12.35, 5.15), control1: p(13.1, 8.0), control2: p(12.5, 6.2))
            path.addCurve(to: p(16.75, 5.85), control1: p(12.1, 3.75), control2: p(15.5, 3.65))
        }
        .stroke(style: StrokeStyle(lineWidth: 1.85 * scale, lineCap: .round, lineJoin: .round))
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct CloudMusicIcon: View {
    var size: CGFloat = 24

    var body: some View {
        let radius = size * 0.25
        CloudMusicGlyph(size: size)
            .foregroundStyle(.white)
            .background(
                LinearGradient(
                    colors: [Color(red: 0.96, green: 0.24, blue: 0.30), Color(red: 0.78, green: 0.09, blue: 0.20)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: radius, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

private enum MusicTheme {
    static let crimson = Color(red: 0.90, green: 0.21, blue: 0.28)
    static let rose = Color(red: 1.0, green: 0.45, blue: 0.49)
    static let gold = Color(red: 0.96, green: 0.78, blue: 0.44)
    static let playGradient = LinearGradient(
        colors: [Color(red: 0.95, green: 0.26, blue: 0.32), Color(red: 0.78, green: 0.13, blue: 0.22)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
    static let progressGradient = LinearGradient(
        colors: [crimson, rose],
        startPoint: .leading, endPoint: .trailing
    )
    static let activeRow = LinearGradient(
        colors: [crimson.opacity(0.20), rose.opacity(0.08), .clear],
        startPoint: .leading, endPoint: .trailing
    )
    static let favoriteBadge = LinearGradient(
        colors: [Color(red: 0.96, green: 0.30, blue: 0.40), Color(red: 0.76, green: 0.12, blue: 0.28)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )

    static func isHighRes(_ label: String) -> Bool {
        switch label {
        case "母带", "超清母带", "沉浸环绕", "高清环绕", "杜比", "Hi-Res", "无损", "无损 SQ":
            return true
        default:
            return false
        }
    }
}

struct CloudMusicView: PanelPage {
    unowned let panel: SearchPanel
    var pageTitle: String { "网易云音乐" }
    private var music: CloudMusicPlayer { panel.launcher.music }
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func show(restoring: NSView?, opening: Bool) {
        if restoring == nil { music.showLibrary() }
        music.visible = true
        music.restoreAccountIfNeeded()
        music.loadCurrentTabIfNeeded()
        panel.displayTool(self, restoring: restoring)
    }

    func leave() -> Bool {
        guard !music.choosingFiles else { return false }
        music.visible = false
        music.cancelRequest()
        return true
    }

    func lostFocus() {
        if !music.choosingFiles { panel.dismiss() }
    }

    func back() {
        if music.signInURL != nil || music.results != nil { music.showLibrary() }
        else if music.selectedPlaylist != nil { music.closePlaylist() }
        else if music.busy { music.cancelRequest() }
        else if panel.canGoBackToSearch { panel.present(nil) }
        else { panel.dismiss(restoreFocus: true) }
    }

    func handle(_ event: NSEvent, equivalent: Bool) -> Bool {
        if equivalent, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.keyCode {
            case 36, 76: if !event.isARepeat { music.toggle() }
            case 123: music.skip(-1)
            case 124: music.skip(1)
            default: return navigate(event, equivalent: true)
            }
            return true
        }
        return navigate(event, equivalent: equivalent)
    }

    var body: some View {
        @Bindable var music = music
        VStack(spacing: 0) {
            headerBar(music: $music)
            Divider()
            HStack(spacing: 0) {
                MusicDeck(music: music).frame(width: 268)
                Divider()
                VStack(spacing: 0) {
                    libraryHeader
                    Divider().opacity(0.55)
                    if let error = music.error {
                        statusBanner(error, icon: "exclamationmark.triangle.fill", tint: .orange)
                            .padding(.top, 8)
                    } else if let notice = music.notice {
                        statusBanner(notice, icon: "checkmark.circle.fill", tint: LumenStyle.mint)
                            .padding(.top, 8)
                    }
                    VStack(spacing: 0) { content }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
                .background(Color.primary.opacity(0.02))
            }.modifier(PageMotion(depth: 1, panel: panel))
        }
        .font(.system(size: 13)).buttonStyle(.plain)
        .onAppear { focused = true }
    }

    private func headerBar(music: Bindable<CloudMusicPlayer>) -> some View {
        let trimmed = self.music.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 10) {
            LumenBackButton(action: panel.back)

            HStack(spacing: 8) {
                CloudMusicIcon(size: 24)
                Text(pageTitle).font(.system(size: 15.5, weight: .semibold))
            }

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(focused ? AnyShapeStyle(MusicTheme.rose) : AnyShapeStyle(.secondary))
                TextField("搜索歌曲、歌手或专辑", text: music.query)
                    .font(.system(size: 13.5)).textFieldStyle(.plain).focused($focused)
                    .onSubmit(self.music.search)
                if !self.music.query.isEmpty {
                    Button(action: self.music.showLibrary) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("清空搜索")
                    if !trimmed.isEmpty {
                        Button(action: self.music.search) {
                            Text("↵").lumenKey()
                        }
                        .accessibilityLabel("搜索").help("搜索  ↵")
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(.primary.opacity(focused ? 0.085 : 0.055), in: LumenStyle.control)
            .overlay(
                LumenStyle.control.strokeBorder(
                    focused ? MusicTheme.rose.opacity(0.42) : Color.primary.opacity(0.10),
                    lineWidth: 0.8
                )
            )
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: focused)
            .padding(.leading, 4)

            HStack(spacing: 5) {
                AudioQualityMenu(music: self.music)
                HeaderToggleButton(
                    symbol: self.music.lyricsEnabled ? "captions.bubble.fill" : "captions.bubble",
                    active: self.music.lyricsEnabled,
                    label: self.music.lyricsEnabled ? "关闭桌面字幕" : "开启桌面字幕",
                    help: self.music.lyricsEnabled ? "桌面字幕：已开启（点击关闭）" : "桌面字幕：已关闭（点击开启）",
                    action: self.music.toggleLyrics
                )
                Button { panel.launcher.showSettings(.cloudMusic) } label: {
                    Image(systemName: "gearshape").font(.system(size: 13.5, weight: .medium))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(LumenButton(.icon))
                .accessibilityLabel("网易云音乐设置").help("网易云音乐设置")
            }
        }
        .padding(.horizontal, 16).frame(height: 61).background(WindowDragArea())
    }

    private func statusBanner(_ message: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(tint)
            Text(verbatim: message).font(.system(size: 12, weight: .medium)).lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11).padding(.vertical, 7)
        .background(tint.opacity(0.11), in: LumenStyle.control)
        .overlay(LumenStyle.control.strokeBorder(tint.opacity(0.24), lineWidth: 0.7))
        .padding(.horizontal, 14).padding(.bottom, 8)
    }

    private var libraryHeader: some View {
        HStack(spacing: 8) {
            if music.results != nil {
                Text("搜索结果").font(.system(size: 14.5, weight: .semibold))
                if music.busy {
                    ProgressView().controlSize(.small)
                } else {
                    countBadge("\(music.results?.count ?? 0) 首")
                }
                Spacer()
                Button("返回", action: music.showLibrary).buttonStyle(LumenButton(.secondary))
            } else if music.signInURL != nil {
                Text("连接个人云盘").font(.system(size: 14.5, weight: .semibold))
                Spacer()
                Button("取消连接", action: music.showLibrary).buttonStyle(LumenButton(.secondary))
            } else if let playlist = music.selectedPlaylist {
                Button(action: music.closePlaylist) {
                    Image(systemName: "chevron.left").font(.system(size: 12.5, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(LumenButton(.icon))
                .accessibilityLabel("返回歌单").help("返回歌单  Esc")

                PlaylistThumb(playlist: playlist, size: 24, radius: 6)

                Text(verbatim: playlist.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)

                if music.busy && music.playlistTracks.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    let playable = music.playlistTracks.count
                    let total = max(playlist.trackCount, playable)
                    let summary = if total > 0 {
                        music.playlistHasMore ? "可听 \(playable)+ / \(total)" : "可听 \(playable) / \(total)"
                    } else {
                        "可听 \(playable) 首"
                    }
                    countBadge(summary)
                        .help("已自动隐藏无版权或暂不可播的曲目")
                    if music.busy { ProgressView().controlSize(.small) }
                }
                Spacer(minLength: 4)
                if let first = music.playlistTracks.first(where: music.canPlay) {
                    PlayAllButton { music.play(first) }
                }
                Button { music.loadMorePlaylistTracks(reset: true) } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium))
                        .frame(width: 25, height: 25)
                }
                .buttonStyle(LumenButton(.icon))
                .disabled(music.busy || music.account == nil)
                .accessibilityLabel("刷新歌单").help("刷新歌单")
            } else {
                LumenSegments(selection: music.tab, spacing: 3) { tabs in
                    ForEach(CloudMusicPlayer.BrowseTab.allCases, id: \.self) { tab in
                        Button { music.selectTab(tab) } label: {
                            Text(tab.rawValue)
                                .font(.system(size: 12.5, weight: music.tab == tab ? .semibold : .medium))
                                .lumenSegment(selected: music.tab == tab, in: tabs)
                        }
                    }
                }
                if music.busy || music.restoringAccount {
                    ProgressView().controlSize(.small)
                } else if music.tab == .recommend && music.account != nil && !music.recommended.isEmpty {
                    countBadge("\(music.recommended.count)")
                } else if music.tab == .playlists && music.account != nil && !music.playlists.isEmpty {
                    countBadge("\(music.playlists.count)")
                } else if music.tab == .library && !music.library.isEmpty {
                    countBadge("\(music.library.count)")
                }
                Spacer(minLength: 4)
                switch music.tab {
                case .recommend:
                    if music.account != nil {
                        if let first = music.recommended.first(where: music.canPlay) {
                            PlayAllButton { music.play(first) }
                        }
                        Button { music.loadRecommendations(force: true) } label: {
                            Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium))
                                .frame(width: 25, height: 25)
                        }
                        .buttonStyle(LumenButton(.icon)).disabled(music.busy)
                        .accessibilityLabel("刷新每日推荐").help("刷新每日推荐")
                    }
                case .playlists:
                    if music.account != nil {
                        Button { music.loadPlaylists(force: true) } label: {
                            Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium))
                                .frame(width: 25, height: 25)
                        }
                        .buttonStyle(LumenButton(.icon)).disabled(music.busy)
                        .accessibilityLabel("刷新我的歌单").help("刷新我的歌单")
                    }
                case .library:
                    if !music.library.isEmpty && !music.connected {
                        Button("连接云盘", action: music.connect).buttonStyle(LumenButton(.secondary))
                    }
                    Button { music.chooseFiles(in: panel) } label: { Label("添加文件", systemImage: "plus") }
                        .buttonStyle(LumenButton(.secondary)).help("添加本地或同步盘里的音频文件")
                    if music.connected || music.hasLocalFiles {
                        Menu {
                            if music.connected { Button("断开网易云盘", action: music.disconnect) }
                            if music.hasLocalFiles { Button("从列表移除本地文件", action: music.clearLocalFiles) }
                        } label: {
                            Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(LumenStyle.secondary).fixedSize()
                        .frame(width: 25, height: 25)
                        .background(.primary.opacity(0.06), in: LumenStyle.control)
                        .accessibilityLabel("管理我的音乐")
                    }
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: 50)
    }

    private func countBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(LumenStyle.secondary)
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(.primary.opacity(0.065), in: Capsule())
            .fixedSize()
    }

    @ViewBuilder private var content: some View {
        if let url = music.signInURL {
            VStack(spacing: 14) {
                if let code = LumenStyle.qrCode(url) {
                    Image(decorative: code, scale: 1).interpolation(.none).resizable()
                        .frame(width: 164, height: 164).padding(12)
                        .background(.white, in: LumenStyle.card)
                        .shadow(color: .black.opacity(0.24), radius: 14, y: 6)
                        .accessibilityLabel("网易云音乐登录二维码")
                    HStack(spacing: 6) {
                        Circle()
                            .fill(music.scanned ? Color.green : MusicTheme.gold)
                            .frame(width: 6, height: 6)
                        Text(music.scanned ? "已扫码，请在手机上确认登录" : "打开网易云音乐 App 扫码授权")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(.primary.opacity(0.06), in: Capsule())
                } else {
                    Text("无法显示二维码，请重新连接。")
                }
                Text("仅在本次运行期间访问你的音乐云盘")
                    .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
            }
            .padding(.bottom, 16)
        } else if let results = music.results {
            searchContent(results)
        } else {
            switch music.tab {
            case .recommend: recommendContent
            case .playlists: playlistsContent
            case .library: libraryContent
            }
        }
    }

    @ViewBuilder private func searchContent(_ songs: [CloudSong]) -> some View {
        if songs.isEmpty {
            if music.busy { loadingState("正在搜索…") }
            else if music.error != nil { emptyMessage(icon: "magnifyingglass", title: "搜索失败", subtitle: "请检查网络后重试搜索") }
            else if music.restoringAccount { restoringPrompt }
            else if music.account == nil {
                loginPrompt(icon: "magnifyingglass", title: "登录网易云音乐后即可搜索在线歌曲",
                            subtitle: "仅展示当前账号可直接播放或试听的曲目。")
            } else {
                emptyMessage(icon: "music.note", title: "没有可播放的匹配歌曲", subtitle: "试试换个关键词、歌手名或专辑名")
            }
        } else {
            if music.account == nil {
                statusBanner("当前仅显示「本地与云盘」中的匹配结果，登录后可搜索在线曲库。",
                             icon: "info.circle.fill", tint: LumenStyle.accent)
            }
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(songs) { song in row(song) }
                }.padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder private var recommendContent: some View {
        if music.account == nil {
            if music.restoringAccount { restoringPrompt }
            else {
                loginPrompt(icon: "sparkles", title: "每日推荐",
                            subtitle: "登录网易云音乐后，查看并播放为你推荐的可播曲目。")
            }
        } else if music.recommended.isEmpty {
            if music.busy { loadingState("正在获取每日推荐…") }
            else {
                VStack(spacing: 12) {
                    emptyIcon("sparkles", tint: MusicTheme.rose)
                    Text(music.error == nil ? "暂无可播放的推荐歌曲" : "获取每日推荐失败")
                        .font(.system(size: 14, weight: .medium)).foregroundStyle(LumenStyle.secondary)
                    Button("重新获取") { music.loadRecommendations(force: true) }.buttonStyle(LumenButton(.secondary))
                }.padding(.bottom, 32)
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(music.recommended) { song in row(song) }
                }.padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder private var playlistsContent: some View {
        if music.account == nil {
            if music.restoringAccount { restoringPrompt }
            else {
                loginPrompt(icon: "music.note.list", title: "我的歌单",
                            subtitle: "登录网易云音乐后，浏览我喜欢的音乐、创建的歌单与收藏的歌单。")
            }
        } else if music.selectedPlaylist != nil {
            if music.playlistTracks.isEmpty {
                if music.busy { loadingState("正在载入歌单歌曲…") }
                else {
                    VStack(spacing: 12) {
                        emptyIcon("music.note.list", tint: MusicTheme.rose)
                        Text(music.error == nil ? "该歌单暂无可播放的歌曲" : "歌单歌曲载入失败")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(LumenStyle.secondary)
                        if music.playlistHasMore {
                            Button("继续载入") { music.loadMorePlaylistTracks() }.buttonStyle(LumenButton(.secondary))
                        } else {
                            Button("重新载入") { music.loadMorePlaylistTracks(reset: true) }.buttonStyle(LumenButton(.secondary))
                        }
                    }.padding(.bottom, 32)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(music.playlistTracks) { song in row(song) }
                        if music.playlistHasMore {
                            Button {
                                music.loadMorePlaylistTracks()
                            } label: {
                                HStack(spacing: 6) {
                                    if music.busy { ProgressView().controlSize(.small) }
                                    Text(music.busy ? "正在载入…" : "载入更多歌曲")
                                }
                            }
                            .buttonStyle(LumenButton(.secondary)).disabled(music.busy).padding(.vertical, 8)
                        }
                    }.padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 12)
                }
            }
        } else if music.playlists.isEmpty {
            if music.busy { loadingState("正在载入我的歌单…") }
            else {
                VStack(spacing: 12) {
                    emptyIcon("music.note.list", tint: MusicTheme.rose)
                    Text(music.error == nil ? "暂无歌单" : "歌单载入失败")
                        .font(.system(size: 14, weight: .medium)).foregroundStyle(LumenStyle.secondary)
                    Button("重新载入") { music.loadPlaylists(force: true) }.buttonStyle(LumenButton(.secondary))
                }.padding(.bottom, 32)
            }
        } else {
            let favorites = music.playlists.filter { $0.kind == .favorite }
            let created = music.playlists.filter { $0.kind == .created }
            let collected = music.playlists.filter { $0.kind == .collected }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(favorites) { playlistRow($0) }
                    if !created.isEmpty {
                        playlistSectionHeader("创建的歌单", count: created.count)
                        ForEach(created) { playlistRow($0) }
                    }
                    if !collected.isEmpty {
                        playlistSectionHeader("收藏的歌单", count: collected.count)
                        ForEach(collected) { playlistRow($0) }
                    }
                }.padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder private var libraryContent: some View {
        if music.library.isEmpty {
            if music.busy { loadingState("正在连接网易云音乐…") }
            else {
                VStack(spacing: 12) {
                    emptyIcon("music.note.house", tint: MusicTheme.rose)
                    Text(music.connected ? "云盘中暂无音乐" : "本地与云盘音乐")
                        .font(.system(size: 15.5, weight: .semibold))
                    Text(music.connected ? "上传音乐后，再次读取云盘。"
                         : music.restoringAccount ? "正在恢复网易云音乐登录状态…"
                         : "可连接网易云个人云盘，或添加本机音频文件。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(LumenStyle.secondary)
                        .multilineTextAlignment(.center)
                    if music.connected {
                        Button("重新读取云盘", action: music.loadMore).buttonStyle(LumenButton(.primary)).padding(.top, 4)
                    } else {
                        HStack(spacing: 8) {
                            Button("连接个人云盘", action: music.connect).buttonStyle(LumenButton(.primary))
                            if music.account == nil {
                                Button { panel.launcher.showSettings(.cloudMusic) } label: {
                                    Label("登录网易云音乐", systemImage: "person.crop.circle")
                                }.buttonStyle(LumenButton(.secondary))
                            }
                        }.padding(.top, 6)
                    }
                }.padding(.horizontal, 28).padding(.bottom, 32)
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(music.library) { song in row(song) }
                    if music.canLoadMore {
                        Button("载入云盘歌曲", action: music.loadMore)
                            .buttonStyle(LumenButton(.secondary)).disabled(music.busy).padding(.vertical, 8)
                    }
                }.padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 12)
            }
        }
    }

    private func loadingState(_ text: String) -> some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.regular)
            Text(text).font(.system(size: 12.5)).foregroundStyle(LumenStyle.secondary)
        }
        .padding(.bottom, 24)
    }

    private var restoringPrompt: some View {
        loadingState("正在恢复网易云音乐登录…")
    }

    private func emptyIcon(_ symbol: String, tint: Color) -> some View {
        ZStack {
            Circle()
                .fill(tint.opacity(0.14))
                .frame(width: 54, height: 54)
                .overlay(Circle().strokeBorder(tint.opacity(0.24), lineWidth: 0.8))
            Image(systemName: symbol)
                .font(.system(size: 23, weight: .medium))
                .foregroundStyle(tint)
        }
        .accessibilityHidden(true)
    }

    private func emptyMessage(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            emptyIcon(icon, tint: LumenStyle.secondary)
            Text(title).font(.system(size: 14.5, weight: .semibold))
            Text(subtitle).font(.system(size: 12.5)).foregroundStyle(LumenStyle.secondary)
        }
        .padding(.bottom, 32)
    }

    private func loginPrompt(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 12) {
            emptyIcon(icon, tint: MusicTheme.rose)
            Text(title).font(.system(size: 15.5, weight: .semibold))
            Text(subtitle)
                .font(.system(size: 12.5))
                .foregroundStyle(LumenStyle.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            Button { panel.launcher.showSettings(.cloudMusic) } label: {
                Label("前往登录", systemImage: "person.crop.circle")
            }
            .buttonStyle(LumenButton(.primary)).padding(.top, 4)
        }.padding(.horizontal, 24).padding(.bottom, 32)
    }

    private func playlistSectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(LumenStyle.secondary)
            Text(String(count))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 3)
    }

    private func playlistRow(_ playlist: CloudPlaylist) -> some View {
        PlaylistRow(playlist: playlist, playableCount: music.playlistPlayableCounts[playlist.id]) {
            music.openPlaylist(playlist)
        }
    }

    private func row(_ song: CloudSong) -> some View {
        let currentPlaylistID = music.results == nil && music.tab == .playlists ? music.selectedPlaylist?.id : nil
        return SongRow(music: music, song: song, excludingPlaylistID: currentPlaylistID)
    }
}

private func musicTime(_ duration: Double) -> String {
    let seconds = Int(duration)
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}

private struct HeaderToggleButton: View {
    let symbol: String
    let active: Bool
    let label: String
    let help: String
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(active ? AnyShapeStyle(MusicTheme.rose) : AnyShapeStyle(.secondary))
                .frame(width: 30, height: 30)
                .background(
                    active ? MusicTheme.crimson.opacity(hovered ? 0.24 : 0.16)
                        : (hovered ? Color.primary.opacity(0.08) : .clear),
                    in: LumenStyle.control
                )
                .overlay(
                    LumenStyle.control.strokeBorder(
                        active ? MusicTheme.rose.opacity(0.32) : .clear,
                        lineWidth: 0.7
                    )
                )
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: active)
        .onHover { hovered = $0 }
        .accessibilityLabel(label)
        .help(help)
    }
}

private struct PlayAllButton: View {
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "play.fill").font(.system(size: 9.5, weight: .bold))
                Text("播放全部").font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(MusicTheme.rose)
            .padding(.horizontal, 9).frame(height: 25)
            .background(MusicTheme.crimson.opacity(hovered ? 0.24 : 0.15), in: LumenStyle.control)
            .overlay(LumenStyle.control.strokeBorder(MusicTheme.rose.opacity(0.30), lineWidth: 0.7))
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .onHover { hovered = $0 }
        .help("从第一首开始顺序播放")
    }
}

private struct AudioQualityMenu: View {
    let music: CloudMusicPlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    private var labelText: String {
        if music.audioQuality == .highest, let active = music.playingQualityLabel {
            return active
        }
        return music.audioQuality.shortLabel
    }

    private var isHighTier: Bool {
        if let active = music.playingQualityLabel {
            return MusicTheme.isHighRes(active)
        }
        return music.audioQuality.prefersLossless
    }

    var body: some View {
        Menu {
            ForEach(CloudMusicQuality.allCases, id: \.self) { option in
                Button {
                    music.setAudioQuality(option)
                } label: {
                    if music.audioQuality == option {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            Text(labelText)
                .font(.system(size: 11, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .tint(isHighTier ? MusicTheme.gold : LumenStyle.secondary)
        .fixedSize()
        .padding(.horizontal, 8).frame(height: 26)
        .background(
            isHighTier
                ? MusicTheme.gold.opacity(hovered ? 0.22 : 0.13)
                : Color.primary.opacity(hovered ? 0.11 : 0.065),
            in: LumenStyle.control
        )
        .overlay(
            LumenStyle.control
                .strokeBorder(
                    isHighTier ? MusicTheme.gold.opacity(0.36) : Color.primary.opacity(0.11),
                    lineWidth: 0.7
                )
        )
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .onHover { hovered = $0 }
        .help("音频规格：\(music.audioQuality.title)（默认按当前账号最高规格播放）")
        .accessibilityLabel("音频规格：\(music.audioQuality.title)")
    }
}

private struct AddToPlaylistMenu: View {
    let music: CloudMusicPlayer
    let song: CloudSong
    var excludingPlaylistID: String? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let targets = music.writablePlaylists
        let favorite = targets.first { $0.kind == .favorite }
        let created = targets.filter { $0.kind == .created }
        Menu {
            if let favorite {
                Button {
                    music.addSong(song, to: favorite)
                } label: {
                    Label(favorite.name, systemImage: "heart")
                }
                .disabled(excludingPlaylistID == favorite.id)
            } else {
                Button {
                    music.addSong(song, to: CloudPlaylist(id: "favorite", name: "我喜欢的音乐",
                                                          trackCount: 0, artwork: nil, kind: .favorite))
                } label: {
                    Label("我喜欢的音乐", systemImage: "heart")
                }
            }
            if !created.isEmpty {
                Divider()
                ForEach(created) { playlist in
                    Button {
                        music.addSong(song, to: playlist)
                    } label: {
                        Label(playlist.name, systemImage: "music.note.list")
                    }
                    .disabled(excludingPlaylistID == playlist.id)
                }
            } else if !music.playlistsLoaded {
                Divider()
                Button("载入我的歌单") { music.ensurePlaylistsAvailable() }
            }
        } label: {
            Image(systemName: "text.badge.plus")
                .font(.system(size: 12.5, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(hovered ? LumenStyle.ink : LumenStyle.secondary)
        .fixedSize()
        .frame(width: 28, height: 28)
        .background(hovered ? Color.primary.opacity(0.08) : .clear, in: LumenStyle.control)
        .disabled(music.addingToPlaylist)
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .onHover { hovered = $0 }
        .help("加入歌单")
        .accessibilityLabel("加入歌单 " + song.title)
    }
}

private struct EqualizerBars: View {
    let paused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            bars(at: 0.4)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: paused)) { context in
                bars(at: context.date.timeIntervalSinceReferenceDate)
            }
        }
    }

    private func bars(at time: TimeInterval) -> some View {
        HStack(alignment: .bottom, spacing: 2.5) {
            bar(height: 5 + 9 * (0.5 + 0.5 * sin(time * 5.4)))
            bar(height: 6 + 10 * (0.5 + 0.5 * sin(time * 6.8 + 1.8)))
            bar(height: 5 + 8 * (0.5 + 0.5 * sin(time * 4.9 + 3.4)))
        }
        .frame(height: 16, alignment: .bottom)
    }

    private func bar(height: CGFloat) -> some View {
        Capsule()
            .fill(Color.white)
            .frame(width: 2.6, height: height)
    }
}

private struct SongRow: View {
    let music: CloudMusicPlayer
    let song: CloudSong
    let excludingPlaylistID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let selected = music.current?.id == song.id
        let playable = music.canPlay(song)
        let activePlaying = selected && music.playing
        let cloudFile = song.id > 0 && music.isLocalOrDrive(song)
        let placeholder = Image(systemName: cloudFile ? "icloud" : "music.note")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.primary.opacity(0.08))

        HStack(spacing: 11) {
            ZStack {
                Group {
                    if let artwork = song.artwork {
                        AsyncImage(url: artwork) { image in image.resizable().scaledToFill() } placeholder: { placeholder }
                            .id(artwork)
                    } else {
                        placeholder
                    }
                }
                if activePlaying && !hovered {
                    Color.black.opacity(0.46)
                    EqualizerBars(paused: !music.visible)
                } else if hovered && playable {
                    Color.black.opacity(0.44)
                    Image(systemName: activePlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: activePlaying ? 0 : 1)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(selected ? MusicTheme.rose.opacity(0.55) : Color.white.opacity(0.11), lineWidth: 0.7)
            )
            .onTapGesture {
                guard playable else { return }
                if selected { music.toggle() } else { music.play(song) }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: song.title)
                    .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? AnyShapeStyle(MusicTheme.rose) : AnyShapeStyle(.primary))
                Text(verbatim: [song.artist, song.album].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11.5))
                    .foregroundStyle(LumenStyle.secondary)
            }
            .lineLimit(1)
            .help(song.title)

            Spacer(minLength: 4)

            if song.duration > 0 {
                Text(musicTime(song.duration))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 2)
            }

            if music.canAddToPlaylist(song) {
                AddToPlaylistMenu(music: music, song: song, excludingPlaylistID: excludingPlaylistID)
                    .opacity(hovered || selected ? 1 : 0.45)
            }

            Button {
                if selected { music.toggle() } else { music.play(song) }
            } label: {
                Image(systemName: activePlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(selected ? AnyShapeStyle(MusicTheme.rose) : AnyShapeStyle(LumenStyle.ink))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(LumenButton(.icon))
            .disabled(!playable)
            .opacity(hovered || selected ? 1 : 0.65)
            .accessibilityLabel((activePlaying ? "暂停" : "播放") + song.title)
        }
        .padding(.horizontal, 9)
        .frame(height: 54)
        .background {
            if selected {
                LumenStyle.control.fill(MusicTheme.activeRow)
            } else if hovered {
                LumenStyle.control.fill(Color.primary.opacity(0.06))
            }
        }
        .overlay {
            if selected {
                LumenStyle.control.strokeBorder(MusicTheme.rose.opacity(0.28), lineWidth: 0.7)
            }
        }
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) { if playable { music.play(song) } }
    }
}

private struct PlaylistThumb: View {
    let playlist: CloudPlaylist
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        let placeholder = Group {
            if playlist.kind == .favorite {
                ZStack {
                    MusicTheme.favoriteBadge
                    Image(systemName: "heart.fill")
                        .font(.system(size: size * 0.44, weight: .semibold))
                        .foregroundStyle(.white)
                }
            } else {
                Image(systemName: "music.note.list")
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.primary.opacity(0.08))
            }
        }
        Group {
            if let artwork = playlist.artwork {
                AsyncImage(url: artwork) { image in image.resizable().scaledToFill() } placeholder: { placeholder }
                    .id(artwork)
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6)
        )
    }
}

private struct PlaylistRow: View {
    let playlist: CloudPlaylist
    let playableCount: CloudMusicPlayer.PlaylistPlayableCount?
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let total = max(playlist.trackCount, playableCount?.count ?? 0)
        let countText = total > 0 ? "共 \(total) 首" : ""
        let subtitle: String = {
            switch playlist.kind {
            case .favorite: return ["我喜欢", countText].filter { !$0.isEmpty }.joined(separator: " · ")
            case .created: return countText.isEmpty ? "创建的歌单" : countText
            case .collected: return [countText, playlist.creator].filter { !$0.isEmpty }.joined(separator: " · ")
            }
        }()
        let playableText: String? = playableCount.map { info in
            info.complete ? "可听 \(info.count) 首" : "可听 \(info.count)+ 首"
        }
        Button(action: open) {
            HStack(spacing: 11) {
                PlaylistThumb(playlist: playlist, size: 42, radius: 8)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: playlist.name).font(.system(size: 13.5, weight: .medium))
                    if !subtitle.isEmpty {
                        Text(verbatim: subtitle).font(.system(size: 11.5)).foregroundStyle(LumenStyle.secondary)
                    }
                }.lineLimit(1).help(playlist.name)
                Spacer(minLength: 4)
                if let playableText {
                    Text(playableText)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(LumenStyle.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.primary.opacity(hovered ? 0.10 : 0.065), in: Capsule())
                        .fixedSize()
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hovered ? .secondary : .tertiary)
                    .padding(.trailing, 4)
            }
            .padding(.horizontal, 9).frame(height: 56)
            .background(hovered ? Color.primary.opacity(0.06) : .clear, in: LumenStyle.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .onHover { hovered = $0 }
        .accessibilityLabel(playableText.map { "\(playlist.name)，\($0)" } ?? playlist.name)
    }
}

private struct DeckIconButton: View {
    let symbol: String
    let size: CGFloat
    let frameSize: CGFloat
    var active: Bool = false
    var showDot: Bool = false
    var disabled: Bool = false
    let label: String
    let help: String
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .bottom) {
                Image(systemName: symbol)
                    .font(.system(size: size, weight: .medium))
                    .foregroundStyle(
                        active ? AnyShapeStyle(MusicTheme.rose)
                            : (hovered && !disabled ? AnyShapeStyle(.primary) : AnyShapeStyle(LumenStyle.secondary))
                    )
                    .frame(width: frameSize, height: frameSize)
                    .background(
                        hovered && !disabled ? Color.primary.opacity(0.09) : .clear,
                        in: Circle()
                    )
                if showDot {
                    Circle()
                        .fill(MusicTheme.rose)
                        .frame(width: 4, height: 4)
                        .offset(y: -1)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.36 : 1)
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .onHover { hovered = $0 }
        .accessibilityLabel(label)
        .help(help)
    }
}

private struct MusicScrubber: View {
    let elapsed: Double
    let duration: Double
    let disabled: Bool
    let onDragging: (Double) -> Void
    let onCommit: (Double) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var dragging = false

    private var ratio: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, elapsed / duration))
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let active = (hovered || dragging) && !disabled
            let barHeight: CGFloat = active ? 5.5 : 3.8
            let knobSize: CGFloat = dragging ? 11.5 : (hovered ? 10 : 0.01)
            let fillWidth = max(0, min(width, width * ratio))

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.15))
                    .frame(height: barHeight)
                Capsule()
                    .fill(MusicTheme.progressGradient)
                    .frame(width: fillWidth, height: barHeight)
                if !disabled {
                    Circle()
                        .fill(Color.white)
                        .frame(width: knobSize, height: knobSize)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                        .offset(x: max(0, min(width - knobSize, fillWidth - knobSize / 2)))
                        .opacity(active ? 1 : 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !disabled, duration > 0 else { return }
                        dragging = true
                        let progress = min(1, max(0, value.location.x / width))
                        onDragging(progress * duration)
                    }
                    .onEnded { value in
                        guard !disabled, duration > 0 else { dragging = false; return }
                        let progress = min(1, max(0, value.location.x / width))
                        dragging = false
                        onCommit(progress * duration)
                    }
            )
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: dragging)
        }
        .frame(height: 16)
        .onHover { hovered = $0 }
        .accessibilityElement()
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(musicTime(elapsed)) / \(musicTime(duration))")
        .accessibilityAdjustableAction { direction in
            guard !disabled, duration > 0 else { return }
            let delta: Double = direction == .increment ? 10 : -10
            onCommit(min(duration, max(0, elapsed + delta)))
        }
    }
}

private struct MusicDeck: View {
    let music: CloudMusicPlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var seeking: Double?
    @State private var playHovered = false

    private var vinyl: some View {
        ZStack {
            Circle()
                .fill(
                    AngularGradient(
                        colors: [
                            Color(white: 0.08), Color(white: 0.24), Color(white: 0.07),
                            Color(white: 0.06), Color(white: 0.22), Color(white: 0.08)
                        ],
                        center: .center
                    )
                )
            ForEach(0..<16) { n in
                Circle().stroke(.white.opacity(n.isMultiple(of: 3) ? 0.09 : 0.045), lineWidth: 0.8)
                    .padding(7 + CGFloat(n) * 3.4)
            }
            Circle()
                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
            Circle()
                .fill(MusicTheme.playGradient)
                .frame(width: 74, height: 74)
                .overlay(Circle().strokeBorder(.white.opacity(0.22), lineWidth: 0.8))
            CloudMusicGlyph(size: 46)
                .foregroundStyle(.white.opacity(0.95))
        }
    }

    private func badgeInfo(for song: CloudSong?) -> (text: String, tint: Color)? {
        if music.playing && !music.ready {
            return ("正在载入…", LumenStyle.secondary)
        }
        guard let song, music.current?.id == song.id else { return nil }
        if let note = music.playbackNote, !note.isEmpty {
            return (note, .orange)
        }
        if let quality = music.playingQualityLabel, !quality.isEmpty {
            return (quality, MusicTheme.isHighRes(quality) ? MusicTheme.gold : LumenStyle.accent)
        }
        return nil
    }

    private var miniLyric: String? {
        guard music.current != nil, let text = music.currentLyric?.text, !text.isEmpty else { return nil }
        return text
    }

    var body: some View {
        let song = music.current ?? music.library.first
        let badge = badgeInfo(for: song)
        let lyric = miniLyric
        let activeArtworkScale: CGFloat = (music.playing || song == nil || reduceMotion) ? 1.0 : 0.955

        VStack(spacing: 0) {
            Spacer(minLength: 14)

            Group {
                if let artwork = song?.artwork {
                    AsyncImage(url: artwork) { image in
                        image.resizable().scaledToFill()
                            .clipShape(LumenStyle.card)
                            .overlay(LumenStyle.card.strokeBorder(LumenStyle.rim.opacity(0.60), lineWidth: 0.9))
                    } placeholder: {
                        vinyl
                    }
                    .id(artwork)
                } else {
                    vinyl
                }
            }
            .frame(width: 180, height: 180)
            .shadow(color: .black.opacity(music.playing ? 0.42 : 0.28), radius: music.playing ? 18 : 11, y: 8)
            .scaleEffect(activeArtworkScale)
            .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.16), value: music.playing)
            .accessibilityHidden(true)

            Spacer(minLength: 14)

            Text(verbatim: song?.title ?? "网易云音乐")
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity)
                .help(song?.title ?? "")

            HStack(spacing: 6) {
                Text(verbatim: artistLine(for: song))
                    .font(.system(size: 12))
                    .foregroundStyle(LumenStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let badge {
                    Text(badge.text)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(badge.tint)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(badge.tint.opacity(0.15), in: Capsule())
                        .overlay(Capsule().strokeBorder(badge.tint.opacity(0.30), lineWidth: 0.6))
                        .fixedSize()
                }
            }
            .padding(.top, 5)

            Color.clear
                .frame(height: 17)
                .overlay {
                    if let lyric {
                        Text(verbatim: lyric)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity)
                            .help(lyric)
                            .id(lyric)
                            .transition(.push(from: .bottom))
                    }
                }
                .clipped()
                .animation(reduceMotion || lyric == nil ? nil : .smooth(duration: 0.24), value: lyric)
                .id(song?.id)
                .padding(.top, 5)

            progress.padding(.top, 8)

            HStack(spacing: 12) {
                DeckIconButton(
                    symbol: music.playMode.symbol,
                    size: 13, frameSize: 30,
                    active: music.playMode != .sequential,
                    showDot: music.playMode != .sequential,
                    label: "播放模式：\(music.playMode.title)",
                    help: "播放模式：\(music.playMode.title)（点击切换）",
                    action: music.cyclePlayMode
                )
                DeckIconButton(
                    symbol: "backward.end.fill",
                    size: 15, frameSize: 32,
                    disabled: !music.canSkip,
                    label: "上一首", help: "上一首  ⌘←",
                    action: { music.skip(-1) }
                )
                Button(action: music.toggle) {
                    Image(systemName: music.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .offset(x: music.playing ? 0 : 1.5)
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 46)
                        .background(MusicTheme.playGradient, in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(playHovered ? 0.34 : 0.20), lineWidth: 0.9))
                        .shadow(
                            color: MusicTheme.crimson.opacity(music.canToggle ? (playHovered ? 0.52 : 0.34) : 0),
                            radius: playHovered ? 12 : 8, y: 4
                        )
                        .scaleEffect(playHovered && music.canToggle && !reduceMotion ? 1.04 : 1)
                }
                .buttonStyle(.plain)
                .disabled(!music.canToggle)
                .opacity(music.canToggle ? 1 : 0.45)
                .animation(reduceMotion ? nil : LumenStyle.feedback, value: playHovered)
                .onHover { playHovered = $0 }
                .accessibilityLabel(music.playing ? "暂停" : "播放")
                .help("播放或暂停  ⌘↵")

                DeckIconButton(
                    symbol: "forward.end.fill",
                    size: 15, frameSize: 32,
                    disabled: !music.canSkip,
                    label: "下一首", help: "下一首  ⌘→",
                    action: { music.skip(1) }
                )
                if let song, music.canAddToPlaylist(song) {
                    AddToPlaylistMenu(music: music, song: song)
                } else {
                    Color.clear.frame(width: 28, height: 28)
                }
            }
            .padding(.top, 10).padding(.bottom, 20)
        }
        .padding(.horizontal, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            GeometryReader { proxy in
                ZStack {
                    LinearGradient(
                        colors: [
                            MusicTheme.crimson.opacity(0.16),
                            LumenStyle.coral.opacity(0.08),
                            LumenStyle.accent.opacity(0.07)
                        ],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                    if let artwork = song?.artwork {
                        AsyncImage(url: artwork) { image in
                            image.resizable().scaledToFill()
                                .frame(width: proxy.size.width, height: proxy.size.height)
                                .blur(radius: 42)
                                .opacity(0.24)
                                .scaleEffect(1.35)
                        } placeholder: {
                            EmptyView()
                        }
                        .id(artwork)
                    }
                    LinearGradient(
                        colors: [Color.black.opacity(0.10), Color.black.opacity(0.32)],
                        startPoint: .top, endPoint: .bottom
                    )
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
            }
            .allowsHitTesting(false)
        }
        .clipped()
    }

    private func artistLine(for song: CloudSong?) -> String {
        guard let song else { return "还没有选择歌曲" }
        if !song.artist.isEmpty { return song.artist }
        return song.album.isEmpty ? "网易云音乐" : song.album
    }

    private var progress: some View {
        TimelineView(.animation(minimumInterval: 0.4, paused: !music.visible || !music.playing)) { _ in
            let duration = music.duration
            let elapsed = seeking ?? music.position
            VStack(spacing: 2) {
                MusicScrubber(
                    elapsed: min(elapsed, duration),
                    duration: duration,
                    disabled: duration == 0,
                    onDragging: { seeking = $0 },
                    onCommit: { value in
                        seeking = nil
                        music.seek(value)
                    }
                )
                HStack {
                    Text(musicTime(elapsed))
                    Spacer()
                    Text(musicTime(duration))
                }
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
        }
    }
}
