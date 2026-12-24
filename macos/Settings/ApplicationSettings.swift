import ApplicationServices
import SwiftUI

struct ApplicationSettings: View {
    let launcher: Launcher
    unowned let window: NSWindow

    var body: some View {
        let bindings = launcher.appShortcuts.bindings
        let options = launcher.appSearchOptions
        var entries = launcher.apps
        let configured = Set(bindings.keys).union(options.keys)
        for path in configured.subtracting(entries.map(\.path)) {
            let title = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            entries.append(AppEntry(path: path, title: title, aliases: []))
        }
        entries.sort {
            let a = bindings[$0.path] != nil, b = bindings[$1.path] != nil
            return a == b ? $0.title.localizedStandardCompare($1.title) == .orderedAscending : a
        }
        return ApplicationList(launcher: launcher, window: window, apps: entries)
            .onAppear { launcher.refreshApps() }
    }
}

private struct ApplicationList: View {
    let launcher: Launcher
    unowned let window: NSWindow
    let apps: [AppEntry]
    @State private var query = ""
    @State private var editingPath: String?
    @State private var failure: String?
    @State private var trusted = AXIsProcessTrusted()
    private var manager: AppShortcuts { launcher.appShortcuts }

    private var filteredApps: [AppEntry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return apps }
        let options = launcher.appSearchOptions
        return apps.filter { app in
            app.title.localizedCaseInsensitiveContains(term) ||
                app.aliases.contains { $0.localizedCaseInsensitiveContains(term) } ||
                options[app.path]?.aliases.contains { $0.localizedCaseInsensitiveContains(term) } == true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("可用原名或别名搜索应用。关闭「可检索」后，应用会从「全部」和「应用」中隐藏，快捷键仍有效。")
                .fixedSize(horizontal: false, vertical: true)
            Text("点击按键框，输入组合键或连按两次修饰键。应用在前台时，再次触发可最小化当前窗口。")
                .foregroundStyle(LumenStyle.secondary).fixedSize(horizontal: false, vertical: true)
            if !trusted {
                Button("双击修饰键和最小化窗口需要辅助功能权限，打开系统设置…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                }.buttonStyle(.link)
            }
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(LumenStyle.secondary)
                    TextField("搜索应用名称、别名或拼音", text: $query).textFieldStyle(.plain)
                }.padding(.horizontal, 12).frame(height: 36).lumenCard()
                if !manager.conflicts.isEmpty {
                    Button("重试被占用的快捷键") { manager.retry() }
                }
            }
            if let failure { Text(failure).foregroundStyle(.orange) }
            let results = filteredApps
            if results.isEmpty {
                Text(launcher.apps.isEmpty ? "正在读取应用…" : "未找到匹配的应用").foregroundStyle(.secondary)
            }
            LazyVStack(spacing: 0) {
                ForEach(results, id: \.path) { app in
                    row(app).overlay(alignment: .top) {
                        if app.path != results.first?.path { Divider() }
                    }
                }
            }
            .padding(.horizontal, 12)
            .lumenCard()
        }
        .font(.system(size: 13))
        .onChange(of: query) { failure = nil; editingPath = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
            let authorized = AXIsProcessTrusted()
            if trusted != authorized { manager.updateMonitors() }
            trusted = authorized
        }
    }

    private func row(_ app: AppEntry) -> some View {
        let shortcut = manager.bindings[app.path]
        let options = launcher.appSearchOptions[app.path] ?? AppSearchOptions()
        let names = options.aliases.joined(separator: "，")
        return HStack(spacing: 10) {
            Image(nsImage: Applications.icon(for: app.path))
                .resizable().frame(width: 32, height: 32).accessibilityHidden(true)
            if editingPath == app.path {
                AliasEditor(title: app.title, draft: names, cancel: { editingPath = nil }) { draft in
                    try launcher.setAppSearchOptions(app.path, AppSearchOptions(aliases: draft, searchable: options.searchable))
                    editingPath = nil
                    failure = nil
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(app.title).lineLimit(1).help(app.title + "\n" + app.path)
                    Button { editingPath = app.path } label: {
                        Label(names.isEmpty ? "添加别名" : names, systemImage: names.isEmpty ? "plus" : "pencil")
                            .font(.system(size: 12)).lineLimit(1)
                            .foregroundStyle(names.isEmpty ? LumenStyle.secondary : LumenStyle.accent)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("编辑" + app.title + "的别名").accessibilityValue(names)
                    .help(names.isEmpty ? "添加搜索别名" : names)
                }.frame(maxWidth: .infinity, alignment: .leading)
                controls(app, shortcut: shortcut, options: options)
            }
        }.frame(minHeight: 60)
    }

    @ViewBuilder private func controls(_ app: AppEntry, shortcut: AppShortcut?, options: AppSearchOptions) -> some View {
        if manager.conflicts.contains(app.path) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityLabel("快捷键已占用").help("快捷键已占用")
        }
        ShortcutRecorder(appShortcut: shortcut, label: app.title + " 快捷键") { bind(app, $0) }
        Menu {
            ForEach(AppShortcut.modifiers, id: \.mask) { modifier in
                Button("双击 " + modifier.name) { bind(app, .doubleTap(modifier.mask)) }
            }
            Divider()
            Button("清除快捷键") { bind(app, nil) }.disabled(shortcut == nil)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(app.title + " 快捷键选项").help("选择双击修饰键或清除快捷键")
        Divider().frame(height: 22)
        Toggle("可检索", isOn: Binding(get: { options.searchable }, set: { enabled in
            var next = options
            next.searchable = enabled
            do { try launcher.setAppSearchOptions(app.path, next); failure = nil }
            catch { failure = error.localizedDescription }
        }))
        .toggleStyle(.switch).controlSize(.small).fixedSize()
        .accessibilityLabel(app.title + " 可检索").help("在「全部」和「应用」中显示此应用")
    }

    private func bind(_ app: AppEntry, _ shortcut: AppShortcut?) {
        do { try manager.bind(app.path, to: shortcut); failure = nil }
        catch { failure = error.localizedDescription }
    }
}

private struct AliasEditor: View {
    let title: String
    @State var draft: String
    let cancel: () -> Void
    let save: (String) throws -> Void
    @FocusState private var focused: Bool
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).lineLimit(1)
                Text("多个别名用逗号分隔，留空可清除。").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                TextField("输入别名", text: $draft).textFieldStyle(.roundedBorder)
                    .focused($focused).onSubmit(commit).onExitCommand(perform: cancel)
                    .accessibilityLabel(title + "的搜索别名")
                Button("取消", action: cancel).buttonStyle(LumenButton(.secondary))
                Button("保存", action: commit).buttonStyle(LumenButton(.primary))
            }.controlSize(.small)
            if let failure { Text(failure).foregroundStyle(.orange) }
        }.padding(.vertical, 7)
        .task { await Task.yield(); focused = true }
    }

    private func commit() {
        do { try save(draft) }
        catch { failure = error.localizedDescription }
    }
}
