import SwiftUI

extension ClipKind {
    var tint: Color {
        switch self {
        case .text: Color(red: 0.19, green: 0.40, blue: 0.76)
        case .image: Color(red: 0.16, green: 0.48, blue: 0.89)
        case .link: Color(red: 0.92, green: 0.41, blue: 0.17)
        case .files: Color(red: 0.17, green: 0.55, blue: 0.69)
        case .pdf: Color(red: 0.84, green: 0.29, blue: 0.27)
        case .email: Color(red: 0.83, green: 0.29, blue: 0.50)
        case .color: Color(red: 0.10, green: 0.58, blue: 0.48)
        }
    }

    var cardHeader: LinearGradient {
        LinearGradient(colors: [tint.opacity(0.86), tint.opacity(0.53)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct ClipboardView: View {
    @Bindable var history: ClipboardHistory
    unowned let panel: SearchPanel
    @FocusState private var focused: Bool
    private var cards: Bool { history.style == .cards }
    private var rowIDs: [UUID] { history.browsing ? history.resultIDs : history.initialPageIDs }
    private var selection: ClipSummary? { history.browsing ? history.displayedSelection : Clip.layoutSample }

    var body: some View {
        VStack(spacing: 0) {
            toolbar.background(WindowDragArea())
            Divider()
            ZStack {
                if history.loading && history.results.isEmpty {
                    ProgressView("正在加载剪贴板历史…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if history.results.isEmpty && history.searching {
                    ProgressView("正在搜索…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if history.browsing && history.results.isEmpty { empty }
                else if cards { timeline }
                else { split }
            }
            .allowsHitTesting(!history.searching)
            .accessibilityHidden(history.searching && !history.results.isEmpty)
            .pageSlide(from: .trailing)
            footer.lumenFooter()
                .disabled(history.searching)
        }
        .lumenPanel(panel.launcher.appearance)
        .allowsHitTesting(history.browsing)
        .accessibilityHidden(!history.browsing)
        .onChange(of: history.browsing, initial: true) { _, browsing in focused = browsing }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            if history.browsing && panel.canGoBackToSearch {
                LumenBackButton { panel.back() }
            }
            Image(systemName: "clipboard").font(.system(size: 18, weight: .medium))
                .foregroundStyle(LumenStyle.spectrum).frame(width: 22).accessibilityHidden(true).allowsHitTesting(false)
            TextField("搜索内容、图片文字或来源应用", text: $history.query)
                .textFieldStyle(.plain).font(.system(size: cards ? 17 : 19)).focused($focused)
                .accessibilityLabel("搜索剪贴板历史").frame(minWidth: 100)
            LumenSegments(selection: history.pinnedOnly, spacing: 2) { filters in
                ForEach([false, true], id: \.self) { pins in
                    let active = pins == history.pinnedOnly
                    Button { history.pinnedOnly = pins; focused = true } label: {
                        Label(pins ? "置顶" : "历史", systemImage: pins ? "pin.fill" : "clock")
                            .lumenSegment(selected: active, in: filters)
                    }
                }
            }
            Menu {
                Button("全部类型") { history.kind = nil }
                Divider()
                ForEach(ClipKind.allCases, id: \.self) { kind in
                    Button { history.kind = kind } label: { Label(kind.title, systemImage: kind.symbol) }
                }
            } label: { Text(history.kind?.title ?? "全部类型") }
                .frame(width: 93).menuStyle(.borderlessButton)
                .tint(LumenStyle.ink)
                .padding(.horizontal, 8).frame(height: 28)
                .background(Color.primary.opacity(0.065), in: LumenStyle.control)
                .overlay(LumenStyle.control.strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.7))
            Divider().frame(height: 18)
            Button {
                panel.updateClipboard { try history.setStyle(cards ? .list : .cards) }
                panel.displayHistory()
            } label: {
                Image(systemName: cards ? "list.bullet.rectangle" : "rectangle.split.3x1")
                    .font(.system(size: 15, weight: .medium)).frame(width: 30, height: 30)
            }
            .buttonStyle(LumenButton(.icon))
            .disabled(history.cleaning)
            .accessibilityLabel(cards ? "切换到 Raycast 列表" : "切换到 Paste 卡片")
            .help(cards ? "切换到 Raycast 列表" : "切换到 Paste 卡片")
            Button { panel.launcher.showSettings(.clipboard) } label: {
                Image(systemName: "gearshape").font(.system(size: 14, weight: .medium)).frame(width: 30, height: 30)
            }
            .buttonStyle(LumenButton(.icon))
            .help("剪贴板设置  ⌘,").accessibilityLabel("剪贴板设置")
        }
        .buttonStyle(.plain).font(.system(size: 13, weight: .medium))
        .padding(.leading, 16).padding(.trailing, 16).frame(height: cards ? 56 : 61)
    }

    private var emptyTitle: String {
        if history.clips.isEmpty { return history.enabled ? "等待下一次复制" : "开启剪贴板历史" }
        if history.pinnedOnly && history.clips.first?.pinned == false { return "还没有置顶记录" }
        if !history.query.isEmpty && !history.indexingIDs.isEmpty { return "正在提取文字，结果将自动更新" }
        return "没有符合条件的记录"
    }

    private var empty: some View {
        let first = history.clips.isEmpty
        return LumenEmptyState(
            symbol: first ? "clipboard" : "magnifyingglass",
            tint: first ? LumenStyle.accent : LumenStyle.secondary,
            title: emptyTitle,
            subtitle: first
                ? (history.enabled ? "复制文字、图片或文件后，就可以在这里查找和复用。" : "从开启时开始记录，内容加密保存在本机。可随时暂停或清空。")
                : nil
        ) {
            if first {
                if !history.enabled {
                    Button { panel.updateClipboard { try history.setEnabled(true) } } label: {
                        Text("开启记录")
                    }.buttonStyle(LumenButton(.primary)).controlSize(.large).padding(.top, 4)
                }
            } else {
                Button("查看全部历史") { history.query = ""; history.kind = nil; history.pinnedOnly = false }
                    .buttonStyle(LumenButton(.primary)).padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func listRow(_ item: ClipSummary) -> some View {
        let selected = history.selectedID == item.id
        return HStack(spacing: 11) {
            if item.kind == .image || item.kind == .color {
                ClipContent(clip: item, history: history, presentation: .icon)
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            } else {
                Image(systemName: item.kind.symbol)
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(item.kind.cardHeader)
                    .background(LumenStyle.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.title).font(.system(size: 14, weight: .medium))
                Text("\(item.source)  ·  \(item.date.formatted(.relative(presentation: .named)))")
                    .font(.system(size: 11.5)).foregroundStyle(LumenStyle.secondary)
            }.lineLimit(1)
            Spacer(minLength: 5)
            if item.pinned { Image(systemName: "pin.fill").foregroundStyle(.tint) }
        }
        .padding(.horizontal, 9).frame(height: 48)
        .lumenRow(selected: selected, accentBar: true)
        .modifier(ClipActions(clip: item, panel: panel, history: history))
    }

    private var split: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rowIDs, id: \.self) { id in
                            ZStack {
                                if let item = history.browsing ? history.results.first(where: { $0.id == id }) : Clip.layoutSample {
                                    listRow(item)
                                }
                            }
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .onAppear { history.loadMore(ifNear: id) }
                        }
                    }.padding(8)
                }
                .onChange(of: history.selectedID, initial: true) { _, id in if let id { proxy.scrollTo(id) } }
            }.frame(width: 333)
            Divider()
            if let item = selection {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Label(item.kind.title, systemImage: item.kind.symbol).foregroundStyle(LumenStyle.secondary)
                        Spacer()
                        if item.kind == .image {
                            Button { panel.openCutout(item) } label: {
                                Label("一键抠图", systemImage: "wand.and.stars")
                            }
                            .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                            .help("使用 Vision 分离主体并去除背景")
                        } else if !item.text.isEmpty && item.kind != .files && item.kind != .color {
                            Button { panel.redact(item, copy: false) } label: {
                                Label("隐私脱敏", systemImage: "eye.slash")
                            }
                            .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                            .help("脱敏敏感信息并预览")
                        }
                        if item.pinned { Label("已置顶", systemImage: "pin.fill").foregroundStyle(.secondary) }
                    }.font(.system(size: 13, weight: .medium))
                    ClipContent(clip: item, history: history, presentation: .preview).id(item.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if !item.searchDetails.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(item.kind == .image ? "图片文字" : "提取文字", systemImage: "text.viewfinder")
                                .foregroundStyle(.tint)
                            ScrollView {
                                Text(verbatim: item.searchDetails).textSelection(.enabled)
                                    .font(.system(size: 13)).lineSpacing(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.frame(height: 63).id(item.id)
                        }
                    }
                    Divider()
                    LabeledContent("来源应用") {
                        AppIcon(clip: item, size: 18)
                        Text(item.source)
                    }
                    LabeledContent("记录时间", value: item.date.formatted(date: .abbreviated, time: .standard))
                    LabeledContent("数据大小", value: ByteCountFormatter.string(fromByteCount: Int64(item.byteCount), countStyle: .file))
                }
                .font(.system(size: 12)).padding(22).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var timeline: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 16) {
                    ForEach(rowIDs, id: \.self) { id in
                        ZStack {
                            if let index = history.browsing ? history.results.firstIndex(where: { $0.id == id })
                                                            : history.clips.firstIndex(where: { $0.id == id }) {
                                ClipCard(clip: history.browsing ? history.results[index] : Clip.layoutSample,
                                         position: history.browsing ? history.resultOffset + index : index,
                                         selected: history.browsing ? history.selectedID == id : index == 0,
                                         history: history, panel: panel).equatable()
                            }
                        }
                        .frame(width: 232, height: 208)
                        .onAppear { history.loadMore(ifNear: id) }
                    }
                }.padding(.horizontal, 23).frame(maxHeight: .infinity)
            }
            .onChange(of: history.selectedID, initial: true) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }

    private var footer: some View {
        HStack(spacing: 15) {
            if let error = history.error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange).help(error)
            } else if history.loading {
                Label("正在加载历史…", systemImage: "clock").foregroundStyle(.secondary)
            } else if history.cleaning {
                Label("正在清理历史…", systemImage: "clock").foregroundStyle(.secondary)
            } else if history.searching {
                Label("正在搜索…", systemImage: "magnifyingglass").foregroundStyle(.secondary)
            } else {
                Button { panel.updateClipboard { try history.setEnabled(!history.enabled) } } label: {
                    Label(history.enabled ? "\(history.resultCount) 条记录" : "已暂停", systemImage: history.enabled ? "clock.arrow.circlepath" : "pause.circle")
                        .foregroundStyle(history.enabled ? Color.secondary : Color.orange)
                }.help(history.enabled ? "暂停记录" : "恢复记录")
            }
            if history.hasLegacyClips {
                Button("迁移旧记录…") { panel.launcher.showSettings(.clipboard) }
                    .foregroundStyle(.tint).help("前往剪贴板设置迁移旧版历史")
            }
            if !history.indexingIDs.isEmpty && history.enabled {
                Label("正在提取文字", systemImage: "text.viewfinder").foregroundStyle(.tint)
            }
            Spacer(minLength: 4)
            if let item = selection {
                let canPaste = panel.canPaste
                Button { panel.updateClipboard { try history.pin(item) } } label: {
                    Label(item.pinned ? "取消置顶" : "置顶", systemImage: item.pinned ? "pin.slash" : "pin")
                }
                .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                .help("⌘ .")
                Button { panel.updateClipboard { try history.delete(item) } } label: {
                    Image(systemName: "trash").frame(width: 26, height: 26)
                }
                .buttonStyle(LumenButton(.icon)).controlSize(.small)
                .help("删除记录  ⌘⌫").accessibilityLabel("删除记录")
                HStack(spacing: 10) {
                    Button { panel.use(item) } label: {
                        HStack(spacing: 6) {
                            Text(canPaste ? "粘贴" : "复制")
                            Text("↵").lumenKey()
                        }
                    }
                    .buttonStyle(LumenButton(.primary))
                    .help(canPaste ? "粘贴到原应用" : "复制后，在目标应用中按 ⌘V 粘贴")
                    if canPaste {
                        Button { panel.use(item, copyOnly: true) } label: {
                            HStack(spacing: 3) {
                                Text("复制").padding(.trailing, 4)
                                Text("⌘").lumenKey()
                                Text("↵").lumenKey()
                            }
                        }.buttonStyle(LumenButton(.secondary))
                    }
                }
                .fontWeight(.medium)
            }
        }
        .lineLimit(1).buttonStyle(.plain).font(.system(size: 12.5)).foregroundStyle(LumenStyle.secondary)
    }
}

private struct ClipCard: View, Equatable {
    let clip: ClipSummary
    let position: Int
    let selected: Bool
    let history: ClipboardHistory
    unowned let panel: SearchPanel

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.panel === rhs.panel && lhs.position == rhs.position && lhs.selected == rhs.selected && lhs.clip == rhs.clip
    }

    var body: some View {
        let tint = clip.kind.tint
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                AppIcon(clip: clip, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(clip.kind.title).font(.system(size: 15, weight: .bold))
                    Text("\(clip.source) · \(clip.date.formatted(.relative(presentation: .named)))")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.92))
                }.lineLimit(1)
                Spacer(minLength: 0)
                if clip.pinned { Image(systemName: "pin.fill") }
            }
            .padding(.horizontal, 13).frame(height: 56)
            .foregroundStyle(.white)
            .background(clip.kind.cardHeader)
            .background(LumenStyle.surface)
            ClipContent(clip: clip, history: history, presentation: .card)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                if !clip.searchDetails.isEmpty {
                    Image(systemName: "text.viewfinder")
                    Text(verbatim: String(clip.searchDetails.prefix(64))).lineLimit(1)
                } else {
                    Text(clip.kind == .image || clip.kind == .color ? clip.title : ByteCountFormatter.string(fromByteCount: Int64(clip.byteCount), countStyle: .file))
                }
                Spacer()
                if position < 9 { Text("⌘ \(position + 1)").fontWeight(.semibold).lumenKey().fixedSize() }
            }
            .font(.system(size: 11)).foregroundStyle(LumenStyle.secondary)
            .padding(.horizontal, 14).frame(height: 28)
            .background(tint.opacity(0.09))
        }
        .frame(width: 232, height: 208)
        .background(LumenStyle.cardSurface).clipShape(LumenStyle.card)
        .overlay(LumenStyle.card.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6))
        .overlay {
            if selected {
                LumenStyle.card.inset(by: -4).stroke(LumenStyle.spectrum, lineWidth: 2.5)
                    .shadow(color: LumenStyle.accent.opacity(0.54), radius: 5)
            }
        }
        .modifier(ClipActions(clip: clip, panel: panel, history: history))
    }
}

private struct ClipActions: ViewModifier {
    let clip: ClipSummary
    unowned let panel: SearchPanel
    let history: ClipboardHistory

    func body(content: Content) -> some View {
        content.contentShape(Rectangle())
            .onTapGesture(count: 2) { panel.use(clip) }
            .onTapGesture { history.selectedID = clip.id }
            .contextMenu {
                let canPaste = panel.canPaste
                if canPaste { Button("粘贴") { panel.use(clip) } }
                Button("复制") { panel.use(clip, copyOnly: true) }
                if !clip.text.isEmpty {
                    Button(canPaste ? "粘贴为纯文本" : "复制为纯文本") { panel.use(clip, plain: true) }
                    if clip.kind != .files && clip.kind != .image && clip.kind != .color {
                        Button("脱敏后复制") { panel.redact(clip, copy: true) }
                        Button("隐私脱敏预览…") { panel.redact(clip, copy: false) }
                    }
                }
                if clip.kind == .image {
                    Button("一键抠图去背景…") { panel.openCutout(clip) }
                }
                Divider()
                Button(clip.pinned ? "取消置顶" : "置顶") { panel.updateClipboard { try history.pin(clip) } }
                Button("删除记录", role: .destructive) { panel.updateClipboard { try history.delete(clip) } }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(history.selectedID == clip.id ? [.isSelected, .isButton] : .isButton)
            .accessibilityAction { panel.use(clip) }
    }
}

private struct AppIcon: View {
    let clip: ClipSummary
    let size: CGFloat
    var body: some View {
        if let id = clip.bundleID, let icon = Applications.icon(bundleID: id) {
            Image(nsImage: icon).resizable().frame(width: size, height: size)
        } else {
            Image(systemName: clip.kind.symbol).frame(width: size, height: size)
        }
    }
}

extension ClipSummary {
    func previewLanguage(fullText: String? = nil) -> String? {
        let value = fullText ?? text
        guard kind == .text, !value.isEmpty, value.utf8.count <= CodeHighlight.byteLimit else { return nil }
        return CodeHighlight.language(for: value, truncated: fullText == nil && truncated)
    }
}

private struct ClipContent: View {
    enum Presentation: Int { case icon = 96, card = 480, preview = 1000 }

    let clip: ClipSummary
    let history: ClipboardHistory
    let presentation: Presentation
    @State private var thumbnail: CGImage?
    @State private var fullText: String?
    @State private var language: String?

    var body: some View {
        if clip.kind == .image {
            ZStack {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
                } else { Image(systemName: "photo") }
            }
            .task(id: clip.id) {
                let image = await history.thumbnail(for: clip.id, maxPixelSize: presentation.rawValue)
                guard !Task.isCancelled else { return }
                thumbnail = image
            }
            .onDisappear { thumbnail = nil }
        } else if let color = clip.swatch {
            Color(nsColor: color).overlay {
                if presentation == .preview {
                    Text(clip.text).foregroundStyle(.white).font(.system(size: 22, weight: .medium, design: .monospaced))
                        .padding(10).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        } else if clip.text.isEmpty {
            Label(clip.title, systemImage: clip.kind.symbol).foregroundStyle(clip.kind.tint)
        } else if presentation == .card && clip.kind == .files {
            VStack(spacing: 10) {
                Image(systemName: "doc.fill").font(.system(size: 39)).foregroundStyle(clip.kind.tint.gradient)
                Text(verbatim: clip.title).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(LumenStyle.ink).lineLimit(2).truncationMode(.middle)
            }.padding(.horizontal, 14)
        } else {
            ZStack(alignment: .topLeading) {
                if let language {
                    if presentation == .card {
                        CodePreview(text: clip.text, language: language, compact: true)
                            .allowsHitTesting(false).clipped()
                    } else {
                        CodePreview(text: fullText ?? clip.text, language: language)
                    }
                } else if presentation == .card {
                    Text(verbatim: clip.text).font(.system(size: 15))
                        .lineSpacing(3).lineLimit(5).foregroundStyle(clip.kind == .link ? LumenStyle.accent : LumenStyle.ink)
                        .padding(.horizontal, 14).padding(.top, 12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .clipped()
                } else {
                    ScrollView {
                        Text(verbatim: fullText ?? clip.text).textSelection(.enabled).font(.system(size: 15)).lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
            }
            .task(id: clip.id) {
                guard !Task.isCancelled, history.browsing else { return }
                // Cards only need the resident summary. Only the selected detail can load the original.
                if presentation == .preview && clip.truncated {
                    do {
                        let value = try await history.store.clipReader().previewText(clip.id)
                        guard !Task.isCancelled else { return }
                        fullText = value
                    } catch {
                        guard !Task.isCancelled else { return }
                        history.error = error.localizedDescription
                    }
                }
                let detected = await Self.detectLanguage(in: clip, fullText: fullText)
                guard !Task.isCancelled else { return }
                language = detected
            }
            .onDisappear { fullText = nil; language = nil }
        }
    }

    private nonisolated static func detectLanguage(in clip: ClipSummary, fullText: String?) async -> String? {
        Task.isCancelled ? nil : clip.previewLanguage(fullText: fullText)
    }
}
