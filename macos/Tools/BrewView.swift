import SwiftUI

struct BrewView: View {
    @Bindable var flow: BrewFlow
    unowned let panel: SearchPanel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                LumenBackButton(action: panel.back)
                TextField("搜索 Homebrew 服务", text: $flow.query)
                    .font(.system(size: 19)).textFieldStyle(.plain).focused($focused)
                    .disabled(flow.actions.isPresented || flow.confirmation != nil)
                Button(action: flow.refresh) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.clockwise")
                        Text("刷新")
                        Text("⌘").lumenKey()
                        Text("R").lumenKey()
                    }
                }
                .buttonStyle(LumenButton(.secondary))
                .fixedSize()
                .disabled(flow.task != nil || flow.confirmation != nil)
            }
            .lumenPageHeader()
            Divider()
            Group {
                if let action = flow.confirmation {
                    confirmation(action)
                } else {
                    list
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(PageMotion(depth: 1, panel: panel))
            if flow.confirmation == nil { footer.lumenFooter() }
        }
        .font(.system(size: 13)).buttonStyle(.plain)
        .actionMenu(flow.actions)
        .onChange(of: flow.actions.isPresented || flow.confirmation != nil, initial: true) { _, busy in
            focused = !busy
        }
    }

    private func confirmation(_ action: BrewAction) -> some View {
        VStack(spacing: 14) {
            LumenEmptyState(
                symbol: "exclamationmark.triangle.fill",
                tint: LumenStyle.amber,
                title: "确认\(action.title)全部服务？",
                subtitle: action.effect + "。操作涵盖当前用户的全部服务，包括筛选隐藏的项目。"
            )
            Text(verbatim: flow.services.map(\.name).joined(separator: "   ·   "))
                .font(.system(size: 12))
                .lineLimit(3).foregroundStyle(LumenStyle.secondary)
                .padding(.horizontal, 36)
            HStack(spacing: 12) {
                Button { flow.confirmation = nil } label: {
                    HStack(spacing: 6) { Text("取消"); Text("Esc").lumenKey() }
                }.buttonStyle(LumenButton(.secondary))
                Button(action: flow.confirmAll) {
                    Text(action.title + "全部服务").foregroundStyle(LumenStyle.coral)
                }.buttonStyle(LumenButton(.secondary))
            }.padding(.top, 6)
        }.multilineTextAlignment(.center)
    }

    @ViewBuilder private var list: some View {
        let rows = flow.rows
        if rows.isEmpty {
            if flow.task != nil {
                LumenEmptyState(symbol: "server.rack", title: "正在读取 Homebrew 服务…", loading: true)
            } else if flow.services.isEmpty {
                LumenEmptyState(
                    symbol: flow.error == nil ? "server.rack" : "exclamationmark.triangle.fill",
                    tint: flow.error == nil ? LumenStyle.secondary : LumenStyle.amber,
                    title: flow.error == nil ? "当前用户没有 Homebrew 服务" : "无法读取 Homebrew 服务",
                    subtitle: flow.error
                )
                .textSelection(.enabled)
            } else {
                LumenEmptyState(symbol: "magnifyingglass", title: "没有匹配的服务", subtitle: "试试其他服务名或关键字")
            }
        } else {
            VStack(spacing: 0) {
                HStack {
                    Text("Homebrew 服务 · \(rows.count)").monospacedDigit()
                    Spacer()
                    Text("\(rows.filter(\.running).count) 个运行中").monospacedDigit()
                }.font(.system(size: 12, weight: .medium)).foregroundStyle(LumenStyle.secondary)
                    .padding(.horizontal, 18).frame(height: 36)
                Divider().opacity(0.5)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(rows.enumerated()), id: \.element.name) { index, item in
                                row(item, at: index).id(item.name)
                            }
                        }.padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 8)
                    }.onChange(of: flow.selected?.name) { _, name in
                        if let name { proxy.scrollTo(name) }
                    }
                }
            }
        }
    }

    private func row(_ item: BrewService, at index: Int) -> some View {
        let color: Color = item.running ? LumenStyle.mint : item.stopped ? LumenStyle.secondary : LumenStyle.amber
        let selected = flow.index == index
        return HStack(spacing: 11) {
            Image(systemName: "server.rack").font(.system(size: 14, weight: .medium))
                .foregroundStyle(color).frame(width: 30, height: 30)
                .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(verbatim: item.name).font(.system(size: 14.5, weight: .medium)).truncationMode(.middle)
            if let user = item.user { Text(verbatim: user).foregroundStyle(LumenStyle.secondary) }
            Spacer()
            HStack(spacing: 7) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(item.statusText)
            }.fixedSize()
            Button { flow.index = index; flow.showActions() } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 15)).frame(width: 30, height: 30)
            }
            .buttonStyle(LumenButton(.icon))
            .accessibilityLabel(item.name + " 操作").disabled(flow.task != nil)
        }
        .lineLimit(1).padding(.horizontal, 10).frame(height: 49)
        .lumenRow(selected: selected, accentBar: true)
        .onTapGesture { flow.index = index }
        .overlay { SecondaryClick { flow.index = index; flow.showActions() } }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if flow.task != nil { ProgressView().controlSize(.small) }
            let hint = flow.selected?.primary.effect ?? "当前用户的 Homebrew 服务"
            let message = flow.error ?? (flow.message.isEmpty ? hint : flow.message)
            Text(verbatim: message).foregroundStyle(flow.error == nil ? LumenStyle.secondary : LumenStyle.coral)
                .help(message).lineLimit(1)
            Spacer(minLength: 4)
            if let item = flow.selected {
                Button(action: flow.performPrimary) {
                    HStack {
                        Image(systemName: item.primary.symbol)
                        Text(item.primary.title + " " + item.name).lineLimit(1).truncationMode(.middle)
                        Text("↵").lumenKey()
                    }
                }.buttonStyle(LumenButton(.primary)).help(item.primary.effect).disabled(flow.task != nil)
                Button(action: flow.showActions) {
                    HStack(spacing: 4) { Text("操作"); Text("⌘").lumenKey(); Text("K").lumenKey() }
                }.buttonStyle(LumenButton(.secondary)).fixedSize().disabled(flow.task != nil)
            }
        }
    }
}

extension BrewView: PanelPage {
    var pageTitle: String { "Homebrew 服务" }
    var actionsVisible: Bool { flow.actions.isPresented }

    func show(restoring: NSView?, opening: Bool) {
        if restoring == nil { flow.open() } else { flow.refresh() }
        panel.displayTool(self, restoring: restoring)
    }

    func leave() -> Bool {
        flow.close()
        return true
    }

    func handle(_ event: NSEvent, equivalent: Bool) -> Bool { flow.handle(event, back: back) }
}
