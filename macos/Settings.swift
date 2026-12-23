import ApplicationServices
import ServiceManagement
import SwiftUI

enum SettingsPage: String, CaseIterable {
    case general = "通用"
    case appearance = "外观"
    case widgets = "小组件"
    case applications = "应用管理"
    case switcher = "应用切换"
    case windows = "窗口管理"
    case files = "文件搜索"
    case clipboard = "剪贴板"
    case capture = "截图与录屏"
    case translation = "翻译"
    case model = "大模型"
    case passwords = "1Password"

    static let groups: [(title: String, pages: [SettingsPage])] = [
        ("偏好设置", [.general, .appearance, .widgets]),
        ("应用与窗口", [.applications, .switcher, .windows]),
        ("文件与内容", [.files, .clipboard, .capture]),
        ("服务与集成", [.translation, .model, .passwords])
    ]

    var tint: Color {
        switch self {
        case .general, .windows, .passwords: LumenStyle.accent
        case .appearance, .applications, .model: LumenStyle.violet
        case .widgets, .switcher, .translation: LumenStyle.mint
        case .files, .clipboard: LumenStyle.amber
        case .capture: LumenStyle.coral
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintpalette"
        case .widgets: "rectangle.3.group"
        case .applications: "square.grid.2x2"
        case .switcher: "square.stack.3d.up"
        case .windows: "macwindow.on.rectangle"
        case .capture: "viewfinder"
        case .files: "folder.badge.gearshape"
        case .clipboard: "clipboard"
        case .model: "cpu"
        case .translation: "character.bubble"
        case .passwords: "lock.shield"
        }
    }
}

private struct ExclusionPatterns: View {
    let launcher: Launcher
    @State private var editing = false
    @State private var draft = ""
    @State private var failure: String?

    var body: some View {
        let patterns = launcher.folders.patterns
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("排除规则 · \(patterns.count)").fontWeight(.medium)
                Spacer()
                if editing {
                    Button("取消") { editing = false }
                    Button("保存规则", action: save).buttonStyle(LumenButton(.primary))
                } else {
                    Button(patterns.isEmpty ? "添加规则" : "编辑规则") {
                        draft = patterns.joined(separator: "\n")
                        failure = nil
                        editing = true
                    }
                }
            }
            Text("默认跳过 .git 目录，按目录层级读取 .gitignore 和 .ignore，并遵循 Git 全局排除规则和仓库的 .git/info/exclude。")
                .foregroundStyle(LumenStyle.secondary).fixedSize(horizontal: false, vertical: true)
            if editing {
                Text(verbatim: "全局规则用换行或逗号分隔，例如 *.tmp, **/cache/**。")
                    .foregroundStyle(LumenStyle.secondary)
                TextEditor(text: $draft)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(height: 156).padding(6)
                    .scrollContentBackground(.hidden)
                    .background(.black.opacity(0.2), in: LumenStyle.control)
                    .accessibilityLabel("文件排除规则")
                if let failure { Text(failure).foregroundStyle(.orange) }
            } else {
                ForEach(patterns, id: \.self) { pattern in
                    Divider()
                    Text(pattern).textSelection(.enabled)
                }
            }
        }
        .font(.system(size: 13))
        .padding(.vertical, 12)
    }

    private func save() {
        var next = launcher.folders
        next.patterns = IndexFolders.parsePatterns(draft)
        do { try launcher.apply(next); editing = false }
        catch { failure = error.localizedDescription }
    }
}

private struct TranslationSettings: View {
    let store: Store
    let configureModel: () -> Void
    @State private var first = ""
    @State private var second = ""
    @State private var saved = ""
    @State private var model = ""
    @State private var error = ""

    var body: some View {
        let pair = first + ":" + second
        VStack(alignment: .leading, spacing: 12) {
            Text("常用语言").font(.system(size: 14, weight: .semibold))
            VStack(spacing: 12) {
                HStack {
                    Text("首选语言")
                    Spacer()
                    LanguagePicker(label: "首选语言", prompt: "请选择", selection: $first).frame(width: 170)
                }
                Divider()
                HStack {
                    Text("第二语言")
                    Spacer()
                    LanguagePicker(label: "第二语言", prompt: "请选择", selection: $second).frame(width: 170)
                }
            }.padding(16).lumenCard()
            if let languages = TranslationLanguages(rawValue: pair) {
                let target = TranslationLanguages.name(languages.first)
                let alternate = TranslationLanguages.name(languages.second)
                Text("文本翻译时，\(target)默认译为\(alternate)，其他语言默认译为\(target)。画框翻译始终译为\(target)。")
                    .foregroundStyle(LumenStyle.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                else if !first.isEmpty && first == second { Text("请选择两种不同的语言").foregroundStyle(.orange) }
                else if pair == saved { Label("已保存", systemImage: "checkmark").foregroundStyle(.tint) }
                Spacer()
                Button("保存语言") {
                    do {
                        try store.set("translation_languages", pair)
                        saved = pair
                        error = ""
                    } catch { self.error = error.localizedDescription }
                }
                .buttonStyle(LumenButton(.primary)).controlSize(.large)
                .disabled(pair == saved || TranslationLanguages(rawValue: pair) == nil)
            }
            Divider()
            HStack {
                Label(model.isEmpty ? "尚未配置大模型" : model, systemImage: "cpu")
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("大模型设置…", action: configureModel)
            }
            Text("提交文本或完成框选后，文字会发送给模型，可能产生费用。截图保留在本机。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 13))
        .onAppear {
            do {
                model = try store.get("model_name")
                saved = try store.get("translation_languages")
                if let languages = TranslationLanguages(rawValue: saved) {
                    first = languages.first
                    second = languages.second
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}

@Observable private final class SettingsNavigation {
    var page = SettingsPage.general
    var open = false
}

final class SettingsWindow: NSWindow {
    private let launcher: Launcher
    private let navigation = SettingsNavigation()

    init(launcher: Launcher, register: @escaping (Shortcut?, LauncherKey) throws -> Void) {
        self.launcher = launcher
        super.init(contentRect: NSRect(x: 0, y: 0, width: 920, height: 680),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        title = "Lumen 设置"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        isRestorable = false
        appearance = NSAppearance(named: .darkAqua)
        let host = NSHostingView(rootView: SettingsView(window: self, navigation: navigation, launcher: launcher, register: register))
        host.sizingOptions = [.minSize]
        host.safeAreaRegions = []
        contentView = host
        center()
    }

    func show(_ page: SettingsPage?) {
        if let page { navigation.page = page }
        navigation.open = true
        makeKeyAndOrderFront(nil)
    }

    override func close() {
        navigation.open = false
        super.close()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true,
           let shortcut = Shortcut(event: event) {
            if shortcut == launcher.shortcut {
                if !event.isARepeat { launcher.show() }
                return
            }
            if shortcut == launcher.clipboard.shortcut {
                if !event.isARepeat { launcher.showClipboard() }
                return
            }
            if launcher.handleScreenShortcut(shortcut, repeating: event.isARepeat) { return }
            // Some key events reach the field editor without a key-equivalent pass.
            if handleEditing(event) { return }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return handleEditing(event) || super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

private struct SettingsView: View {
    unowned let window: SettingsWindow
    let navigation: SettingsNavigation
    let launcher: Launcher
    let register: (Shortcut?, LauncherKey) throws -> Void
    @State private var login = SMAppService.mainApp.status
    @State private var error: String?
    @State private var shortcutFailure: (action: LauncherKey, message: String)?
    @State private var accountDraft = ""
    @State private var accountError: String?
    @State private var confirmClear = false
    @State private var pendingRetention: Int?
    @State private var canPaste = false
    @State private var canCapture = false
    @State private var diskAccess = FullDiskAccess.unknown

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: navigation.page.icon)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(navigation.page.tint)
                        .frame(width: 34, height: 34)
                        .background(navigation.page.tint.opacity(0.16).gradient, in: LumenStyle.control)
                        .accessibilityHidden(true)
                    Text(navigation.page.rawValue).font(.system(size: 21, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if navigation.open && navigation.page == .files {
                        indexStatus.task(id: launcher.folders.roots.isEmpty) { await launcher.observeIndex() }
                        Button("重建索引", systemImage: "arrow.clockwise") {
                            update { try launcher.rebuildIndex() }
                        }
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        .disabled(!launcher.canRebuildIndex)
                        .help("跳过缓存，按当前索引范围和排除规则重新扫描")
                    }
                }
                .padding(.horizontal, 26).frame(height: 72)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch navigation.page {
                        case .general:
                            general
                        case .appearance:
                            appearanceSettings
                        case .widgets:
                            WidgetSettings(launcher: launcher)
                        case .applications:
                            ApplicationSettings(launcher: launcher, window: window)
                        case .switcher:
                            switcherSettings.padding(.horizontal, 16).lumenCard()
                            if let error { Text(error).foregroundStyle(.orange) }
                        case .windows:
                            WindowSettings(manager: launcher.windows, window: window)
                        case .capture:
                            captureSettings
                        case .files:
                            folderList(excluding: false)
                            folderList(excluding: true)
                            diskAccessSettings
                        case .clipboard:
                            clipboardSettings
                        case .model:
                            ModelSettings(store: launcher.store)
                        case .translation:
                            shortcutRow("画框翻译快捷键", for: .imageTranslation, failure: launcher.imageTranslationError)
                                .padding(.horizontal, 16).lumenCard()
                            if let error { Text(error).foregroundStyle(.orange) }
                            TranslationSettings(store: launcher.store) { navigation.page = .model }
                        case .passwords:
                            passwordAccountSettings
                        }
                        if navigation.page == .files, let error {
                            Label(error, systemImage: "exclamationmark.circle")
                                .foregroundStyle(.orange).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 26).padding(.top, 2).padding(.bottom, 24)
                }
                .id(navigation.page)
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 760, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .background(LinearGradient(colors: [navigation.page.tint.opacity(0.075), .clear],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .background(LumenStyle.background)
        .tint(LumenStyle.accent)
        .environment(\.colorScheme, .dark)
        .onChange(of: navigation.open, initial: true) { _, open in
            if open { syncLogin() }
        }
        .onChange(of: navigation.page) {
            error = nil
            shortcutFailure = nil
            guard window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            // Crossfade the rendered pages without laying out every control on every frame.
            let transition = CATransition()
            transition.duration = 0.15
            transition.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.contentView?.layer?.add(transition, forKey: "page")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
            if navigation.open && navigation.page == .general { syncLogin() }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Lumen").font(.system(size: 17, weight: .semibold))
                    Text("流光一闪").font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
                }
            }.padding(.leading, 18).padding(.top, 34).padding(.bottom, 14)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) {
                        ForEach(SettingsPage.groups, id: \.title) { group in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.title).font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(LumenStyle.secondary).padding(.leading, 10).padding(.bottom, 3)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(group.pages, id: \.self) { page in
                                    sidebarButton(page).id(page)
                                }
                            }
                        }
                    }.padding(.horizontal, 11).padding(.vertical, 2)
                }
                .onChange(of: navigation.page, initial: true) { _, page in proxy.scrollTo(page) }
            }
            Divider().padding(.horizontal, 18)
            Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                .font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 21).frame(height: 36)
        }
        .frame(width: 202)
        .background(LumenStyle.background.opacity(0.64))
    }

    private func sidebarButton(_ page: SettingsPage) -> some View {
        let selected = navigation.page == page
        return Button { if !selected { navigation.page = page } } label: {
            HStack(spacing: 10) {
                Image(systemName: page.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(page.tint)
                    .frame(width: 22, height: 22)
                    .background(page.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
                Text(page.rawValue).font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(selected ? Color.white : Color.white.opacity(0.88))
                Spacer()
            }
            .padding(.horizontal, 9).frame(height: 33)
            .background {
                if selected {
                    LumenStyle.control.fill(LinearGradient(colors: [page.tint.opacity(0.20), page.tint.opacity(0.07)],
                                                           startPoint: .leading, endPoint: .trailing))
                        .overlay(LumenStyle.control.strokeBorder(page.tint.opacity(0.25), lineWidth: 0.7))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var resetDescription: String {
        switch launcher.resetDelay {
        case 0: "收起窗口时清空输入，切回「全部」标签。"
        case -1: "重新打开窗口时恢复上次的页面、输入和标签。"
        default: "收起窗口后开始计时。到时清空输入，返回「全部」标签。"
        }
    }

    @ViewBuilder private var general: some View {
        Text("启动与搜索").font(.headline)
        VStack(spacing: 0) {
            HStack {
                caption("登录时启动", "登录 Mac 后在后台运行 Lumen")
                Spacer()
                Toggle("登录时启动", isOn: Binding(get: { login == .enabled }, set: setLogin))
                    .labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary).accessibilityLabel("登录时启动")
            }.frame(minHeight: 62)
            if login == .requiresApproval {
                Button("在系统设置中允许 Lumen 登录时启动") { SMAppService.openSystemSettingsLoginItems() }
                    .buttonStyle(.link).padding(.bottom, 12)
            }
            Divider()
            HStack(spacing: 12) {
                caption("返回主搜索", resetDescription)
                Spacer()
                Picker("返回主搜索", selection: Binding(get: { launcher.resetDelay }, set: { seconds in
                    update { try launcher.setResetDelay(seconds) }
                })) {
                    ForEach(Launcher.resetDelays, id: \.self) { seconds in
                        Text(seconds < 0 ? "从不" : seconds == 0 ? "立即" : "\(seconds) 秒后").tag(seconds)
                    }
                }.labelsHidden().fixedSize().accessibilityHint(resetDescription)
            }.frame(minHeight: 62)
        }.padding(.horizontal, 16).lumenCard()
        if launcher.resetDelay != 0 {
            Text("剪贴板和 1Password 页面不会自动恢复。退出 Lumen 后不保留页面和输入。")
                .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text("全局快捷键").font(.headline)
        VStack(spacing: 0) {
            shortcutRow("搜索窗口", for: .search)
            Divider()
            shortcutRow("锁定屏幕", for: .lockScreen, failure: launcher.lockScreenError)
        }.padding(.horizontal, 16).lumenCard()
        if let error {
            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange).font(.system(size: 13))
        }
        Text("搜索窗口内的操作").font(.headline)
        VStack(spacing: 0) {
            keyHint("切换搜索标签", "Tab", "⇧Tab")
            Divider()
            keyHint("在访达中显示所选应用或文件", "⌘", "↵")
            Divider()
            keyHint("打开设置", "⌘", ",")
            Divider()
            keyHint("使用 Google 搜索", "gs", "空格或 Tab", "搜索词", "↵")
        }
        .padding(.horizontal, 16).lumenCard()
        Text("选中「翻译」或「Google 搜索」时，按 Tab 进入输入框。")
            .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
    }

    private var diskAccessSettings: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                caption("完全磁盘访问权限", "用于搜索受保护的文件和检查应用卸载残留")
                Spacer()
                Label(diskAccess.rawValue, systemImage: diskAccess == .available ? "checkmark.circle.fill" : "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(diskAccess == .available ? Color.green : .orange)
                    .help("根据受保护文件的访问结果判断，以系统设置为准。更改后可能需要重启 Lumen。")
                Button("打开系统设置…") {
                    error = nil
                    Task {
                        do { try await FullDiskAccess.openSettings() }
                        catch { self.error = "请在「系统设置 → 隐私与安全 → 完全磁盘访问权限」中管理 Lumen。" }
                    }
                }
                .help("如停在「隐私与安全」，请选择「完全磁盘访问权限」。")
                .accessibilityHint("打开完全磁盘访问权限页面")
            }
            .frame(minHeight: 62)
            .onAppear { diskAccess = FullDiskAccess.check() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
                diskAccess = FullDiskAccess.check()
            }
        }
        .padding(.horizontal, 16).lumenCard()
    }

    private var switcherSettings: some View {
        let switcher = launcher.appSwitcher
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                caption("用 ⌘Tab 打开 Lumen 切换器", "按住 ⌘，用 Tab 或 ⇧Tab 切换应用，松开 ⌘ 确认。")
                Spacer()
                Toggle("用 ⌘Tab 打开 Lumen 切换器", isOn: Binding(get: { switcher.enabled }, set: { enabled in
                    do { try switcher.setEnabled(enabled); error = nil }
                    catch { self.error = error.localizedDescription }
                })).labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary).accessibilityLabel("用 ⌘Tab 打开 Lumen 切换器")
            }
            Divider()
            HStack {
                caption("切换器样式", switcher.style == .ring ? "内圈选应用，外圈选窗口、标签页或操作" : "每个应用一张预览，按 ↑↓ 切换窗口")
                Spacer()
                Picker("切换器样式", selection: Binding(get: { switcher.style }, set: { style in
                    do { try switcher.setStyle(style); error = nil }
                    catch { self.error = error.localizedDescription }
                })) {
                    Text("窗口预览").tag(SwitcherStyle.row)
                    Text("圆环").tag(SwitcherStyle.ring)
                }.pickerStyle(.segmented).tint(LumenStyle.primary).labelsHidden().frame(width: 165)
            }
            if switcher.style == .ring {
                Text("用 ↑ ↓ 选择窗口或操作，滚动翻页。浅蓝色图标表示应用操作。")
                    .font(.caption).foregroundStyle(LumenStyle.secondary)
            }
            if switcher.style == .row && !canCapture {
                Button("窗口预览需要屏幕录制权限，前往「截图与录屏」…") { navigation.page = .capture }
                    .buttonStyle(.link)
            }
            if switcher.enabled && !switcher.active {
                HStack {
                    Text("暂由系统切换，请允许 Lumen 使用辅助功能。").font(.caption).foregroundStyle(.orange)
                    Button("打开系统设置…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }
                    Button("重试") { switcher.updateTap() }
                }.controlSize(.small)
            }
        }
        .padding(.vertical, 14)
        .onAppear { switcher.updateTap(); canCapture = CGPreflightScreenCaptureAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
            guard navigation.open else { return }
            switcher.updateTap()
            canCapture = CGPreflightScreenCaptureAccess()
        }
    }

    @ViewBuilder private var captureSettings: some View {
        Text("截图与录屏快捷键").font(.headline)
        VStack(spacing: 0) {
            shortcutRow("截图", for: .capture, failure: launcher.captureError)
            Divider()
            shortcutRow("录屏", for: .recording, failure: launcher.recordingError)
        }.padding(.horizontal, 16).lumenCard()
        Text("录屏时，单击窗口选择整个应用，拖动选择区域，按 F 选择全屏。按回车开始，再按录屏快捷键停止并保存到「下载」文件夹。")
            .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary).fixedSize(horizontal: false, vertical: true)
        Text("按键显示").font(.headline)
        VStack(spacing: 0) {
            HStack {
                caption("在桌面右下角显示按键", "录屏时暂停桌面显示。视频中的按键由录屏工具条上的「按键」控制。")
                Spacer()
                Toggle("按键显示", isOn: Binding(get: { launcher.keyDisplay.enabled }, set: { enabled in
                    update { try launcher.keyDisplay.setEnabled(enabled) }
                })).labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary).accessibilityLabel("桌面按键显示")
            }.frame(minHeight: 64)
        }.padding(.horizontal, 16).lumenCard()
        if let error {
            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
        }
        Text("识别、矫正与翻译").font(.headline)
        VStack(spacing: 0) {
            shortcutRow("框选 OCR", for: .ocr, failure: launcher.ocrError)
            Divider()
            shortcutRow("文档矫正", for: .document, failure: launcher.documentError)
            Divider()
            shortcutRow("画框翻译", for: .imageTranslation, failure: launcher.imageTranslationError)
        }.padding(.horizontal, 16).lumenCard()
        Text("系统权限").font(.headline)
        VStack(spacing: 0) {
            HStack {
                caption("屏幕录制权限", "截图、录屏、文字与文档处理和窗口预览需要此权限。")
                Spacer()
                Label(canCapture ? "已授权" : "未授权", systemImage: canCapture ? "checkmark.circle.fill" : "info.circle")
                    .font(.system(size: 12)).foregroundStyle(canCapture ? Color.green : .orange)
                Button("打开系统设置…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }.frame(minHeight: 64)
        }
        .padding(.horizontal, 16).lumenCard()
        .onAppear { canCapture = CGPreflightScreenCaptureAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
            canCapture = CGPreflightScreenCaptureAccess()
        }
        if !canCapture {
            Text("授权后，请按系统提示重新打开 Lumen。")
                .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
        }
        Text("截图操作").font(.headline)
        VStack(spacing: 0) {
            keyHint("选择整个屏幕", "F")
            Divider()
            keyHint("选区后开始长截图", "S")
            Divider()
            keyHint("单击放置序号，双击序号编辑右侧批注", "N")
            Divider()
            keyHint("复制截图", "↵")
            Divider()
            keyHint("将截图保存到「下载」文件夹", "⌘", "S")
            Divider()
            keyHint("贴图置顶", "P")
            Divider()
            keyHint("取消截图", "Esc")
        }
        .padding(.horizontal, 16).lumenCard()
    }

    private var passwordAccountSettings: some View {
        let saved = launcher.passwordAccounts.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 14) {
            Text("在 1Password 的「设置 → 开发者」中开启「与 1Password SDK 集成」，再填写要搜索的账户。")
                .fixedSize(horizontal: false, vertical: true)
            caption("1Password 账户", "多个账户用逗号或换行分隔。请勿输入密码或令牌。")
            HStack(spacing: 12) {
                TextField("账户名或 UUID", text: $accountDraft, axis: .vertical)
                    .lineLimit(1...3).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("1Password 账户名或 UUID")
                    .onChange(of: accountDraft) { accountError = nil }
                Button("保存") {
                    do {
                        try launcher.savePasswordAccounts(accountDraft)
                        accountDraft = launcher.passwordAccounts.joined(separator: ", ")
                        accountError = nil
                    } catch { accountError = error.localizedDescription }
                }
                .buttonStyle(LumenButton(.secondary))
                .disabled(accountDraft == saved)
            }
            if let accountError {
                Text(accountError).font(.system(size: 12)).foregroundStyle(.orange)
            }
        }
        .padding(16).lumenCard()
        .onAppear { accountDraft = saved }
        .onChange(of: navigation.open) { accountDraft = saved }
    }

    private func keyHint(_ text: String, _ keys: String...) -> some View {
        HStack(spacing: 4) {
            Text(text)
            Spacer()
            ForEach(keys, id: \.self) { Text($0).lumenKey() }
        }.frame(height: 37)
    }

    private func caption(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 14, weight: .medium))
            Text(detail).font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
        }
    }

    private var indexStatus: some View {
        let status = launcher.status
        let warning = !status.scanning && status.errors > 0
        return HStack(spacing: 6) {
            Circle().fill(warning ? Color.orange : LumenStyle.accent).frame(width: 7, height: 7)
            if launcher.folders.roots.isEmpty {
                Text("未设置索引范围")
            } else if warning {
                Text("已索引 \(status.count.formatted()) 项 · \(status.errors) 个错误")
            } else {
                Text("\(status.scanning ? "正在索引" : "已索引") \(status.count.formatted()) 项")
            }
        }.font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
    }

    private func folderList(excluding: Bool) -> some View {
        let title = excluding ? "排除目录" : "索引范围"
        let paths = excluding ? launcher.folders.excluded : launcher.folders.roots
        return VStack(spacing: 0) {
            HStack {
                caption(title, excluding ? "跳过所选文件夹及其子目录，以及符合排除规则的项目" : "搜索这些文件夹内的文件和子目录")
                Spacer()
                Button { chooseFolders(excluding: excluding) } label: {
                    Image(systemName: "plus").font(.system(size: 14, weight: .medium))
                        .frame(width: 27, height: 27)
                }.buttonStyle(LumenButton(.icon)).accessibilityLabel("添加" + title).help("添加" + title)
            }.frame(height: 66)
            if paths.isEmpty && !excluding {
                Divider()
                Text("尚未添加文件夹，应用搜索仍可使用")
                    .font(.system(size: 13)).foregroundStyle(LumenStyle.secondary)
                    .frame(maxWidth: .infinity, minHeight: 45, alignment: .leading)
            }
            ForEach(paths, id: \.self) { path in
                Divider()
                HStack(spacing: 9) {
                    Image(systemName: excluding ? "folder.badge.minus" : "folder")
                        .foregroundStyle(excluding ? Color.orange : LumenStyle.secondary)
                    Text(path).lineLimit(1).truncationMode(.middle).help(path)
                    Spacer()
                    Button { save(paths.filter { $0 != path }, excluding: excluding) } label: {
                        Image(systemName: "minus.circle").frame(width: 27, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(LumenStyle.secondary)
                    .accessibilityLabel("从\(title)移除 \(path)").help("从\(title)移除")
                }.frame(height: 42)
            }
            if excluding {
                Divider()
                ExclusionPatterns(launcher: launcher)
            }
        }.padding(.horizontal, 16).lumenCard()
    }

    private func chooseFolders(excluding: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = excluding ? "排除" : "添加"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK else { return }
            var paths = excluding ? launcher.folders.excluded : launcher.folders.roots
            for url in panel.urls {
                let path = url.resolvingSymlinksInPath().path
                if !paths.contains(path) { paths.append(path) }
            }
            save(paths, excluding: excluding)
        }
    }

    private func save(_ paths: [String], excluding: Bool) {
        var next = launcher.folders
        if excluding { next.excluded = paths } else { next.roots = paths }
        do { try launcher.apply(next); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private func shortcutRow(_ label: String, for action: LauncherKey, failure: String? = nil) -> some View {
        let shortcut = launcher.binding(for: action)
        let canClear = action == .lockScreen
        let hint = switch action {
        case .search: "按一次打开搜索，再按一次收起窗口。"
        case .lockScreen where shortcut == action.fallback: "⌘L 会锁定 Mac，浏览器将无法用它定位地址栏。"
        case .lockScreen where shortcut == nil: "未设置全局快捷键，仍可通过搜索或菜单栏锁屏。"
        case .capture: "选区后可标注。按 ⌘S 直接保存到「下载」文件夹。"
        case .recording: "系统声音和麦克风可独立开关。两项都关闭时只录画面。"
        case .ocr: "在本机识别文字，置顶截图后可选取并复制。"
        case .document where shortcut == action.fallback: "矫正倾斜页面。⌃⌘D 可能与系统查词快捷键冲突。"
        case .document: "调整文档四角后按回车置顶，按空格对照原图。"
        case .imageTranslation: "将选区文字发送给模型，译为「翻译」中设置的首选语言。"
        case .clipboard: "显示或收起剪贴板历史。"
        default: "点击右侧按键框更改快捷键，按 Esc 取消"
        }
        let warning = shortcutFailure?.action == action ? shortcutFailure?.message :
            failure ?? (shortcut == nil && !canClear ? "快捷键未生效，请录制其他组合。" : nil)
        func apply(_ choice: Shortcut?) {
            do {
                try register(choice, action)
                shortcutFailure = nil
            } catch { shortcutFailure = (action, error.localizedDescription) }
        }
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                caption(label, hint)
                Spacer()
                ShortcutRecorder(shortcut: shortcut, onChange: { apply($0) }, label: label)
                if canClear && (shortcut != nil || failure != nil) {
                    Button { apply(nil) } label: {
                        Image(systemName: "xmark").frame(width: 30, height: 30)
                    }.buttonStyle(LumenButton(.icon)).accessibilityLabel("清除\(label)").help("清除\(label)")
                }
                Button { apply(action.fallback) } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 30, height: 30)
                }.buttonStyle(LumenButton(.icon)).accessibilityLabel("恢复默认\(label)").help("恢复为 \(action.fallback.title)")
            }.frame(minHeight: 62)
            if let warning {
                Label(warning, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 12)
            }
        }
    }

    private func update(_ work: () throws -> Void) {
        do { try work(); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private func syncLogin() {
        login = SMAppService.mainApp.status
        let enabled = login == .enabled ? "1" : "0"
        do {
            if try launcher.store.get("launch_at_login") != enabled {
                try launcher.store.set("launch_at_login", enabled)
            }
        } catch { self.error = error.localizedDescription }
    }

    private func setLogin(_ enabled: Bool) {
        error = nil
        if enabled && login == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { self.error = error.localizedDescription }
        syncLogin()
    }
}

private extension SettingsView {
    var appearanceSettings: some View {
        let current = launcher.appearance
        return VStack(alignment: .leading, spacing: 14) {
            AppearancePreview(appearance: current)
            VStack(spacing: 0) {
                HStack {
                    Text("背景颜色")
                    Spacer()
                    ColorPicker("背景颜色", selection: Binding(get: { launcher.appearance.color }, set: { color in
                        var next = launcher.appearance
                        next.color = color
                        update { try launcher.setAppearance(next) }
                    }), supportsOpacity: false)
                    .labelsHidden().accessibilityLabel("背景颜色")
                }.frame(height: 54)
                Divider()
                HStack(spacing: 10) {
                    Text("透明度")
                    Spacer()
                    Slider(value: Binding(get: { Double(launcher.appearance.transparency) }, set: { value in
                        var next = launcher.appearance
                        next.transparency = Int(value.rounded())
                        update { try launcher.setAppearance(next) }
                    }), in: 0...100)
                    .frame(width: 235).accessibilityLabel("透明度")
                    .accessibilityValue(Text("\(current.transparency)%"))
                    Text("\(current.transparency)%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }.frame(height: 54)
            }
            .font(.system(size: 14, weight: .medium))
            .padding(.horizontal, 16)
            .lumenCard()
            HStack(alignment: .top, spacing: 16) {
                Text("背景颜色和透明度适用于搜索和剪贴板窗口。\n透明度为 100% 时，只保留系统毛玻璃效果。")
                    .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("恢复默认") { update { try launcher.setAppearance(.standard) } }
                    .disabled(current == .standard)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct AppearancePreview: View {
    let appearance: PanelAppearance

    var body: some View {
        ZStack {
            LinearGradient(colors: [LumenStyle.primary,
                                    Color(red: 0.21, green: 0.36, blue: 0.63),
                                    Color(red: 0.35, green: 0.52, blue: 0.78)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [LumenStyle.accent.opacity(0.55), .clear], center: UnitPoint(x: 0.22, y: 1),
                           startRadius: 0, endRadius: 220)
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(nsImage: LumenMark.template(size: 16)).renderingMode(.template)
                    Text("搜索应用、命令、文件或文件夹")
                    Spacer()
                }
                .font(.system(size: 13)).foregroundStyle(Color.primary.opacity(0.65))
                .padding(.horizontal, 14).frame(height: 36)
                VStack(spacing: 2) {
                    HStack(spacing: 8) {
                        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 19, height: 19)
                        Text("Lumen")
                        Spacer()
                        Text("应用").foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8).frame(height: 29)
                    .background(LumenStyle.rowSelection, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill").foregroundStyle(LumenStyle.accent).frame(width: 19)
                        Text("文稿")
                        Spacer()
                        Text("文件夹").foregroundStyle(.secondary)
                    }.padding(.horizontal, 8).frame(height: 29)
                }.font(.system(size: 12)).padding(6)
            }
            .frame(width: 330)
            .foregroundStyle(Color.primary)
            .background { Color(white: 0.18).opacity(0.6).overlay(appearance.overlay) }
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .shadow(color: .black.opacity(0.28), radius: 12, y: 6)
            .environment(\.colorScheme, appearance.scheme)
        }
        .frame(height: 166)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
    }
}

private struct ClipboardPreview: View {
    let style: ClipboardStyle

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                Capsule().frame(width: 37, height: 3)
                Spacer()
                Image(systemName: "ellipsis")
            }.font(.system(size: 7, weight: .semibold)).foregroundStyle(LumenStyle.secondary)
            if style == .list {
                Divider()
                HStack(spacing: 8) {
                    VStack(spacing: 1) {
                        row("photo", LumenStyle.accent, 56, selected: true)
                        row("link", .blue, 38)
                        row("text.alignleft", .purple, 48)
                    }
                    Divider()
                    photo
                }
            } else {
                HStack(spacing: 6) {
                    tile(.blue, icon: "photo") { photo }
                    tile(.purple, icon: "text.alignleft") {
                        VStack(alignment: .leading, spacing: 3) {
                            Capsule().frame(height: 3)
                            Capsule().frame(height: 3)
                            Capsule().frame(width: 22, height: 3)
                        }.foregroundStyle(.black.opacity(0.4)).padding(.horizontal, 8)
                    }
                    tile(.orange, icon: "link") {
                        Image(systemName: "link").font(.system(size: 16, weight: .medium)).foregroundStyle(.orange)
                    }
                }
            }
        }
        .padding(8).frame(maxWidth: .infinity).frame(height: 68)
        .background(LumenStyle.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var photo: some View {
        Color.blue.opacity(0.24)
            .overlay(Image(systemName: "mountain.2.fill").font(.system(size: 19)).foregroundStyle(.white.opacity(0.88)))
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func row(_ icon: String, _ tint: Color, _ length: CGFloat, selected: Bool = false) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 8)).foregroundStyle(tint).frame(width: 10)
            Capsule().fill(.white.opacity(selected ? 0.85 : 0.4)).frame(width: length, height: 3)
            Spacer()
        }
        .padding(.horizontal, 4).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(selected ? LumenStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func tile(_ tint: Color, icon: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 7, weight: .bold))
                Capsule().frame(width: 16, height: 3)
                Spacer()
            }.padding(.horizontal, 5).frame(height: 13).background(tint)
            content().frame(maxWidth: .infinity, maxHeight: .infinity).padding(2)
        }
        .background(Color.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 5))
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}

private extension SettingsView {
    private func retentionPicker(_ history: ClipboardHistory) -> some View {
        HStack {
            caption("保留时间", "仅清理未置顶的记录。取消置顶后重新计时。")
            Spacer()
            Picker("保留时间", selection: Binding(get: { history.retentionDays }, set: { days in
                guard days != history.retentionDays else { return }
                if history.expiredIDs(after: days).isEmpty {
                    update { try history.setRetentionDays(days) }
                } else {
                    pendingRetention = days
                }
            })) {
                ForEach(ClipboardHistory.retentionOptions, id: \.self) { days in
                    Text(days == 0 ? "永不清理" : "\(days) 天").tag(days)
                }
            }
            .labelsHidden().pickerStyle(.menu).frame(width: 122)
            .alert("清理已过期的记录？", isPresented: Binding(
                get: { pendingRetention != nil }, set: { if !$0 { pendingRetention = nil } }
            ), presenting: pendingRetention) { days in
                Button("取消", role: .cancel) {}
                Button("清理并保存", role: .destructive) { update { try history.setRetentionDays(days) } }
            } message: { days in
                Text("保留 \(days) 天将立即删除 \(history.expiredIDs(after: days).count) 条未置顶记录。此操作无法撤销。")
            }
        }.frame(minHeight: 56)
    }

    var clipboardSettings: some View {
        let history = launcher.clipboard
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ForEach(ClipboardStyle.allCases, id: \.self) { style in
                    let selected = history.style == style
                    Button {
                        update { try history.setStyle(style) }
                    } label: {
                        VStack(spacing: 6) {
                            ClipboardPreview(style: style).accessibilityHidden(true)
                            HStack {
                                Text(style == .list ? "Raycast 列表" : "Paste 卡片")
                                    .font(.system(size: 13, weight: .medium))
                                Spacer()
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? LumenStyle.accent : LumenStyle.secondary)
                            }.padding(.horizontal, 4)
                        }
                        .padding(8)
                        .background(selected ? LumenStyle.selection : LumenStyle.surface, in: LumenStyle.card)
                        .overlay(LumenStyle.card.strokeBorder(selected ? LumenStyle.accent : .white.opacity(0.1), lineWidth: 1))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            VStack(spacing: 0) {
                if history.hasLegacyClips {
                    HStack {
                        caption("旧版剪贴板历史", history.retentionDays == 0
                                ? "迁移需读取一次钥匙串。暂不迁移也能记录新内容。"
                                : "迁移需读取钥匙串，迁入后按当前周期清理。")
                        Spacer()
                        Button("迁移旧记录") { history.load(migrate: true) }
                    }.frame(minHeight: 56)
                    Divider()
                }
                HStack {
                    caption("记录剪贴板历史", "本机已保存 \(history.clips.count) 条\(history.enabled ? "" : " · 已暂停")")
                    Spacer()
                    Button("清空历史…") { confirmClear = true }
                        .disabled(history.clips.isEmpty).padding(.trailing, 6)
                        .alert("清空剪贴板历史？", isPresented: $confirmClear) {
                            Button("取消", role: .cancel) {}
                            Button("清空历史", role: .destructive) { update { try history.clear() } }
                        } message: {
                            Text(history.hasLegacyClips
                                 ? "仅删除当前可见的历史（含置顶）。未迁移的旧记录和系统剪贴板内容会保留。"
                                 : "所有历史记录（含置顶）将永久删除。系统剪贴板中的当前内容会保留。")
                        }
                    Toggle("记录剪贴板历史", isOn: Binding(get: { history.enabled }, set: { value in
                        update { try history.setEnabled(value) }
                    })).labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary).accessibilityLabel("记录剪贴板历史")
                }.frame(minHeight: 56)
                Divider()
                retentionPicker(history)
                Divider()
                shortcutRow("剪贴板快捷键", for: .clipboard)
                Divider()
                HStack {
                    caption("自动粘贴", canPaste ? "已允许辅助功能，可直接粘贴到原应用" : "需要辅助功能权限。未授权时可用 ⌘V 手动粘贴")
                    Spacer()
                    Button("打开辅助功能…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }.frame(minHeight: 56)
            }.padding(.horizontal, 16).lumenCard()
            if let error = error ?? history.error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            }
            Label("历史仅保存在本机。复制敏感内容前，建议先暂停记录。", systemImage: "lock.shield")
                .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
        }
        .onAppear {
            history.load()
            canPaste = AXIsProcessTrusted()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
            canPaste = AXIsProcessTrusted()
        }
    }
}
