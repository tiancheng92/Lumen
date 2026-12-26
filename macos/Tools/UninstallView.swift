import SwiftUI

struct UninstallView: View {
    @Bindable var flow: UninstallFlow
    unowned let panel: SearchPanel
    @FocusState private var focused: Bool
    private var confirming: Bool { flow.page == .confirm }
    private var browsing: Bool { flow.page == .apps }
    private var busy: Bool { flow.page == .moving }

    var body: some View {
        VStack(spacing: 0) {
            header.background(WindowDragArea())
            Divider()
            ZStack {
                switch flow.page {
                case .apps, .files, .confirm: list
                case .loading, .moving:
                    ProgressView(busy ? "正在核对并移到废纸篓…" : "正在核对应用和文件…").controlSize(.small)
                case .result:
                    LumenEmptyState(
                        symbol: flow.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                        tint: flow.failed ? LumenStyle.amber : LumenStyle.mint,
                        title: flow.failed ? "操作未完全完成" : "已移到废纸篓",
                        subtitle: flow.message
                    )
                    .textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(PageMotion(depth: flow.navigationDepth, panel: panel))
            footer.lumenFooter()
        }
        .font(.system(size: 13)).buttonStyle(.plain)
        .onChange(of: flow.page, initial: true) { _, page in
            focused = !flow.actions.isPresented && (page == .apps || page == .files)
        }
        .actionMenu(flow.actions)
        .onChange(of: flow.actions.isPresented) { _, visible in
            focused = !visible && (browsing || flow.page == .files)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if !busy {
                LumenBackButton(action: panel.back)
            }
            if browsing || flow.page == .files {
                TextField(browsing ? "搜索要卸载的应用" : "筛选文件名或路径", text: $flow.query)
                    .textFieldStyle(.plain).font(.system(size: 19)).focused($focused)
                    .disabled(flow.actions.isPresented)
                if !browsing {
                    Menu {
                        Button("按路径排序") { flow.bySize = false }
                        Button("按大小排序") { flow.bySize = true }
                    } label: {
                        Label(flow.bySize ? "按大小" : "按路径", systemImage: flow.bySize ? "internaldrive" : "folder")
                    }
                    .menuStyle(.borderlessButton).tint(LumenStyle.ink).fixedSize()
                    .padding(.horizontal, 9).frame(height: 28)
                    .background(Color.primary.opacity(0.07), in: LumenStyle.control)
                    .overlay(LumenStyle.control.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.7))
                }
            } else {
                Text(confirming ? "确认移到废纸篓" : "卸载应用").font(.system(size: 17, weight: .semibold))
                Spacer()
            }
        }.lumenPageHeader()
    }

    private var list: some View {
        let apps = browsing ? flow.candidates : []
        let files = browsing ? [] : flow.files
        let paths = browsing ? apps.map(\.path) : files.map(\.path)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                if browsing {
                    Text("可卸载的应用 · \(apps.count)")
                } else if let preview = flow.preview {
                    Text("已选 \(flow.selected.count) / \(preview.items.count) 项").fixedSize()
                    Text(flow.total).foregroundStyle(.primary).monospacedDigit()
                    Spacer()
                    Text(preview.target.id).truncationMode(.middle).help(preview.target.app)
                }
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(LumenStyle.secondary)
            .lineLimit(1).padding(.horizontal, 18).frame(maxWidth: .infinity, alignment: .leading).frame(height: 36)
            Divider().opacity(0.5)
            if confirming {
                let keepingApp = !flow.selected.contains(flow.preview?.target.app ?? "")
                let caution = keepingApp ? "保留应用本体，仅移除以下数据。" : "仅移除以下项目。"
                let quit = flow.willQuit ? "将先请求退出应用，请保存工作。" : ""
                LumenStatusBanner(
                    message: quit + caution + (flow.chosen.contains { $0.kind != .app } ? "所选目录包括其全部内容。" : ""),
                    kind: .warning
                )
                .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 4)
            }
            if paths.isEmpty {
                LumenEmptyState(symbol: "magnifyingglass", title: "没有匹配项", subtitle: "试试更改关键词或筛选条件")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            if browsing {
                                ForEach(Array(apps.enumerated()), id: \.element.path) { index, app in
                                    Button { flow.open(app) } label: {
                                        HStack(spacing: 10) {
                                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                                                .resizable().frame(width: 26, height: 26)
                                            Text(verbatim: app.title).font(.system(size: 14, weight: .medium))
                                            Text(verbatim: app.path).foregroundStyle(LumenStyle.secondary)
                                                .truncationMode(.middle)
                                            Spacer()
                                            Image(systemName: "chevron.right").foregroundStyle(LumenStyle.secondary)
                                        }.lineLimit(1).padding(.horizontal, 10).frame(height: 40)
                                    }
                                    .lumenRow(selected: !confirming && flow.index == index, accentBar: true)
                                    .id(app.path)
                                }
                            } else {
                                ForEach(Array(files.enumerated()), id: \.element.path) { index, file in
                                    row(file, index)
                                        .lumenRow(selected: !confirming && flow.index == index, accentBar: !confirming)
                                        .id(file.path)
                                }
                            }
                        }.padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 8)
                    }
                    .id(paths)
                    .onChange(of: flow.index) { _, index in
                        if paths.indices.contains(index) { proxy.scrollTo(paths[index]) }
                    }
                }.id(flow.page)
            }
            if flow.page == .files, let warning = flow.preview?.target.warning {
                Label(warning, systemImage: "shield").font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
                    .padding(.vertical, 5)
            }
        }
    }

    private func row(_ item: UninstallItem, _ index: Int) -> some View {
        let selected = flow.selected.contains(item.path)
        let reason = item.kind == .name ? "仅同名，归属未确认" : "无法完整读取"
        return HStack(spacing: 10) {
            if !confirming {
                if item.selectable {
                    Toggle("", isOn: Binding(get: { selected }, set: { _ in flow.index = index; flow.toggle(item) }))
                        .toggleStyle(.checkbox).labelsHidden()
                        .accessibilityLabel(item.url.lastPathComponent)
                } else {
                    Image(systemName: "lock.fill").frame(width: 16).foregroundStyle(LumenStyle.secondary)
                        .help(reason + "，仅供预览")
                }
            }
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.path)).resizable().frame(width: 25, height: 25)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.url.lastPathComponent).font(.system(size: 14, weight: .medium))
                Text(verbatim: (item.path as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 11.5)).foregroundStyle(LumenStyle.secondary)
            }.truncationMode(.middle)
            Spacer(minLength: 4)
            if !item.selectable {
                Text(reason).font(.system(size: 11.5)).foregroundStyle(LumenStyle.secondary)
            }
            Text(item.size.map(UninstallFlow.bytes) ?? "未知")
                .monospacedDigit().foregroundStyle(LumenStyle.secondary).fixedSize()
            Button { flow.reveal(item) } label: {
                Image(systemName: "magnifyingglass").foregroundStyle(LumenStyle.secondary).frame(width: 26, height: 26)
            }
            .buttonStyle(LumenButton(.icon)).controlSize(.small)
            .accessibilityLabel("在访达中显示").help("在访达中显示  ⇧⌘O")
        }
        .lineLimit(1).padding(.horizontal, 10).frame(height: 40).contentShape(Rectangle())
        .onTapGesture { if !confirming { flow.index = index } }
        .help(item.path)
        .overlay {
            SecondaryClick {
                if !confirming { flow.index = index }
                flow.fileActions(for: item)
            }
        }
        .accessibilityAction(named: "操作") { flow.fileActions(for: item) }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let preview = flow.preview {
                Image(nsImage: NSWorkspace.shared.icon(forFile: preview.target.app)).resizable().frame(width: 22, height: 22)
                Text(verbatim: URL(fileURLWithPath: preview.target.app).lastPathComponent)
                    .fontWeight(.medium).truncationMode(.middle).help(preview.target.app)
            } else {
                Label("卸载应用", systemImage: "trash")
            }
            Spacer(minLength: 4)
            switch flow.page {
            case .apps:
                Button {
                    if flow.candidates.indices.contains(flow.index) { flow.open(flow.candidates[flow.index]) }
                } label: {
                    HStack { Text("查看卸载预览"); Text("↵").lumenKey() }
                }.buttonStyle(LumenButton(.primary)).disabled(flow.candidates.isEmpty)
            case .files:
                HStack(spacing: 4) {
                    Text("⌘").lumenKey()
                    Text("↵").lumenKey()
                    Text("勾选").foregroundStyle(LumenStyle.secondary)
                }.fixedSize()
                Button(action: flow.fileActions) {
                    HStack(spacing: 4) { Text("操作"); Text("⌘").lumenKey(); Text("K").lumenKey() }
                }.buttonStyle(LumenButton(.secondary)).disabled(flow.files.isEmpty)
                Button(action: flow.review) {
                    HStack { Text("检查所选项目"); Text("↵").lumenKey() }
                }.buttonStyle(LumenButton(.primary)).disabled(flow.selected.isEmpty)
            case .confirm:
                Button(action: panel.back) {
                    HStack(spacing: 6) { Text("取消"); Text("Esc").lumenKey() }
                }.buttonStyle(LumenButton(.secondary))
                Button(role: .destructive, action: flow.commit) {
                    Label(flow.willQuit ? "退出并移到废纸篓" : "移到废纸篓", systemImage: "trash")
                        .fontWeight(.semibold).foregroundStyle(LumenStyle.coral)
                }.buttonStyle(LumenButton(.secondary))
            case .result:
                Button("完成", action: panel.back).buttonStyle(LumenButton(.primary))
            default: EmptyView()
            }
        }.lineLimit(1)
    }
}

extension UninstallView: PanelPage {
    var pageTitle: String { "卸载应用" }
    var actionsVisible: Bool { flow.actions.isPresented }

    func show(restoring: NSView?, opening: Bool) {
        if restoring != nil { flow.resume() }
        panel.displayTool(self, restoring: restoring)
    }

    func leave() -> Bool {
        guard !busy else { return false }
        flow.actions.dismiss()
        flow.cancelScan()
        return true
    }

    func back() {
        if flow.back() { panel.present(nil) }
    }

    func lostFocus() {} // Finder may take focus during a preview or move.

    func handle(_ event: NSEvent, equivalent: Bool) -> Bool {
        equivalent ? flow.handleKeyEquivalent(event, back: back) : flow.handleKeyDown(event, back: back)
    }
}
