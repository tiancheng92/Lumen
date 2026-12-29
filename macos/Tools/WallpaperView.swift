import SwiftUI

struct WallpaperView: PanelPage {
    unowned let panel: SearchPanel
    var pageTitle: String { Hit.wallpaper.title }
    var canRemember: Bool { false }
    private var flow: Wallpapers { panel.launcher.wallpapers }
    @State private var tab = "播放"
    @State private var workshop = false
    @State private var selectedScreen = ""
    @State private var search = ""
    @State private var category = "全部"

    private var libraryItems: [WallpaperItem] {
        var items = flow.settings.library
        if category == "收藏" {
            items = items.filter { flow.playback.favorites.contains($0.id) }
        } else if category == "最近使用" {
            let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            items = flow.playback.recent.compactMap { byID[$0] }
        } else if category != "全部" {
            items = items.filter { $0.kind.rawValue == category }
        }
        return search.isEmpty ? items : items.filter { $0.title.localizedCaseInsensitiveContains(search) }
    }

    private var display: WallpaperDisplay? {
        flow.displays.first { $0.id == selectedScreen } ?? flow.displays.first
    }

    func show(restoring: NSView?, opening: Bool) {
        let area = SearchPanel.pointerScreen?.visibleFrame ?? panel.frame
        let w = min(920, area.width - 24), h = min(600, area.height - 24)
        panel.displayTool(self, restoring: restoring,
                          in: NSRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h))
    }

    func lostFocus() {} // Keep the controls open while the user checks the desktop.

    func leave() -> Bool {
        flow.leave()
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                LumenBackButton(action: panel.back)
                Label(pageTitle, systemImage: "photo.on.rectangle.angled").font(.system(size: 17, weight: .semibold))
                LumenSegments(selection: workshop, spacing: 4) { group in
                    ForEach([false, true], id: \.self) { tab in
                        Button { workshop = tab } label: {
                            Text(tab ? "创意工坊" : "壁纸库").lumenSegment(selected: tab == workshop, in: group)
                        }.accessibilityAddTraits(tab == workshop ? .isSelected : [])
                    }
                }
                Spacer()
                if !workshop {
                    if flow.importing { ProgressView().controlSize(.small) }
                    Button("扫描工坊", action: flow.scanWorkshop).buttonStyle(LumenButton(.secondary))
                        .help("扫描 Steam、Mirage 和 Lumen 的本地创意工坊目录")
                    Button(action: choose) { Label("导入", systemImage: "plus") }.buttonStyle(LumenButton(.primary))
                }
            }.lumenPageHeader()
            Divider()
            if workshop {
                WallpaperWorkshop(steam: flow.steam, library: flow.settings.library, importing: flow.importing,
                                  activeIDs: Set(flow.displays.compactMap { $0.playing })) { url in
                    flow.importItems([url])
                }.padding(16)
            } else if let display {
                library(display, flow.plan(display))
            } else {
                Text("等待显示器连接").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(.system(size: 13)).buttonStyle(.plain)
        .onAppear { selectedScreen = flow.displays.first { $0.screen == panel.screen }?.id ?? "" }
    }

    private func library(_ display: WallpaperDisplay, _ plan: WallpaperPlan) -> some View {
        let items = libraryItems
        return VStack(spacing: 0) {
            HStack(spacing: 16) {
                VStack(spacing: 12) {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索壁纸", text: $search).textFieldStyle(.plain)
                        Picker("分类", selection: $category) {
                            ForEach(["全部", "收藏", "最近使用", "内置", "视频", "网页", "场景"], id: \.self) {
                                Text($0).tag($0)
                            }
                        }.labelsHidden().frame(width: 108)
                        Text("\(items.count) 项").foregroundStyle(.secondary)
                    }.padding(.horizontal, 11).frame(height: 32).lumenField()
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 224), spacing: 12)], spacing: 12) {
                            ForEach(items) { item in tile(item, display, plan) }
                            if items.isEmpty { Text("没有匹配的壁纸").foregroundStyle(.secondary) }
                            if search.isEmpty && category == "全部" {
                                Button(action: choose) {
                                    VStack(spacing: 9) {
                                        Image(systemName: "square.and.arrow.down").font(.title)
                                        Text("导入本地壁纸").fontWeight(.semibold)
                                        Text("视频、HTML 或作品目录").foregroundStyle(.secondary).font(.caption)
                                    }.frame(maxWidth: .infinity).frame(height: 172)
                                        .background(LumenStyle.cardSurface, in: LumenStyle.card)
                                        .overlay(LumenStyle.card.strokeBorder(.secondary.opacity(0.32), style: StrokeStyle(lineWidth: 1, dash: [5])))
                                }
                            }
                        }
                    }
                }.frame(maxWidth: .infinity)
                Divider()
                VStack(spacing: 12) {
                    let current = flow.settings.library.first { $0.id == plan.current }
                    let tabs = ["播放"] + (current == nil || current?.kind == .builtIn ? [] : ["画质"]) +
                        (display.fields.contains(where: { !$0.heading }) ? ["作品"] : []) + ["输出"]
                    Picker("壁纸选项", selection: $tab) {
                        ForEach(tabs, id: \.self) { Text($0).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented)
                        .onChange(of: tabs) { _, values in if !values.contains(tab) { tab = "播放" } }
                    ScrollView {
                        controls(display, plan)
                    }.id(tab)
                }.frame(width: 264)
            }.padding(16).frame(maxHeight: .infinity)
            if let warning = flow.message ?? display.error {
                LumenStatusBanner(message: warning).padding(.horizontal, 16).padding(.bottom, 8)
            }
            HStack {
                Image(systemName: "info.circle").foregroundStyle(LumenStyle.accent)
                Text(flow.settings.sharesDisplays
                     ? "点按封面应用到所有显示器。移出壁纸库会保留源文件。"
                     : "点按封面应用到当前显示器。移出壁纸库会保留源文件。").foregroundStyle(.secondary)
                Spacer()
                Text("Esc").lumenKey()
                Text("返回")
            }.font(.system(size: 12)).lumenFooter()
        }
    }

    private func tile(_ item: WallpaperItem, _ display: WallpaperDisplay, _ plan: WallpaperPlan) -> some View {
        let selected = plan.current == item.id
        let queued = plan.rotation.contains(item.id)
        let favorite = flow.playback.favorites.contains(item.id)
        return VStack(spacing: 5) {
            Button { apply(item, to: display) } label: {
                WallpaperPreview(item: item)
                    .overlay(alignment: .topLeading) {
                        Text(item.kind.rawValue).font(.caption).padding(.horizontal, 8).padding(.vertical, 4)
                            .foregroundStyle(.white).background(.black.opacity(0.55), in: Capsule()).padding(9)
                    }
                    .overlay(alignment: .topTrailing) {
                        if selected {
                            Image(systemName: "checkmark.circle.fill").font(.title2)
                                .symbolRenderingMode(.palette).foregroundStyle(.white, LumenStyle.primary).padding(8)
                        }
                    }
            }.accessibilityLabel("应用 \(item.title)")
                .help(flow.settings.sharesDisplays ? "应用到所有显示器" : "应用到 \(display.screen.localizedName)")
            HStack(spacing: 6) {
                Text(verbatim: item.title).fontWeight(.medium).lineLimit(1).help(item.title)
                Spacer(minLength: 0)
                Button { flow.toggleFavorite(item) } label: {
                    Image(systemName: favorite ? "star.fill" : "star")
                        .foregroundStyle(favorite ? Color.yellow : LumenStyle.secondary)
                        .frame(width: 24, height: 28).contentShape(Rectangle())
                }.help(favorite ? "取消收藏" : "收藏").accessibilityLabel(favorite ? "取消收藏" : "收藏")
                Button { apply(item, to: display, queue: true) } label: {
                    Image(systemName: queued ? "checkmark.circle.fill" : "plus.circle")
                        .foregroundStyle(queued ? LumenStyle.mint : LumenStyle.secondary)
                        .frame(width: 24, height: 28).contentShape(Rectangle())
                }.help(queued ? "移出轮播" : "加入轮播").accessibilityLabel(queued ? "移出轮播" : "加入轮播")
                if item.kind != .builtIn {
                    Menu {
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.id)]) }
                        Button("移出壁纸库") { flow.remove(item) }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
                }
            }.padding(.horizontal, 10).padding(.bottom, 5)
        }.lumenCard().clipShape(LumenStyle.card)
            .overlay(LumenStyle.card.strokeBorder(selected ? LumenStyle.accent : .clear, lineWidth: 2))
    }

    @ViewBuilder private func controls(_ display: WallpaperDisplay, _ plan: WallpaperPlan) -> some View {
        let current = flow.settings.library.first { $0.id == plan.current }
        VStack(alignment: .leading, spacing: 13) {
            Picker("显示器", selection: Binding(get: { display.id }, set: { selectedScreen = $0 })) {
                ForEach(Array(flow.displays.enumerated()), id: \.element.id) { index, screen in
                    Text("\(index + 1) · \(screen.screen.localizedName)").tag(screen.id)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Toggle("多屏共用", isOn: Binding(get: { flow.settings.sharesDisplays }, set: {
                    flow.shareDisplays($0, from: display)
                })).toggleStyle(.checkbox)
                Text(flow.settings.sharesDisplays
                     ? "各屏单独设置渲染分辨率。取消勾选后恢复各屏原有设置。"
                     : "让所有显示器使用本屏的壁纸和设置，渲染分辨率除外。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 12) {
                Label(display.loading ? "正在加载" : current == nil ? "使用系统桌面" :
                        display.error != nil && display.player == nil ? "播放中断" :
                        plan.paused ? "已暂停" : display.covered ? "节能暂停" : "正在播放", systemImage: "display")
                    .font(.caption).foregroundStyle(LumenStyle.secondary)
                Text(verbatim: current?.title ?? "未应用动态壁纸").font(.headline).lineLimit(2)
                HStack {
                    if display.error != nil && display.player == nil {
                        Button("重试") { flow.retry(display) }
                    } else {
                        Button(plan.paused ? "继续" : "暂停") { flow.edit(display) { $0.paused.toggle() } }
                            .disabled(display.loading)
                    }
                    Button("停止") { flow.edit(display) { $0.select(nil) } }
                    Spacer()
                    if display.loading { ProgressView().controlSize(.small) }
                }.buttonStyle(LumenButton(.secondary)).disabled(current == nil)
            }.padding(14).lumenCard()
            if tab == "播放" {
                if current?.id == WallpaperItem.aurora.id {
                    Picker("帧率上限", selection: Binding(get: { plan.frameRateLimit }, set: { value in
                        flow.edit(display) { $0.frameRateLimit = value }
                    })) {
                        ForEach(WallpaperPlan.frameRateLimits, id: \.self) { Text("\($0) FPS").tag($0) }
                    }.help("仅影响极光时钟，实际帧率受各显示器刷新率限制。")
                }
                Toggle("智能暂停", isOn: Binding(get: { plan.smartPause }, set: { value in flow.edit(display) { $0.smartPause = value } }))
                Text("窗口覆盖达到 90%、显示器休眠或进入低电量模式时暂停。").font(.caption).foregroundStyle(.secondary)
                if let current, current.kind != .video {
                    Toggle("音乐频谱", isOn: Binding(get: { plan.spectrum }, set: { value in flow.edit(display) { $0.spectrum = value } }))
                    if plan.spectrum && WallpaperAudio.shared.unavailable {
                        Text("系统音频采集暂不可用，请检查录音权限。").font(.caption).foregroundStyle(.orange)
                    } else {
                        Text("需授权系统音频采集，作品仅接收频谱数值。").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let current, current.id == display.playing, current.needsTrust {
                    Toggle("共享正在播放的媒体", isOn: Binding(get: { plan.options(current.id, current.kind).media }, set: { value in
                        flow.edit(display) { $0.rendering[current.id, default: .defaults(current.kind)].media = value }
                    })).help("向此作品提供曲名、艺术家、封面和进度。")
                    if current.kind == .scene {
                        Toggle("壁纸声音", isOn: Binding(get: { plan.audibleScenes.contains(current.id) }, set: { enabled in
                            flow.edit(display) { plan in
                                if enabled { plan.audibleScenes.insert(current.id) }
                                else { plan.audibleScenes.remove(current.id) }
                            }
                        }))
                    }
                }
                Divider()
                HStack {
                    Text("轮播 · \(plan.rotation.count) 项").fontWeight(.semibold)
                    Spacer()
                    Button("下一张") {
                        if let next = plan.next { flow.edit(display) { $0.select(next) } }
                    }.buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        .disabled(plan.next == nil || display.loading)
                }
                Picker("间隔", selection: Binding(get: { plan.minutes }, set: { value in flow.edit(display) { $0.minutes = value } })) {
                    Text("关闭").tag(0)
                    ForEach([1, 5, 15, 30, 60, 120], id: \.self) { m in Text("\(m) 分钟").tag(m) }
                }
                Text("点按 + 加入至少两张壁纸，应用其中一张后按顺序轮播。暂停时保留剩余时间。").font(.caption).foregroundStyle(.secondary)
            } else if tab == "输出" {
                WallpaperOutputControls(flow: flow, display: display, item: current, panel: panel)
            } else if let current, current.id == display.playing {
                VStack(alignment: .leading, spacing: 12) {
                    WallpaperPresetControls(flow: flow, display: display, item: current, panel: panel)
                    Divider()
                    if tab == "画质" {
                        WallpaperRenderControls(flow: flow, display: display, item: current, panel: panel)
                    } else {
                        WallpaperPropertyControls(flow: flow, display: display, item: current.id, panel: panel)
                    }
                }.id(current.id).disabled(display.loading)
            } else {
                Text("请先应用一张壁纸。").foregroundStyle(.secondary)
            }
        }.toggleStyle(.switch).controlSize(.small).padding(.trailing, 4)
    }

    private func apply(_ item: WallpaperItem, to display: WallpaperDisplay, queue: Bool = false) {
        let proceed = {
            flow.edit(display, trusting: item) { plan in
                if !queue { plan.select(item.id) }
                else if plan.rotation.contains(item.id) { plan.rotation.removeAll { $0 == item.id } }
                else { plan.rotation.append(item.id) }
            }
        }
        guard item.needsTrust, !flow.settings.trusted.contains(item.id) else { proceed(); return }
        let alert = NSAlert()
        alert.messageText = "信任并运行「\(item.title)」？"
        alert.informativeText = item.kind == .web
            ? "该网页可运行脚本并读取作品目录中的网页和媒体资源。只添加你信任的作品。"
            : "内置场景渲染器会运行作品中的脚本。只添加你信任的作品。"
        alert.addButton(withTitle: "信任并继续")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: panel) { result in
            if result == .alertFirstButtonReturn { proceed() }
        }
    }

    private func choose() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = true
        picker.prompt = "导入"
        picker.message = "选择本地视频、HTML、scene.pkg、scene.json 或包含 project.json 的目录"
        picker.beginSheetModal(for: panel) { result in
            guard result == .OK else { return }
            search = ""
            flow.importItems(picker.urls)
        }
    }
}
