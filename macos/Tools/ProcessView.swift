import SwiftUI

struct ProcessView: View {
    @Bindable var flow: ProcessFlow
    unowned let panel: SearchPanel
    var ignoreSearchText = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                LumenBackButton(action: panel.back)
                TextField("搜索进程名、PID 或本地端口", text: $flow.query)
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
            }.lumenPageHeader()
            Divider()
            Group {
                if let request = flow.confirmation { confirmation(request) }
                else {
                    HStack(spacing: 0) {
                        list.frame(width: 399)
                        Divider()
                        if let entry = flow.selected { detail(entry) }
                        else {
                            LumenEmptyState(
                                symbol: flow.error == nil ? "waveform.path.ecg" : "exclamationmark.triangle.fill",
                                tint: flow.error == nil ? LumenStyle.secondary : LumenStyle.amber,
                                title: flow.task != nil ? "正在扫描进程…" : (flow.error ?? "没有匹配的进程"),
                                subtitle: flow.task == nil && flow.error == nil ? "试试进程名、pid:123 或 :8080" : nil,
                                loading: flow.task != nil
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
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

    private var list: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                LumenSegments(selection: flow.filter, spacing: 3) { filters in
                    ForEach(ProcessFlow.Filter.allCases, id: \.self) { filter in
                        Button { flow.filter = filter } label: {
                            Text(filter.rawValue).lumenSegment(selected: flow.filter == filter, in: filters)
                        }.accessibilityAddTraits(flow.filter == filter ? .isSelected : [])
                    }
                }
                Spacer()
                Text("\(String(flow.rows.count)) 个进程").monospacedDigit().foregroundStyle(LumenStyle.secondary)
            }.padding(.horizontal, 14).frame(height: 47)
            Divider().opacity(0.5)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(flow.rows.enumerated()), id: \.element.pid) { index, item in
                            row(item, index: index).id(item.pid)
                        }
                    }.padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 8)
                }.onChange(of: flow.selected?.pid, initial: true) { _, pid in
                    if let pid { proxy.scrollTo(pid) }
                }
            }
        }.background(Color.primary.opacity(0.02))
    }

    private func icon(_ entry: ProcessEntry, size: CGFloat) -> some View {
        let color: Color = entry.listening ? LumenStyle.mint : entry.hasPorts ? LumenStyle.accent : LumenStyle.secondary
        return Image(systemName: entry.listening ? "antenna.radiowaves.left.and.right" : entry.hasPorts ? "network" : "cpu")
            .font(.system(size: size * 0.48, weight: .medium)).foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
            .accessibilityHidden(true)
    }

    private func row(_ entry: ProcessEntry, index: Int) -> some View {
        let selected = flow.index == index
        let ports = entry.ports ?? []
        let port = entry.matchedPort ?? ports.first
        return HStack(spacing: 10) {
            icon(entry, size: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: entry.name).font(.system(size: 14, weight: .medium)).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let port {
                        Text(":\(String(port.number))").font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(port.kind == .listening ? Color.green : LumenStyle.accent)
                            .fixedSize()
                        if ports.count > 1 {
                            Text("+\(ports.count - 1)").font(.system(size: 11)).foregroundStyle(LumenStyle.secondary).fixedSize()
                        }
                    }
                }
                HStack(spacing: 6) {
                    Text("PID \(String(entry.pid))").frame(width: 76, alignment: .leading)
                    Text("CPU \(entry.cpuUsage)")
                    Spacer(minLength: 0)
                    Text("内存 \(entry.memoryUsage)")
                }.font(.system(size: 12)).monospacedDigit().foregroundStyle(LumenStyle.secondary)
            }
            Button { flow.index = index; flow.showActions() } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 28)
            }
            .buttonStyle(LumenButton(.icon))
            .accessibilityLabel("\(entry.name) 操作")
        }
        .lineLimit(1).padding(.horizontal, 10).frame(height: 52)
        .lumenRow(selected: selected, accentBar: true)
        .onTapGesture { flow.index = index }
        .overlay { SecondaryClick { flow.index = index; flow.showActions() } }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func detail(_ entry: ProcessEntry) -> some View {
        let ports = entry.ports ?? []
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 11) {
                icon(entry, size: 40)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: entry.name).font(.system(size: 18, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    Text("PID \(String(entry.pid))").monospacedDigit().foregroundStyle(LumenStyle.secondary)
                }
                Spacer()
            }
            if let path = entry.identity?.path, !path.isEmpty {
                Text(verbatim: path).lineLimit(2).truncationMode(.middle).font(.system(size: 11))
                    .foregroundStyle(LumenStyle.secondary).help(path)
            }
            VStack(spacing: 8) {
                HStack {
                    Text("父进程").foregroundStyle(LumenStyle.secondary).fixedSize()
                    Spacer(minLength: 6)
                    if let pid = entry.stat.parentPID {
                        let parent = flow.parentName(for: pid)
                        Text(verbatim: parent).lineLimit(1).truncationMode(.middle).help(parent)
                        Text("PID \(String(pid))").fixedSize()
                    } else { Text("暂不可用") }
                }
                HStack {
                    Text("运行时长").foregroundStyle(LumenStyle.secondary)
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(verbatim: entry.runtime(at: context.date))
                    }
                }
                HStack {
                    Text("CPU").foregroundStyle(LumenStyle.secondary)
                    Text(verbatim: entry.cpuUsage)
                    Spacer()
                    Text("内存").foregroundStyle(LumenStyle.secondary)
                    Text(verbatim: entry.memoryUsage).help("常驻内存（RSS）")
                }
            }.monospacedDigit().font(.system(size: 12, weight: .medium))
            Divider()
            Text("本地端口 · \(ports.count)").font(.system(size: 13, weight: .semibold))
            if ports.isEmpty {
                Text(entry.ports == nil ? "当前用户无权查看此进程的端口" : "没有占用 TCP 或 UDP 端口")
                    .foregroundStyle(LumenStyle.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(ports, id: \.self) { port in
                            HStack(spacing: 9) {
                                Circle().fill(port.kind == .listening ? LumenStyle.mint : LumenStyle.accent)
                                    .frame(width: 6, height: 6)
                                Text(String(port.number)).font(.system(size: 14, weight: .medium, design: .monospaced))
                                Spacer()
                                Text(port.kind.label).foregroundStyle(LumenStyle.secondary)
                            }.padding(.horizontal, 10).frame(height: 31)
                            .background(port == entry.matchedPort ? LumenStyle.selection : Color.primary.opacity(0.045),
                                        in: LumenStyle.control)
                        }
                    }
                }.id(entry.id)
            }
        }.padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            let hint = flow.selected?.restriction ?? "本机有 \(flow.portCount) 个进程占用端口 · 每 5 秒刷新"
            let status = flow.error ?? (flow.message.isEmpty ? hint : flow.message)
            Text(verbatim: status).lineLimit(1).help(status)
                .foregroundStyle(flow.error == nil ? LumenStyle.secondary : LumenStyle.coral)
            Spacer(minLength: 0)
            if let item = flow.selected {
                if item.restriction == nil {
                    Button { flow.ask(force: false) } label: {
                        HStack(spacing: 6) { Text("结束进程"); Text("↵").lumenKey() }
                    }.buttonStyle(LumenButton(.secondary))
                    Button { flow.ask(force: true) } label: {
                        Text("强制结束").foregroundStyle(.red)
                    }.buttonStyle(LumenButton(.secondary))
                }
                Button(action: flow.showActions) {
                    HStack(spacing: 4) { Text("操作"); Text("⌘").lumenKey(); Text("K").lumenKey() }
                }.buttonStyle(LumenButton(.secondary))
            }
        }.disabled(flow.task != nil)
    }

    private func confirmation(_ request: ProcessFlow.Confirmation) -> some View {
        let item = request.entry
        return VStack(spacing: 14) {
            Image(systemName: request.force ? "xmark.octagon" : "stop.circle")
                .font(.system(size: 34)).foregroundStyle(request.force ? Color.red : Color.orange)
            Text("\(request.force ? "强制结束" : "结束")「\(item.name)」？")
                .font(.system(size: 19, weight: .semibold)).lineLimit(2)
            Text("PID \(String(item.pid))   ·   \(request.force ? "SIGKILL" : "SIGTERM")")
                .font(.system(size: 13, design: .monospaced))
            if let port = item.matchedPort { Text("\(port.kind.label) · 本地端口 \(String(port.number))") }
            Text(request.force ? "进程将立即终止，未保存的数据可能丢失。" : "将请求进程退出，可能中断正在进行的任务。")
                .foregroundStyle(LumenStyle.secondary)
            HStack(spacing: 12) {
                Button { flow.confirmation = nil } label: {
                    HStack { Text("取消"); Text("Esc").lumenKey().fixedSize() }.fixedSize()
                }.buttonStyle(LumenButton(.secondary))
                Button(action: flow.confirm) {
                    HStack(spacing: 4) {
                        Text(request.title).foregroundStyle(.red)
                        Text("⌘").lumenKey()
                        Text("↵").lumenKey()
                    }
                }.buttonStyle(LumenButton(.secondary))
            }.padding(.top, 7)
        }.multilineTextAlignment(.center).padding(.horizontal, 28)
    }
}

extension ProcessView: PanelPage {
    var pageTitle: String { "进程与端口" }
    var actionsVisible: Bool { flow.actions.isPresented }

    func show(restoring: NSView?, opening: Bool) {
        if restoring == nil {
            let text = ignoreSearchText ? "" : panel.launcher.text
            let command = text.split(whereSeparator: \.isWhitespace).first?.lowercased() ?? ""
            flow.open(query: Search.processQuery(text) ?? "", portsOnly: Search.portAliases.contains(command))
        } else { flow.refresh() }
        panel.displayTool(self, restoring: restoring)
    }

    func leave() -> Bool {
        flow.close()
        return true
    }

    func handle(_ event: NSEvent, equivalent: Bool) -> Bool { flow.handle(event, back: back) }
}
