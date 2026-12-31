import SwiftUI

struct ResourceView: PanelPage {
    @Bindable var flow: ResourceMonitor
    unowned let panel: SearchPanel
    @FocusState private var searching: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selectionBar

    private var motion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.22) }

    private var pageTransition: AnyTransition {
        guard !reduceMotion else { return .identity }
        let slide = AnyTransition.offset(x: flow.detail == nil ? -10 : 10)
        return .asymmetric(
            insertion: slide.combined(with: .opacity).animation(.easeOut(duration: 0.16).delay(0.035)),
            removal: .opacity.animation(.easeInOut(duration: 0.115)))
    }

    var pageTitle: String { Hit.resources.title }
    var canRemember: Bool { false }

    func show(restoring: NSView?, opening: Bool) {
        let area = SearchPanel.pointerScreen?.visibleFrame ?? panel.frame
        let width = min(1080, area.width - 24), height = min(664, area.height - 24)
        flow.show()
        panel.displayTool(self, restoring: restoring,
                          in: NSRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height))
    }

    func leave() -> Bool { flow.leave(); return true }
    func lostFocus() {} // Keep live readings visible while exercising the target app.

    func back() {
        if flow.detail != nil { flow.closeDetail() }
        else if panel.canGoBackToSearch { panel.present(nil) }
        else { panel.dismiss(restoreFocus: true) }
    }

    func handle(_ event: NSEvent, equivalent: Bool) -> Bool {
        if (panel.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
        if navigate(event, equivalent: equivalent) { return true }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command, event.keyCode == 35 {
            if !event.isARepeat { flow.togglePause() }
            return true
        }
        guard !equivalent, flags.isEmpty else { return false }
        switch event.keyCode {
        case 125, 126: flow.move(event.keyCode == 125 ? 1 : -1)
        case 36, 76:
            if flow.detail == nil, let row = flow.selected, !event.isARepeat { flow.open(row) }
        default: return false
        }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { area in
                header(compact: area.size.width < 790)
                    .frame(maxHeight: .infinity)
            }.lumenPageHeader()
                .animation(motion, value: flow.detail?.id)
            Divider()
            GeometryReader { area in
                VStack(spacing: 0) {
                    if area.size.height > 330 {
                        trends(compact: area.size.width < 900)
                            .id(flow.detail?.id)
                            .transition(pageTransition)
                    }
                    if flow.showingProcessors, let detail = flow.detail {
                        SceneTimings(flow: flow, detail: detail).id(detail.id)
                    }
                    toolbar(compact: area.size.width < 900)
                    table(columns: columns(area.size.width))
                        .id(flow.detail?.id).transition(pageTransition)
                }
                .animation(motion, value: flow.detail?.id)
                .animation(motion, value: flow.scope)
                .modifier(PageMotion(depth: flow.processors ? 2 : 1, panel: panel))
            }
            footer.lumenFooter()
        }
        .font(.system(size: 13)).buttonStyle(.plain)
        .onAppear { searching = true }
    }

    private func header(compact: Bool) -> some View {
        HStack(spacing: compact ? 7 : 12) {
            LumenBackButton(action: back)
            HStack(spacing: 12) {
                if let item = flow.detail {
                    icon(item, size: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.name).font(.system(size: 16, weight: .semibold)).truncationMode(.middle)
                        let target = flow.scope == .groups ? (compact ? "主 PID" : "组内合计  ·  主 PID") : "PID"
                        let duration = ResourceMetric.uptime.display(item, at: flow.frame.date)
                        Text(flow.exited ? "进程已退出" : "\(target) \(String(item.pid))  ·  \(compact ? "" : "已运行 ")\(duration)")
                            .font(.system(size: 11)).monospacedDigit().foregroundStyle(LumenStyle.secondary)
                    }
                    Button(action: flow.compare) {
                        Label {
                            Text(flow.markedAt == nil ? "设为基准" : "结束对比")
                        } icon: {
                            Image(systemName: flow.markedAt == nil ? "flag" : "flag.fill")
                                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                                .animation(motion, value: flow.markedAt)
                        }
                    }.buttonStyle(LumenButton(.secondary))
                        .help("对比标记前后各最近 60 秒的平均值").disabled(flow.history.points.count < 2 || flow.exited)
                } else {
                    Label(pageTitle, systemImage: "chart.xyaxis.line").font(.system(size: 17, weight: .semibold))
                    LumenSegments(selection: flow.scope, spacing: 3) { group in
                        ForEach(ResourceMonitor.Scope.allCases, id: \.self) { scope in
                            Button { flow.scope = scope } label: {
                                Text(scope.rawValue).lumenSegment(selected: flow.scope == scope, in: group)
                            }.accessibilityAddTraits(flow.scope == scope ? .isSelected : [])
                        }
                    }
                }
            }
            .id(flow.detail?.id).transition(pageTransition)
            Spacer(minLength: 0)
            LumenSegments(selection: flow.processors, spacing: 3) { group in
                ForEach([false, true], id: \.self) { processors in
                    Button { flow.processors = processors } label: {
                        Text(processors ? "CPU 与 GPU" : "总览").lumenSegment(selected: processors == flow.processors, in: group)
                    }.accessibilityAddTraits(processors == flow.processors ? .isSelected : [])
                }
            }.fixedSize()
            Spacer(minLength: 0)
            Toggle("后台记录", isOn: $flow.background).toggleStyle(.switch).controlSize(.small)
                .disabled(flow.paused).help("收起面板后继续采样，锁屏时暂停。曲线在内存中保留 1 小时，退出 Lumen 后清空。")
            Button(action: flow.togglePause) {
                Label {
                    Text(flow.paused ? "继续" : "暂停")
                } icon: {
                    Image(systemName: flow.paused ? "play.fill" : "pause.fill")
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .animation(motion, value: flow.paused)
                }
            }.buttonStyle(LumenButton(.secondary)).help("暂停或继续采样  ⌘P")
        }.lineLimit(1)
    }

    private func trends(compact: Bool) -> some View {
        let metrics = flow.processors ? [.cpu] + ResourceMonitor.tiers + [.gpu, .memory, .power]
            : ResourceMonitor.overview.filter { !compact || $0 != .gpu }
        return HStack(spacing: 8) {
            ForEach(metrics, id: \.self) { metric in
                let usage = flow.detail?.usage ?? flow.frame.system
                let since = max(flow.markedAt ?? 0, (flow.history.points.last?.time ?? 0) - 60)
                ResourceTrend(metric: metric, system: flow.detail == nil, compact: compact,
                              value: flow.frame.processes.isEmpty ? .nan : metric.value(usage),
                              history: flow.history, baseline: flow.baseline[metric],
                              average: flow.history.average(metric, since: since))
            }
        }.padding(.horizontal, 16).padding(.top, 14)
    }

    private func toolbar(compact: Bool) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(LumenStyle.secondary)
                TextField(searchPrompt, text: $flow.query)
                    .textFieldStyle(.plain).focused($searching)
                if !flow.query.isEmpty {
                    Button { flow.query = ""; searching = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(LumenStyle.secondary)
                    }.accessibilityLabel("清空搜索")
                }
            }.padding(.horizontal, 10).frame(maxWidth: 272).frame(height: 30).lumenField(focused: searching)
            Text(totalLabel).foregroundStyle(LumenStyle.secondary).monospacedDigit()
                .id(flow.detail?.id).transition(pageTransition)
            Spacer(minLength: 2)
            if let error = flow.error { Text(error).foregroundStyle(.orange) }
            else if flow.markedAt != nil {
                Text("基准均值 → 标记后均值").foregroundStyle(LumenStyle.secondary)
            } else {
                HStack(spacing: 5) {
                    Circle().fill(flow.paused ? Color.orange : Color.green).frame(width: 6, height: 6)
                    if flow.paused { Text("已暂停") }
                    else if flow.detail == nil { Text("每 2 秒更新") }
                    else {
                        let cadence = "每秒更新，GPU 和网络每 2 秒"
                        Text(compact ? "每秒更新" : cadence).help(cadence)
                    }
                    Text("· 近 1 小时")
                }.font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
            }
            sortMenu
        }.lineLimit(1).padding(.horizontal, 17).frame(height: 54)
    }

    private var searchPrompt: String {
        if flow.detail != nil { return flow.scope == .groups ? "搜索子进程、关联服务或 PID" : "搜索直接子进程或 PID" }
        return flow.grouped ? "搜索应用、子进程或 PID" : "搜索进程或 PID"
    }

    private var totalLabel: String {
        let count = flow.rows.count
        if flow.detail != nil {
            let services = flow.rows.count { flow.related.contains($0.id) }
            return services == 0 ? "子进程 \(count)" : "子进程 \(count - services) · 关联服务 \(services)"
        }
        return flow.grouped ? "\(count) 组 · \(String(flow.frame.processes.count)) 个进程" : "\(count) 个进程"
    }

    private var sortMenu: some View {
        Menu {
            ForEach(ResourceMetric.allCases, id: \.self) { metric in
                if metric == .cpu || metric == .download || metric == .read { Divider() }
                if (metric != .count || flow.grouped) && metric.supported {
                    Button { flow.sort(by: metric) } label: {
                        if flow.sort == metric { Label(metric.title, systemImage: flow.ascending ? "arrow.up" : "arrow.down") }
                        else { Text(metric.title) }
                    }
                }
            }
            Divider()
            Button("升序") { flow.sort(by: flow.sort, ascending: true) }
            Button("降序") { flow.sort(by: flow.sort, ascending: false) }
        } label: {
            Label("排序 · " + flow.sort.title, systemImage: flow.ascending ? "arrow.up" : "arrow.down")
        }.menuStyle(.borderlessButton).fixedSize().help("切换排序指标或方向")
    }

    private func columns(_ width: CGFloat) -> [ResourceMetric] {
        var fields: [ResourceMetric] = [.name, .pid, .cpu]
        if flow.processors { fields += ResourceMonitor.tiers }
        fields.append(.gpu)
        if !flow.processors || width >= 760 { fields += [.memory, .power] }
        if flow.processors {
            if width >= 930 { fields.append(.wakeups) }
        } else {
            if width >= 820 { fields += [.download, .upload] }
            if width >= 1050 { fields += [.read, .write] }
        }
        fields.append(fields.contains(flow.sort) ? (flow.grouped ? .count : .threads) : flow.sort)
        return fields
    }

    private func width(_ field: ResourceMetric) -> CGFloat? {
        switch field {
        case .name: nil
        case .pid, .count, .threads, .parent: 60
        case .cpu, .fastCPU, .otherCPU: 70
        case .memory, .power, .wakeups: 82
        case .gpu: 96
        default: 90
        }
    }

    private func table(columns: [ResourceMetric]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(columns, id: \.self) { field in
                    Button { flow.sort(by: field) } label: {
                        HStack(spacing: 3) {
                            Text(field == .name && flow.grouped ? "应用 / 进程组" : field.title)
                            if field == flow.sort {
                                Image(systemName: flow.ascending ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .bold))
                            }
                        }.frame(maxWidth: .infinity, alignment: field == .name ? .leading : .trailing)
                            .frame(height: 31).contentShape(Rectangle())
                    }
                    .frame(width: width(field))
                    .foregroundStyle(flow.sort == field ? LumenStyle.accent : LumenStyle.secondary)
                    .accessibilityValue(field == flow.sort ? (flow.ascending ? "升序" : "降序") : "未排序")
                    .help(field == .gpu ? "系统按进程记录的 GPU 队列时间（ms/s），与 Metal 逐帧计时口径不同。点击排序，缺失值排在末尾。" : "按\(field.title)排序，再次点击切换方向")
                }
                Color.clear.frame(width: 24, height: 1)
            }
            .lineLimit(1).font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 20).background(Color.primary.opacity(0.04))
            Divider()
            if let main = flow.mainProcess {
                line(main, columns: columns)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                Divider()
            }
            if flow.rows.isEmpty {
                if flow.mainProcess != nil {
                    Text(flow.query.isEmpty ? "没有子进程" : "没有匹配的进程")
                        .foregroundStyle(LumenStyle.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    LumenEmptyState(symbol: "chart.xyaxis.line", tint: LumenStyle.secondary,
                                    title: flow.exited ? "进程已退出" : flow.frame.processes.isEmpty ? "正在采集…" : "没有匹配的进程",
                                    subtitle: flow.exited ? "保留最后一次采样，按 Esc 返回" : nil,
                                    loading: flow.frame.processes.isEmpty && !flow.paused)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(Array(flow.rows.enumerated()), id: \.element.id) { index, row in
                                let rank = Double(index)
                                let selected = row.id == flow.selection
                                line(row, columns: columns)
                                    .background(RankBackdrop(rank: rank, selected: selected, animatableData: rank))
                                    .geometryGroup()
                                    .zIndex(selected ? 1 : -rank)
                                    .transition(.opacity)
                            }
                        }
                        .animation(reduceMotion ? nil : .timingCurve(0.3, 0, 0.22, 1, duration: 0.30), value: flow.rows.map(\.id))
                        .animation(motion, value: flow.selection)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                    }
                    .onChange(of: flow.selection, initial: true) { old, id in
                        if let id, id != flow.mainProcess?.id {
                            withAnimation(old == id ? nil : motion) { proxy.scrollTo(id) }
                        }
                    }
                    .onChange(of: flow.sort) { _, _ in
                        if let first = flow.rows.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func icon(_ item: ResourceRow, size: CGFloat) -> some View {
        if let path = item.bundle {
            Image(nsImage: Applications.icon(for: path)).resizable().frame(width: size, height: size)
        } else {
            Image(systemName: item.usage.memory.isFinite ? "terminal" : "lock")
                .font(.system(size: size * 0.55)).foregroundStyle(LumenStyle.secondary)
                .frame(width: size, height: size)
        }
    }

    private func line(_ row: ResourceRow, columns: [ResourceMetric]) -> some View {
        let selected = flow.selection == row.id
        return HStack(spacing: 0) {
            HStack(spacing: 7) {
                icon(row, size: 22)
                Text(verbatim: row.name).font(.system(size: 13, weight: .medium)).truncationMode(.middle)
                if let main = flow.mainProcess {
                    let primary = main.id == row.id
                    let role = primary ? (main.owner == main.pid ? "主进程" : "当前进程")
                        : (flow.related.contains(row.id) ? "关联服务" : "子进程")
                    let tint = primary ? LumenStyle.accent : LumenStyle.secondary
                    Spacer(minLength: 0)
                    Text(role).font(.system(size: 10, weight: .medium)).foregroundStyle(tint)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
                        .fixedSize().padding(.trailing, 8)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            ForEach(columns.dropFirst(), id: \.self) { field in
                Text(verbatim: field.display(row, at: flow.frame.date))
                    .monospacedDigit().minimumScaleFactor(0.82).frame(width: width(field), alignment: .trailing)
                    .foregroundStyle(field == flow.sort ? LumenStyle.accent : field == .pid ? LumenStyle.secondary : LumenStyle.ink)
                    .transaction { $0.animation = nil }
            }
            if flow.detail == nil {
                Button { flow.open(row) } label: {
                    Image(systemName: "chevron.right").frame(width: 24, height: 26).foregroundStyle(LumenStyle.secondary)
                }.accessibilityLabel("查看\(row.name)详情")
            } else { Color.clear.frame(width: 24, height: 1) }
        }
        .lineLimit(1).padding(.horizontal, 11).frame(height: 35)
        .lumenRow(selected: selected)
        .overlay(alignment: .leading) {
            if selected {
                Capsule().fill(LumenStyle.spectrum).frame(width: 3, height: 20)
                    .matchedGeometryEffect(id: "resourceSelection", in: selectionBar, properties: .position)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if flow.detail == nil { flow.open(row) } }
        .onTapGesture { flow.selection = row.id }
        .accessibilityElement(children: .contain).accessibilityAddTraits(selected ? .isSelected : [])
        .help("\(row.name)  ·  PID \(String(row.pid))  ·  父 PID \(String(row.parent))")
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let row = flow.selected {
                Text(verbatim: row.name).truncationMode(.middle).fontWeight(.medium)
                ForEach([ResourceMetric.parent, .threads, .wakeups, .received, .sent], id: \.self) { field in
                    Text(field.title + " " + field.display(row, at: flow.frame.date)).monospacedDigit()
                        .foregroundStyle(LumenStyle.secondary)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "info.circle")
                .help("整机 CPU 和各类核心按对应核心总容量计算，进程每核 100%。整机 GPU 显示利用率，进程显示可读队列每秒累计的 GPU 时间，功率仅含 CPU。网络含本地回环，累计自采样开始，代理可能改变归属。\(flow.frame.restricted) 个进程部分数据不可读，缺失值以 — 显示。")
            if !flow.frame.network && !flow.paused {
                Text("等待网络统计").foregroundStyle(LumenStyle.secondary)
            }
            Button {
                if flow.detail != nil { back() }
                else if let row = flow.selected { flow.open(row) }
            } label: {
                HStack(spacing: 6) {
                    Text(flow.detail == nil ? "查看详情" : "返回列表")
                    Text(flow.detail == nil ? "↵" : "Esc").lumenKey()
                }
            }.disabled(flow.detail == nil && flow.selected == nil).fixedSize()
        }.lineLimit(1).font(.system(size: 12))
    }
}

private struct SceneTimings: View {
    let flow: ResourceMonitor
    let detail: ResourceRow
    @State private var timings: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            if !timings.isEmpty {
                HStack {
                    Image(systemName: "display")
                    Text("LumenScene")
                    Text(verbatim: timings.joined(separator: "    ")).monospacedDigit()
                }.font(.system(size: 12)).foregroundStyle(LumenStyle.secondary).padding(.top, 10)
                    .help("原生 Metal 实际上屏帧率与每帧命令缓冲区的平均 GPU 时间。镜像屏共享渲染耗时。")
            }
        }.task(id: flow.frame.date) {
            let pids = flow.scope == .groups ? Set(flow.frame.processes.lazy.filter { $0.owner == detail.pid }.map(\.pid)) : [detail.pid]
            let values = await WallpaperScene.frameTimings(for: pids)
            if !Task.isCancelled { timings = values }
        }
    }
}

// Shield text on rising rows while they cross lower-ranked rows.
private nonisolated struct RankBackdrop: View, Animatable {
    let rank: Double
    let selected: Bool
    var animatableData: Double

    var body: some View {
        LumenStyle.control.fill(LumenStyle.cardSurface)
            .opacity(selected ? 1 : min(1, max(0, (animatableData - rank) * 5)))
            .transaction { $0.animation = nil }
    }
}
