import SwiftUI

extension View {
    func widgetRow() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .contentShape(Rectangle())
    }
}

private struct WidgetTile: View {
    static let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    let widgets: Widgets
    let kind: WidgetKind
    var preview = false
    var processes: [ProcessStat]?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let accent = kind == .playing ? LumenStyle.accent : kind.tint
        content
            .font(.system(size: 12, weight: .medium))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .frame(height: WidgetStrip.height)
            .background {
                Self.shape.fill(LinearGradient(colors: [accent.opacity(0.16), LumenStyle.accent.opacity(0.08),
                                                         Color.primary.opacity(0.045)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing))
                Self.shape.fill(LumenStyle.spectrum).opacity(hovered ? 0.12 : 0)
            }
            .clipShape(Self.shape)
            .overlay {
                Self.shape.strokeBorder(LumenStyle.spectrum, lineWidth: 1)
                    .opacity(hovered ? 0.8 : 0.18).allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: hovered)
            .onHover { hovered = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(kind.title)
    }

    private func openWeather() {
        guard !preview else { return }
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: "com.apple.weather"),
              workspace.open(app) else { NSSound.beep(); return }
    }

    @ViewBuilder private var content: some View {
        switch kind {
        case .weather:
            WeatherWidget(widgets: widgets, preview: preview)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
                .onTapGesture(perform: openWeather)
                .accessibilityAction(named: "打开天气 App", openWeather)
        case .schedule, .nextEvent: AgendaWidget(schedule: kind == .schedule, preview: preview)
        case .playing: NowPlayingWidget(preview: preview)
        case .codex: CodexWidget(usage: widgets.codex, preview: preview && !widgets.layout.enabled.contains(.codex))
        case .cpu, .memory:
            if let top = processes {
                let cpu = kind == .cpu
                VStack(spacing: 2) {
                    if top.isEmpty { Text("暂时无法读取进程").foregroundStyle(.secondary) }
                    ForEach(top, id: \.pid) { item in
                        HStack(spacing: 4) {
                            Image(systemName: kind.symbol).foregroundStyle(kind.tint)
                            Text(verbatim: item.name).truncationMode(.tail)
                            Text("PID \(String(item.pid))").monospacedDigit().minimumScaleFactor(0.85)
                                .foregroundStyle(.secondary).layoutPriority(-1)
                            Spacer(minLength: 0)
                            Text(cpu ? String(format: "%.1f%%", item.cpu) : "\(item.kilobytes / 1024) MiB")
                                .monospacedDigit().fixedSize().layoutPriority(1)
                                .contentTransition(.numericText())
                        }.help("\(item.name) · PID \(item.pid)")
                    }
                }.font(.system(size: 11)).lineLimit(1).widgetRow()
            } else {
                Label("正在读取进程…", systemImage: kind.symbol).foregroundStyle(.secondary).padding(.horizontal, 10)
            }
        }
    }
}

struct WidgetStrip: View {
    static let height: CGFloat = 64
    let widgets: Widgets
    var selection: Binding<WidgetKind?>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var processes: [WidgetKind: [ProcessStat]] = [:]
    @State private var first: WidgetKind?

    var body: some View {
        let items = widgets.layout.items
        let overflow = !widgets.layout.scrollStops.isEmpty
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(items) { item in
                        tile(item)
                            .frame(width: (geometry.size.width + 8 - (overflow ? 44 : 0)) / CGFloat(item.size.rawValue) - 8)
                            .id(item.kind)
                    }
                }.scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollPosition(id: $first, anchor: .leading)
            .padding(.horizontal, overflow ? 22 : 0)
            .onChange(of: selection?.wrappedValue) { _, selected in
                if overflow, let selected { scroll(to: selected) }
            }
            .overlay {
                if overflow {
                    HStack {
                        arrow(-1)
                        Spacer()
                        arrow(1)
                    }
                }
            }
        }
        .frame(height: Self.height)
        .searchTask(id: items.contains { $0.kind == .cpu || $0.kind == .memory }) {
            guard items.contains(where: { $0.kind == .cpu || $0.kind == .memory }) else { return }
            while !Task.isCancelled {
                let sample = await ProcessStat.sampleWidgetLeaders()
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { processes = sample }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func scroll(to kind: WidgetKind) {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { first = kind }
    }

    private func arrow(_ delta: Int) -> some View {
        Button {
            let kinds = widgets.layout.scrollStops
            guard !kinds.isEmpty else { return }
            let index = min(widgets.layout.items.firstIndex { $0.kind == first } ?? 0, kinds.count - 1)
            scroll(to: kinds[(index + delta + kinds.count) % kinds.count])
        } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 9, weight: .bold)).frame(width: 17, height: 24)
                .foregroundStyle(LumenStyle.accent)
                .background(LumenStyle.selection, in: Capsule())
                .frame(width: 22, height: Self.height).contentShape(Rectangle())
        }.buttonStyle(.plain).focusable(false).accessibilityLabel(delta < 0 ? "上一个小组件" : "下一个小组件")
    }

    @ViewBuilder private func tile(_ item: WidgetItem) -> some View {
        let card = WidgetTile(widgets: widgets, kind: item.kind,
                              preview: selection != nil, processes: processes[item.kind])
        if let selection {
            card.allowsHitTesting(false)
                .accessibilityHidden(true)
                .overlay {
                    let active = item.kind == selection.wrappedValue
                    WidgetTile.shape
                        .strokeBorder(active ? LumenStyle.accent : .clear, lineWidth: 2)
                        .animation(reduceMotion ? nil : LumenStyle.feedback, value: active)
                        .contentShape(Rectangle())
                        .onTapGesture { selection.wrappedValue = item.kind }
                        .accessibilityLabel(item.kind.title)
                        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
                        .draggable(item.kind.rawValue)
                        .dropDestination(for: String.self) { values, _ in
                            guard let raw = values.first, let kind = WidgetKind(rawValue: raw),
                                  widgets.layout.items.contains(where: { $0.kind == kind }) else { return false }
                            widgets.update { $0.move(kind, to: item.kind) }
                            selection.wrappedValue = kind
                            return true
                        }
                }
                .accessibilityAction { selection.wrappedValue = item.kind }
        } else {
            card
        }
    }
}

struct WidgetManager: View {
    unowned let panel: SearchPanel
    private var widgets: Widgets { panel.launcher.widgets }
    @State private var selected: WidgetKind?
    @State private var editingWeather = false
    @State private var city: String
    @State private var processes: [WidgetKind: [ProcessStat]] = [:]

    init(panel: SearchPanel) {
        self.panel = panel
        let widgets = panel.launcher.widgets
        _selected = State(initialValue: widgets.layout.items.first?.kind)
        _city = State(initialValue: widgets.layout.city)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: panel.back) { Image(systemName: "chevron.left").frame(width: 20, height: 28) }
                    .buttonStyle(.plain).accessibilityLabel("返回")
                Text("管理小组件").font(.system(size: 17, weight: .semibold))
                Spacer()
                Toggle("在所有搜索标签中显示", isOn: widgets.visibility).toggleStyle(.switch).tint(LumenStyle.primary).controlSize(.small)
            }.padding(.horizontal, 22).frame(height: 50).background(WindowDragArea())
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(nsImage: LumenMark.template(size: 22))
                    Text("搜索应用、文件或文件夹").font(.system(size: 17))
                    Spacer()
                }.foregroundStyle(.secondary).frame(height: 47).padding(.horizontal, 8)
                if widgets.layout.items.isEmpty {
                    Label("从下方选择要显示的小组件", systemImage: "plus.circle.dashed")
                        .foregroundStyle(.secondary).frame(height: 64)
                } else {
                    WidgetStrip(widgets: widgets, selection: $selected)
                }
            }
            .padding([.horizontal, .bottom], 8)
            .frame(maxWidth: 750)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Color.primary.opacity(0.12)).allowsHitTesting(false))
            .padding(.horizontal, 22)
            controls.frame(height: 46).padding(.horizontal, 25)
            Divider()
            ScrollView {
                if editingWeather {
                    weatherEditor.padding(22)
                } else {
                    gallery.padding(.horizontal, 23).padding(.vertical, 14)
                }
            }.modifier(PageMotion(depth: editingWeather ? 2 : 1, panel: panel))
            HStack {
                if let error = widgets.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else {
                    Text(editingWeather ? "修改城市后，点按“应用城市”生效" : "点按图库卡片添加或移除，拖动上方卡片排序")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: panel.back) {
                    HStack { Text("完成"); Text("⌘").lumenKey(); Text("↵").lumenKey() }
                }.buttonStyle(LumenButton(.primary))
            }.lumenFooter()
        }.font(.system(size: 13))
        .onChange(of: selected) { editingWeather = false }
        .task {
            let sample = await ProcessStat.sampleWidgetLeaders()
            if !Task.isCancelled { processes = sample }
        }
    }

    @ViewBuilder private var controls: some View {
        if let selected, let index = widgets.layout.items.firstIndex(where: { $0.kind == selected }) {
            let items = widgets.layout.items
            HStack(spacing: 12) {
                Label(selected.title, systemImage: selected.symbol).lineLimit(1)
                Spacer()
                if editingWeather {
                    Button("返回图库") { editingWeather = false }
                } else {
                    if selected == .weather { Button("设置…") { editingWeather = true } }
                    Picker("大小", selection: Binding(get: { items[index].size }, set: { size in
                        widgets.update { $0.items[index].size = size }
                    })) {
                        ForEach(WidgetItem.Size.allCases, id: \.self) { size in Text(size.title).tag(size) }
                    }.pickerStyle(.segmented).frame(width: 160)
                    Button { move(index, -1) } label: { Image(systemName: "arrow.left") }
                        .disabled(index == 0).help("向左移动").accessibilityLabel("向左移动")
                    Button { move(index, 1) } label: { Image(systemName: "arrow.right") }
                        .disabled(index + 1 == items.count).help("向右移动").accessibilityLabel("向右移动")
                    Button { toggle(selected) } label: { Image(systemName: "minus.circle") }
                        .help("移除小组件").accessibilityLabel("移除小组件")
                }
            }.controlSize(.small)
        } else {
            Text("选择小组件调整大小和位置").foregroundStyle(.secondary)
        }
    }

    private func move(_ index: Int, _ step: Int) {
        widgets.update { $0.items.swapAt(index, index + step) }
    }

    private func toggle(_ kind: WidgetKind) {
        let remove = widgets.layout.items.contains { $0.kind == kind }
        widgets.update {
            if remove { $0.items.removeAll { $0.kind == kind } }
            else { $0.items.append(WidgetItem(kind: kind)) }
        }
        selected = remove ? widgets.layout.items.first?.kind : kind
    }

    private var gallery: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 18), count: 3), spacing: 15) {
            ForEach(WidgetKind.allCases) { kind in
                let added = widgets.layout.items.contains { $0.kind == kind }
                Button { toggle(kind) } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: kind.symbol).foregroundStyle(kind.tint)
                            Text(kind.title).lineLimit(1)
                            Spacer()
                            Image(systemName: added ? "checkmark.circle.fill" : "plus.circle")
                                .foregroundStyle(added ? LumenStyle.accent : .secondary)
                        }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 4)
                        WidgetTile(widgets: widgets, kind: kind, preview: true, processes: processes[kind])
                            .allowsHitTesting(false)
                            .overlay(WidgetTile.shape
                                .strokeBorder(added ? LumenStyle.accent.opacity(0.55) : .clear, lineWidth: 1.5))
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel((added ? "移除" : "添加") + kind.title)
            }
        }
    }

    private var weatherEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(WidgetKind.weather.title).font(.headline)
            HStack {
                TextField("城市名称", text: $city).textFieldStyle(.roundedBorder)
                    .onSubmit(applyCity)
                Button("应用城市", action: applyCity).buttonStyle(LumenButton(.primary))
                    .disabled(city.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Picker("温度单位", selection: Binding(get: { widgets.layout.fahrenheit }, set: { value in
                widgets.update { $0.fahrenheit = value }
            })) {
                Text("摄氏度 °C").tag(false)
                Text("华氏度 °F").tag(true)
            }.pickerStyle(.segmented).frame(width: 270)
            Text("按城市查询 Open-Meteo 天气，不使用系统定位。").foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func applyCity() {
        let value = city.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        widgets.update { $0.city = value }
    }
}

private extension Widgets {
    var visibility: Binding<Bool> {
        Binding(get: { self.layout.visible }, set: { value in self.update { $0.visible = value } })
    }
}

struct WidgetSettings: View {
    let launcher: Launcher
    private var widgets: Widgets { launcher.widgets }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("显示小组件").font(.headline)
                    Text("所有搜索标签都显示小组件。输入文字时收起，关闭后保留布局。").foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("显示小组件", isOn: widgets.visibility).labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary)
            }.padding(16).lumenCard()
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("管理小组件").font(.headline)
                    Text("添加、排序、调整大小或更改小组件设置。").foregroundStyle(.secondary)
                }
                Spacer()
                Button("管理…") { launcher.panel?.showWidgets() }.buttonStyle(LumenButton(.primary)).controlSize(.large)
            }.padding(16).lumenCard()
            if let error = widgets.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }.font(.system(size: 13))
    }
}

extension WidgetManager: PanelPage {
    var pageTitle: String { "管理小组件" }

    func show(restoring: NSView?, opening: Bool) {
        let area = SearchPanel.pointerScreen?.visibleFrame ?? panel.frame
        let size = NSSize(width: min(830, area.width - 24), height: min(620, area.height - 24))
        let rect = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                          width: size.width, height: size.height)
        panel.displayTool(self, restoring: restoring, in: rect)
    }

    func handle(_ event: NSEvent, equivalent: Bool) -> Bool {
        navigate(event, equivalent: equivalent, closeOnReturn: true)
    }
}
