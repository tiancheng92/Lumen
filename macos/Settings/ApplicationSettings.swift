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
    @State private var failure: (path: String?, message: String)?
    @State private var trusted = AXIsProcessTrusted()
    @FocusState private var searchFocused: Bool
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
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("可用原名或别名搜索应用。关闭「可检索」后，应用会从「全部」和「应用」中隐藏，快捷键仍有效。")
                    .font(.system(size: 13))
                    .fixedSize(horizontal: false, vertical: true)
                Text("点击按键框，输入组合键或连按两次修饰键。应用在前台时，再次触发可最小化当前窗口。")
                    .font(.system(size: 12))
                    .foregroundStyle(LumenStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !trusted {
                HStack(spacing: 12) {
                    settingsNotice("双击修饰键和最小化窗口需要辅助功能权限。", kind: .warning)
                    Spacer(minLength: 8)
                    Button("打开系统设置…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .lumenCard()
            }
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(searchFocused ? LumenStyle.accent : LumenStyle.secondary)
                    TextField("搜索应用名称、别名或拼音", text: $query)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(LumenStyle.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空搜索")
                    }
                }
                .padding(.horizontal, 11).frame(height: 34)
                .lumenField(focused: searchFocused)

                if !manager.conflicts.isEmpty {
                    Button("重试被占用的快捷键") {
                        failure = nil
                        manager.retry { launcher.shortcutOwner(for: $0, registeredOnly: true) != nil }
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
            }
            if let failure, failure.path == nil { settingsNotice(failure.message, kind: .error) }
            let results = filteredApps
            Group {
                if results.isEmpty {
                    LumenEmptyState(
                        symbol: launcher.apps.isEmpty ? "square.grid.2x2" : "magnifyingglass",
                        title: launcher.apps.isEmpty ? "正在读取应用…" : "未找到匹配的应用",
                        loading: launcher.apps.isEmpty
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(results, id: \.path) { app in
                            row(app).overlay(alignment: .top) {
                                if app.path != results.first?.path { Divider() }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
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
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: Applications.icon(for: app.path))
                    .resizable().frame(width: 32, height: 32).accessibilityHidden(true)
                if editingPath == app.path {
                    AliasEditor(title: app.title, draft: names, cancel: { editingPath = nil }) { draft in
                        try launcher.setAppSearchOptions(app.path, AppSearchOptions(aliases: draft, searchable: options.searchable))
                        editingPath = nil
                        failure = nil
                    }
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.title).font(.system(size: 14, weight: .medium)).lineLimit(1).help(app.title + "\n" + app.path)
                        AliasTagButton(title: app.title, names: names) { editingPath = app.path }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    controls(app, shortcut: shortcut, options: options)
                }
            }
            .padding(.vertical, 6)
            .frame(minHeight: SettingsLayout.rowHeight)
            if let failure, failure.path == app.path {
                settingsNotice(failure.message, kind: .error)
                    .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder private func controls(_ app: AppEntry, shortcut: AppShortcut?, options: AppSearchOptions) -> some View {
        if manager.conflicts.contains(app.path) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LumenStyle.amber)
                .accessibilityLabel("快捷键已占用").help("快捷键已占用")
        }
        ShortcutRecorder(appShortcut: shortcut, label: app.title + " 快捷键") { bind(app, $0) }
        if shortcut != nil {
            Button { bind(app, nil) } label: {
                Image(systemName: "xmark").frame(width: 28, height: 28)
            }
            .buttonStyle(LumenButton(.icon))
            .accessibilityLabel("清除" + app.title + "快捷键")
            .help("清除快捷键")
        }
        AppShortcutMenu(appTitle: app.title, hasShortcut: shortcut != nil) { bind(app, $0) }
        Divider().frame(height: 22)
        Toggle("可检索", isOn: Binding(get: { options.searchable }, set: { enabled in
            var next = options
            next.searchable = enabled
            do { try launcher.setAppSearchOptions(app.path, next); failure = nil }
            catch { failure = (app.path, error.localizedDescription) }
        }))
        .labelsHidden()
        .toggleStyle(.switch).tint(LumenStyle.primary).controlSize(.small).fixedSize()
        .accessibilityLabel(app.title + " 可检索")
        .help(options.searchable ? "可检索：在「全部」和「应用」中显示此应用" : "已隐藏：仅可通过快捷键启动")
    }

    private func bind(_ app: AppEntry, _ shortcut: AppShortcut?) {
        if case .key(let key) = shortcut, let owner = launcher.shortcutOwner(for: key, excludingApp: app.path) {
            failure = (app.path, "\(key.title) 已被「\(owner)」占用。")
            return
        }
        do { try manager.bind(app.path, to: shortcut); failure = nil }
        catch { failure = (app.path, error.localizedDescription) }
    }
}

private struct AliasTagButton: View {
    let title: String
    let names: String
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Label(names.isEmpty ? "添加别名" : names, systemImage: names.isEmpty ? "plus" : "pencil")
                .font(.system(size: 12)).lineLimit(1)
                .foregroundStyle(names.isEmpty ? (hovered ? LumenStyle.ink : LumenStyle.secondary) : LumenStyle.accent)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(hovered ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.leading, -6)
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .onHover { hovered = $0 }
        .accessibilityLabel("编辑" + title + "的别名").accessibilityValue(names)
        .help(names.isEmpty ? "添加搜索别名" : names)
    }
}

private struct AppShortcutMenu: View {
    let appTitle: String
    let hasShortcut: Bool
    let select: (AppShortcut?) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Menu {
            ForEach(AppShortcut.modifiers, id: \.mask) { modifier in
                Button("双击 " + modifier.name) { select(.doubleTap(modifier.mask)) }
            }
            Divider()
            Button("清除快捷键") { select(nil) }.disabled(!hasShortcut)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 14, weight: .medium))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .tint(hovered ? LumenStyle.ink : LumenStyle.secondary)
        .fixedSize()
        .frame(width: 28, height: 28)
        .background(hovered ? Color.primary.opacity(0.08) : .clear, in: LumenStyle.control)
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .onHover { hovered = $0 }
        .accessibilityLabel(appTitle + " 快捷键选项").help("选择双击修饰键或清除快捷键")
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
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                Text("多个别名用逗号分隔，留空可清除。").font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
            }
            HStack(spacing: 8) {
                TextField("输入别名", text: $draft)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 9).frame(height: 28)
                    .lumenField(focused: focused)
                    .focused($focused).onSubmit(commit).onExitCommand(perform: cancel)
                    .accessibilityLabel(title + "的搜索别名")
                Button("取消", action: cancel).buttonStyle(LumenButton(.secondary))
                Button("保存", action: commit).buttonStyle(LumenButton(.primary))
            }.controlSize(.small)
            if let failure { settingsNotice(failure, kind: .error) }
        }.padding(.vertical, 6)
        .task { await Task.yield(); focused = true }
    }

    private func commit() {
        do { try save(draft) }
        catch { failure = error.localizedDescription }
    }
}
