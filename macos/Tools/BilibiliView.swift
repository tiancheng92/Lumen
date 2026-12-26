import SwiftUI

struct BilibiliIcon: View {
    var body: some View {
        Path { path in
            path.addRoundedRect(in: CGRect(x: 4, y: 7.5, width: 16, height: 12), cornerSize: CGSize(width: 3, height: 3))
            for x: CGFloat in [9, 15] {
                path.move(to: CGPoint(x: x, y: 12))
                path.addLine(to: CGPoint(x: x, y: 15))
                path.move(to: CGPoint(x: x, y: 7.5))
                path.addLine(to: CGPoint(x: x == 9 ? 6.5 : 17.5, y: 4.5))
            }
        }
        .stroke(.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
        .frame(width: 24, height: 24)
        .background(Color(red: 0, green: 0.62, blue: 0.88).gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
    }
}

struct BilibiliView: PanelPage {
    let flow: BilibiliFlow
    unowned let panel: SearchPanel
    var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var pageTitle: String { Hit.bilibili.title }

    func show(restoring: NSView?, opening: Bool) {
        if flow.videos.isEmpty && flow.error == nil { flow.refresh() }
        panel.displayTool(self, restoring: restoring)
    }

    func leave() -> Bool {
        flow.cancel()
        return true
    }

    private func open(_ video: BilibiliVideo) {
        guard let index = flow.videos.firstIndex(where: { $0.id == video.id }) else { return }
        flow.index = index
        if openURL(video.url) { panel.dismiss() }
        else { flow.error = "无法在默认浏览器中打开视频。" }
    }

    func handle(_ event: NSEvent, equivalent: Bool) -> Bool {
        if navigate(event, equivalent: equivalent) { return true }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if equivalent, flags == .command, event.keyCode == 15 {
            if !event.isARepeat, flow.task == nil || flow.qrCode != nil { flow.refresh() }
            return true
        }
        guard !equivalent, flags.isEmpty else { return false }
        switch event.keyCode {
        case 48:
            if !event.isARepeat { flow.select(flow.tab == .popular ? .recommended : .popular) }
        case 123: flow.select(.popular)
        case 124: flow.select(.recommended)
        case 125, 126:
            let count = flow.videos.count
            if count > 0 { flow.index = (flow.index + (event.keyCode == 125 ? 1 : -1) + count) % count }
        case 36, 76:
            if !event.isARepeat, let video = flow.selected { open(video) }
            else if !event.isARepeat, flow.needsRelogin { flow.relogin() }
            else if !event.isARepeat, flow.task == nil { flow.refresh() }
        default: return false
        }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                if flow.videos.isEmpty { placeholder }
                else { list }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(PageMotion(depth: 1, panel: panel))
            footer.lumenFooter()
        }
        .font(.system(size: 13)).buttonStyle(.plain)
        .onReceive(DistributedNotificationCenter.default().publisher(for: SessionActivity.locked)) { _ in flow.cancel() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            LumenBackButton(action: panel.back)
            Label {
                Text(pageTitle).font(.system(size: 17, weight: .semibold))
            } icon: {
                BilibiliIcon()
            }.padding(.trailing, 8)
            LumenSegments(selection: flow.tab, spacing: 4) { group in
                ForEach(BilibiliFlow.Tab.allCases, id: \.self) { tab in
                    Button { flow.select(tab) } label: {
                        Text(tab.rawValue).lumenSegment(selected: tab == flow.tab, in: group)
                    }.accessibilityAddTraits(tab == flow.tab ? .isSelected : [])
                }
            }
            Spacer()
            if let name = flow.accountName {
                Text(verbatim: name).lineLimit(1).foregroundStyle(LumenStyle.secondary).help(name)
            }
            if flow.hasSession {
                Button("退出登录", action: flow.logout).buttonStyle(LumenButton(.secondary))
            }
            if !flow.videos.isEmpty {
                Button(action: flow.refresh) {
                    Label("换一批", systemImage: "arrow.clockwise")
                }.buttonStyle(LumenButton(.secondary)).disabled(flow.task != nil).help("换一批  ⌘R")
            }
        }
        .lumenPageHeader()
    }

    private var placeholder: some View {
        VStack(spacing: 14) {
            if let code = flow.qrCode {
                Image(decorative: code, scale: 1).interpolation(.none).resizable()
                    .frame(width: 168, height: 168).padding(12)
                    .background(.white, in: LumenStyle.card)
                    .shadow(color: .black.opacity(0.24), radius: 14, y: 6)
                    .accessibilityLabel("B 站登录二维码")
                HStack(spacing: 6) {
                    Circle().fill(flow.scanned ? LumenStyle.mint : LumenStyle.amber).frame(width: 6, height: 6)
                    Text(flow.scanned ? "已扫码，请在手机上确认登录" : "使用哔哩哔哩 App 扫码登录")
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(.primary.opacity(0.06), in: Capsule())
                Text("登录后即可查看你的首页推荐").font(.system(size: 12.5)).foregroundStyle(LumenStyle.secondary)
                Button("重新获取二维码", action: flow.refresh)
                    .buttonStyle(LumenButton(.secondary))
            } else if flow.task != nil {
                LumenEmptyState(symbol: "play.tv", title: "正在加载…", loading: true)
            } else {
                LumenEmptyState(
                    symbol: flow.error == nil ? "qrcode" : "exclamationmark.triangle.fill",
                    tint: flow.error == nil ? LumenStyle.accent : LumenStyle.amber,
                    title: flow.error ?? "登录 B 站，查看你的首页推荐"
                ) {
                    if flow.needsRelogin {
                        Button("重新扫码登录", action: flow.relogin)
                            .buttonStyle(LumenButton(.primary)).padding(.top, 4)
                    } else {
                        Button(flow.error == nil ? "扫码登录" : "重试", action: flow.refresh)
                            .buttonStyle(LumenButton(.primary)).padding(.top, 4)
                    }
                }
            }
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(flow.videos.enumerated()), id: \.element.id) { index, video in
                        Button { open(video) } label: {
                            BilibiliRow(video: video, selected: index == flow.index)
                        }
                        .accessibilityAddTraits(index == flow.index ? .isSelected : [])
                        .help(video.title).id(video.id)
                    }
                }.padding(8)
            }
            .onChange(of: flow.selected?.id, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if let error = flow.error, !flow.videos.isEmpty {
                Text(error).lineLimit(1).foregroundStyle(LumenStyle.coral).help(error)
            } else if flow.tab == .recommended && !flow.hasSession {
                Label("登录状态加密保存在本机 SQLite 中", systemImage: "lock.shield")
            } else {
                Text("Tab").lumenKey()
                Text("切换列表")
                if !flow.videos.isEmpty {
                    Text("↑").lumenKey().padding(.leading, 8)
                    Text("↓").lumenKey()
                    Text("选择视频")
                }
            }
            Spacer(minLength: 8)
            if let video = flow.selected {
                if flow.task != nil { ProgressView().controlSize(.small) }
                Text("\(flow.index + 1) / \(flow.videos.count)").monospacedDigit().padding(.trailing, 6)
                Button { open(video) } label: {
                    HStack { Text("在默认浏览器中打开"); Text("↵").lumenKey() }
                }.buttonStyle(LumenButton(.primary))
            } else {
                Text("Esc").lumenKey()
                Text("返回")
            }
        }.foregroundStyle(LumenStyle.secondary)
    }
}

private struct BilibiliRow: View {
    let video: BilibiliVideo
    let selected: Bool
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 13) {
            ZStack(alignment: .bottomTrailing) {
                AsyncImage(url: video.cover) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    ZStack { Color.primary.opacity(0.06); Image(systemName: "play.tv").foregroundStyle(.secondary) }
                }.frame(width: 96, height: 54).clipped()
                Text(video.duration).font(.system(size: 10, weight: .medium)).monospacedDigit()
                    .foregroundStyle(.white).padding(.horizontal, 4).padding(.vertical, 2)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4)).padding(4)
            }.clipShape(LumenStyle.control)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: video.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                HStack(spacing: 14) {
                    if !video.author.isEmpty { Label(video.author, systemImage: "person") }
                    Label("\(video.views) 播放", systemImage: "play.rectangle")
                }.font(.system(size: 12)).foregroundStyle(LumenStyle.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "arrow.up.right").foregroundStyle(LumenStyle.accent)
                .opacity(selected || hovered ? 1 : 0).accessibilityHidden(true)
        }
        .padding(.horizontal, 12).frame(height: 68)
        .lumenRow(selected: selected, accentBar: true)
        .onHover { hovered = $0 }
    }
}
