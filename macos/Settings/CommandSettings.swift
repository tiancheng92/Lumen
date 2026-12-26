import SwiftUI

struct CommandSettings: View {
    let launcher: Launcher
    let register: (Shortcut?, LauncherKey) throws -> Void

    @State private var query = ""
    @State private var category: CommandCategory = .all
    @State private var editingID: String?
    @State private var failure: (id: String?, message: String)?
    @FocusState private var searchFocused: Bool

    private var filteredCommands: [CommandDescriptor] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return CommandCatalog.all.filter { desc in
            guard desc.matches(category) else { return false }
            guard !term.isEmpty else { return true }
            let opt = launcher.commandOption(for: desc.hit)
            if desc.hit.title.lowercased().contains(term) { return true }
            if opt.effectiveAliases(builtIn: desc.builtInAliases).contains(where: { $0.lowercased().contains(term) }) { return true }
            if let trigger = launcher.primaryInlineTrigger(for: desc.hit), trigger.lowercased().contains(term) { return true }
            if let shortcut = currentShortcut(for: desc.hit)?.title.lowercased(), shortcut.contains(term) { return true }
            return false
        }
    }

    private var customizedCount: Int {
        CommandCatalog.all.filter { launcher.commandOption(for: $0.hit).hasBehaviorCustomization }.count
    }

    private var boundShortcutCount: Int {
        CommandCatalog.all.filter { currentShortcut(for: $0.hit) != nil }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("统一管理全部 \(CommandCatalog.all.count) 个内置命令的自定义别名、内联触发词、全局快捷键与搜索显隐。")
                    .font(.system(size: 13))
                    .fixedSize(horizontal: false, vertical: true)
                Text("当前已设快捷键 \(boundShortcutCount) 项 · 已自定义别名/内联/显隐 \(customizedCount) 项。关闭「可检索」后命令不在搜索中显示，但已绑定的全局快捷键仍生效。")
                    .font(.system(size: 12))
                    .foregroundStyle(LumenStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(searchFocused ? LumenStyle.accent : LumenStyle.secondary)
                    TextField("搜索命令名称、别名、内联触发词或快捷键", text: $query)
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
            }

            ScrollView(.horizontal, showsIndicators: false) {
                LumenSegments(selection: category, spacing: 2) { group in
                    ForEach(CommandCategory.allCases, id: \.self) { item in
                        Button { category = item } label: {
                            Text(item.rawValue)
                                .font(.system(size: 12, weight: category == item ? .semibold : .medium))
                                .lumenSegment(selected: category == item, in: group)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(Color.primary.opacity(0.055), in: LumenStyle.control)
                .overlay(LumenStyle.control.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7))
            }

            if let failure, failure.id == nil {
                settingsNotice(failure.message, kind: .error)
            }

            let results = filteredCommands
            Group {
                if results.isEmpty {
                    LumenEmptyState(
                        symbol: "magnifyingglass",
                        title: "未找到匹配的命令",
                        subtitle: "试试更短的关键词，或切换到「全部」分类。"
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(results) { desc in
                            row(desc).overlay(alignment: .top) {
                                if desc.id != results.first?.id { Divider() }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .lumenCard()
        }
        .font(.system(size: 13))
        .onChange(of: query) { failure = nil; editingID = nil }
        .onChange(of: category) { failure = nil; editingID = nil }
    }

    private func row(_ desc: CommandDescriptor) -> some View {
        let hit = desc.hit
        let opt = launcher.commandOption(for: hit)
        let shortcut = currentShortcut(for: hit)
        let errorText = shortcutError(for: hit)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                commandIcon(hit)
                if editingID == desc.id {
                    CommandInlineAliasEditor(
                        descriptor: desc,
                        option: opt,
                        cancel: { editingID = nil },
                        save: { next in
                            try launcher.setCommandOption(next, for: hit)
                            editingID = nil
                            failure = nil
                        }
                    )
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(hit.title)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(opt.enabled ? LumenStyle.ink : LumenStyle.secondary)
                                .lineLimit(1)
                            if let trigger = desc.defaultInlineTrigger {
                                let activeTrigger = opt.inlineTrigger.isEmpty ? trigger : opt.inlineTrigger
                                let inlineActive = opt.enabled && opt.inlineEnabled
                                Text(inlineActive ? "内联 · \(activeTrigger)" : (opt.enabled ? "内联已关" : "内联已停用"))
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(inlineActive ? LumenStyle.mint : LumenStyle.secondary)
                                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                                    .background((inlineActive ? LumenStyle.mint : Color.primary).opacity(0.12), in: Capsule())
                            } else if hit == .switchApps && launcher.appSwitcher.active {
                                Text("⌘Tab 已启用")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(LumenStyle.sky)
                                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                                    .background(LumenStyle.sky.opacity(0.14), in: Capsule())
                                    .help("已在「应用切换」中接管 ⌘Tab，仍可额外绑定自定义快捷键")
                            }
                        }
                        CommandAliasSummaryButton(
                            title: hit.title,
                            option: opt,
                            builtInAliases: desc.builtInAliases,
                            supportsInline: desc.supportsInline
                        ) {
                            editingID = desc.id
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if errorText != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(LumenStyle.amber)
                            .help(errorText ?? "快捷键已占用")
                    }

                    if let key = launcherKey(for: hit) {
                        ShortcutRecorder(shortcut: shortcut, onChange: { bindLauncherKey($0, for: key, id: desc.id) }, label: hit.title + " 快捷键")
                        Button { bindLauncherKey(nil, for: key, id: desc.id) } label: {
                            Image(systemName: "xmark").frame(width: 28, height: 28)
                        }
                        .buttonStyle(LumenButton(.icon))
                        .disabled(shortcut == nil && launcher.hotkeys[key]?.error == nil)
                        .help("清除快捷键")
                        Button { bindLauncherKey(key.fallback, for: key, id: desc.id) } label: {
                            Image(systemName: "arrow.counterclockwise").frame(width: 28, height: 28)
                        }
                        .buttonStyle(LumenButton(.icon))
                        .disabled(shortcut == key.fallback && launcher.hotkeys[key]?.error == nil)
                        .help("恢复默认 \(key.fallback.title)")
                    } else if let windowCmd = hit.windowCommand {
                        ShortcutRecorder(shortcut: shortcut, onChange: { bindWindowCommand($0, for: windowCmd, id: desc.id) }, label: hit.title + " 快捷键")
                        Button { bindWindowCommand(nil, for: windowCmd, id: desc.id) } label: {
                            Image(systemName: "xmark").frame(width: 28, height: 28)
                        }
                        .buttonStyle(LumenButton(.icon))
                        .disabled(shortcut == nil)
                        .help("清除快捷键")
                        if let fallback = windowCmd.defaultShortcut {
                            Button { bindWindowCommand(fallback, for: windowCmd, id: desc.id) } label: {
                                Image(systemName: "arrow.counterclockwise").frame(width: 28, height: 28)
                            }
                            .buttonStyle(LumenButton(.icon))
                            .disabled(shortcut == fallback && !launcher.windows.conflicts.contains(windowCmd))
                            .help("恢复默认 \(fallback.title)")
                        }
                    } else if CommandCatalog.hotKeyID(for: hit) != nil {
                        ShortcutRecorder(shortcut: shortcut, onChange: { bindCustomCommand($0, for: hit, id: desc.id) }, label: hit.title + " 快捷键")
                        Button { bindCustomCommand(nil, for: hit, id: desc.id) } label: {
                            Image(systemName: "xmark").frame(width: 28, height: 28)
                        }
                        .buttonStyle(LumenButton(.icon))
                        .disabled(shortcut == nil && launcher.commandHotkeys[hit.path]?.error == nil)
                        .help("清除快捷键")
                    }

                    Divider().frame(height: 22)

                    Toggle("可检索", isOn: Binding(get: { opt.enabled }, set: { enabled in
                        var next = opt
                        next.enabled = enabled
                        do { try launcher.setCommandOption(next, for: hit); failure = nil }
                        catch { failure = (desc.id, error.localizedDescription) }
                    }))
                    .labelsHidden()
                    .toggleStyle(.switch).tint(LumenStyle.primary).controlSize(.small).fixedSize()
                    .accessibilityLabel(hit.title + " 可检索")
                    .help(opt.enabled ? "可检索：在主搜索和命令列表中显示" : "已隐藏：仅可通过快捷键调用")
                }
            }
            .padding(.vertical, 7)
            .frame(minHeight: SettingsLayout.rowHeight)

            if let failure, failure.id == desc.id {
                settingsNotice(failure.message, kind: .error)
                    .padding(.bottom, 8)
            } else if let errorText {
                settingsNotice(errorText, kind: .warning)
                    .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder
    private func commandIcon(_ hit: Hit) -> some View {
        if hit == .bilibili {
            BilibiliIcon()
                .frame(width: 28, height: 28)
        } else if hit == .cloudMusic {
            CloudMusicIcon()
                .frame(width: 28, height: 28)
        } else if let details = hit.commandDetails {
            Image(systemName: details.icon)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(hit.commandColor.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
        }
    }

    private func launcherKey(for hit: Hit) -> LauncherKey? {
        if let capture = hit.captureKey { return capture }
        if hit == .lockScreen { return .lockScreen }
        return nil
    }

    private func currentShortcut(for hit: Hit) -> Shortcut? {
        if let key = launcherKey(for: hit) { return launcher.binding(for: key) }
        if let windowCmd = hit.windowCommand { return launcher.windows.shortcuts[windowCmd] }
        return launcher.commandShortcut(for: hit)
    }

    private func shortcutError(for hit: Hit) -> String? {
        if let key = launcherKey(for: hit) { return launcher.hotkeys[key]?.error }
        if let windowCmd = hit.windowCommand, launcher.windows.conflicts.contains(windowCmd) {
            return "快捷键已被其他应用占用"
        }
        return launcher.commandHotkeys[hit.path]?.error
    }

    private func bindLauncherKey(_ shortcut: Shortcut?, for key: LauncherKey, id: String) {
        do { try register(shortcut, key); failure = nil }
        catch { failure = (id, error.localizedDescription) }
    }

    private func bindWindowCommand(_ shortcut: Shortcut?, for command: WindowCommand, id: String) {
        do { try launcher.setWindowShortcut(shortcut, for: command); failure = nil }
        catch { failure = (id, error.localizedDescription) }
    }

    private func bindCustomCommand(_ shortcut: Shortcut?, for hit: Hit, id: String) {
        do { try launcher.setCommandShortcut(shortcut, for: hit); failure = nil }
        catch { failure = (id, error.localizedDescription) }
    }
}

private struct CommandAliasSummaryButton: View {
    let title: String
    let option: CommandOption
    let builtInAliases: [String]
    let supportsInline: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let activeAliases = option.effectiveAliases(builtIn: builtInAliases)
        let activeText = activeAliases.prefix(5).joined(separator: " · ")
        let labelText = option.aliasesCustomized
            ? (activeText.isEmpty ? "无别名（仅匹配标题）" : activeText)
            : (!activeText.isEmpty ? activeText : (supportsInline ? "配置别名与内联触发词" : "添加别名"))
        Button(action: action) {
            Label(labelText, systemImage: option.aliasesCustomized ? "tag.fill" : "pencil")
                .font(.system(size: 11.5)).lineLimit(1)
                .foregroundStyle(option.aliasesCustomized ? LumenStyle.accent : (hovered ? LumenStyle.ink : LumenStyle.secondary))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(hovered ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.leading, -6)
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .onHover { hovered = $0 }
        .accessibilityLabel("编辑\(title)的别名与触发词")
        .help(supportsInline ? "点击编辑别名与内联触发词" : "点击编辑别名")
    }
}

private struct CommandInlineAliasEditor: View {
    let descriptor: CommandDescriptor
    let option: CommandOption
    let cancel: () -> Void
    let save: (CommandOption) throws -> Void

    @State private var aliasesDraft: String
    @State private var triggerDraft: String
    @State private var inlineEnabled: Bool
    @State private var failure: String?
    @FocusState private var aliasFocused: Bool
    @FocusState private var triggerFocused: Bool

    init(descriptor: CommandDescriptor, option: CommandOption, cancel: @escaping () -> Void, save: @escaping (CommandOption) throws -> Void) {
        self.descriptor = descriptor
        self.option = option
        self.cancel = cancel
        self.save = save
        let initialAliases = option.effectiveAliases(builtIn: descriptor.builtInAliases)
        _aliasesDraft = State(initialValue: initialAliases.joined(separator: "，"))
        _triggerDraft = State(initialValue: option.inlineTrigger)
        _inlineEnabled = State(initialValue: option.inlineEnabled)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(descriptor.hit.title).font(.system(size: 14, weight: .semibold))
                Text("多个别名用逗号分隔，可直接增删内置别名")
                    .font(.system(size: 11.5))
                    .foregroundStyle(LumenStyle.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 8) {
                Text("别名").font(.system(size: 12, weight: .medium)).foregroundStyle(LumenStyle.secondary).frame(width: 48, alignment: .leading)
                TextField("输入别名，逗号分隔", text: $aliasesDraft)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 9).frame(height: 28)
                    .lumenField(focused: aliasFocused)
                    .focused($aliasFocused)
                    .onSubmit(commit)
                    .onExitCommand(perform: cancel)
            }
            if let defaultTrigger = descriptor.defaultInlineTrigger {
                HStack(spacing: 8) {
                    Text("触发词").font(.system(size: 12, weight: .medium)).foregroundStyle(LumenStyle.secondary).frame(width: 48, alignment: .leading)
                    TextField("默认：\(defaultTrigger)（留空使用默认）", text: $triggerDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                        .padding(.horizontal, 9).frame(height: 28)
                        .lumenField(focused: triggerFocused)
                        .focused($triggerFocused)
                        .disabled(!inlineEnabled)
                        .onSubmit(commit)
                        .onExitCommand(perform: cancel)
                    Toggle("启用内联", isOn: $inlineEnabled)
                        .toggleStyle(.switch).tint(LumenStyle.primary).controlSize(.small).fixedSize()
                }
            }
            HStack(spacing: 8) {
                let parsedDraft = CommandOption.parseAliases(aliasesDraft)
                let draftModified = parsedDraft.map { $0.lowercased() } != descriptor.builtInAliases.map { $0.lowercased() }
                    || !triggerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !inlineEnabled
                if option.aliasesCustomized || !option.inlineTrigger.isEmpty || !option.inlineEnabled || draftModified {
                    Button("恢复默认") {
                        aliasesDraft = descriptor.builtInAliases.joined(separator: "，")
                        triggerDraft = ""
                        inlineEnabled = true
                        var next = option
                        next.aliases = []
                        next.aliasesCustomized = false
                        next.inlineTrigger = ""
                        next.inlineEnabled = true
                        do { try save(next) }
                        catch { failure = error.localizedDescription }
                    }
                    .buttonStyle(LumenButton(.secondary))
                }
                Spacer()
                Button("取消", action: cancel).buttonStyle(LumenButton(.secondary))
                Button("保存", action: commit).buttonStyle(LumenButton(.primary))
            }
            .controlSize(.small)
            if let failure { settingsNotice(failure, kind: .error) }
        }
        .padding(.vertical, 6)
        .task { await Task.yield(); aliasFocused = true }
    }

    private func commit() {
        var next = option
        let parsed = CommandOption.parseAliases(aliasesDraft)
        if parsed.map({ $0.lowercased() }) == descriptor.builtInAliases.map({ $0.lowercased() }) {
            next.aliases = []
            next.aliasesCustomized = false
        } else {
            next.aliases = parsed
            next.aliasesCustomized = true
        }
        next.inlineTrigger = triggerDraft
        next.inlineEnabled = inlineEnabled
        do { try save(next) }
        catch { failure = error.localizedDescription }
    }
}
