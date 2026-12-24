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
        ("启动与界面", [.general, .appearance, .widgets]),
        ("应用与窗口", [.applications, .switcher, .windows]),
        ("内容工具", [.files, .clipboard, .capture, .translation]),
        ("服务与集成", [.model, .passwords])
    ]

    var tint: Color {
        switch self {
        case .general, .appearance, .widgets: LumenStyle.accent
        case .applications, .switcher, .windows: LumenStyle.sky
        case .files, .clipboard, .capture, .translation: LumenStyle.mint
        case .model, .passwords: LumenStyle.amber
        }
    }

    var summary: String {
        switch self {
        case .general: "启动行为、搜索重置与快捷键"
        case .appearance: "搜索与剪贴板的背景颜色和透明度"
        case .widgets: "选择小组件，调整显示顺序"
        case .applications: "设置应用别名、快捷键与搜索开关"
        case .switcher: "设置 ⌘Tab 的切换方式和预览样式"
        case .windows: "配置窗口布局与快捷键"
        case .files: "设置索引目录和排除规则"
        case .clipboard: "历史记录、保留时间与浏览样式"
        case .capture: "截图、录屏与文字识别快捷键"
        case .translation: "画框翻译、目标语言与模型"
        case .model: "配置模型服务和连接信息"
        case .passwords: "管理可用于搜索的 1Password 账户"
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
                Text(verbatim: "每行一条，也可用逗号分隔。保存后对所有索引范围生效，例如 *.tmp, **/cache/**。")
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
            Text("翻译时只将文字发送给模型，可能产生费用。画框翻译的截图保留在本机。")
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

private struct SettingsWave: View {
    let page: SettingsPage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion { wave(0) }
        else {
            KeyframeAnimator(initialValue: CGFloat.zero, trigger: page) { progress in
                wave(sin(progress * .pi))
            } keyframes: { _ in
                MoveKeyframe(0)
                LinearKeyframe(1, duration: 0.54)
            }
        }
    }

    private func wave(_ lift: CGFloat) -> some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let light = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [.clear, page.tint, LumenStyle.sky, LumenStyle.mint, .clear]),
                startPoint: .zero, endPoint: CGPoint(x: w, y: 0))
            for i in 0...14 {
                let t = CGFloat(i) / 14
                var line = Path()
                line.move(to: CGPoint(x: 0, y: h * (0.62 - t * 0.25)))
                line.addCurve(to: CGPoint(x: w, y: h * (0.52 + t * 0.18)),
                              control1: CGPoint(x: w * (0.46 - 0.14 * lift), y: h * (1.48 - t * 1.66 - 0.44 * lift)),
                              control2: CGPoint(x: w * (0.58 + 0.08 * lift), y: h * (t * 1.72 - 0.66 + 0.54 * lift)))
                context.opacity = i == 0 ? 0.92 : 0.36
                context.stroke(line, with: light, lineWidth: i == 0 ? 1.3 : 0.65)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct SettingsView: View {
    unowned let window: SettingsWindow
    let navigation: SettingsNavigation
    let launcher: Launcher
    let register: (Shortcut?, LauncherKey) throws -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
            SettingsSidebar(navigation: navigation)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 13) {
                    Image(systemName: navigation.page.icon)
                        .font(.system(size: 21, weight: .medium))
                        .foregroundStyle(navigation.page.tint)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace, options: .speed(2)))
                        .frame(width: 44, height: 44)
                        .background(navigation.page.tint.opacity(0.18).gradient, in: LumenStyle.card)
                        .overlay(LumenStyle.card.strokeBorder(LumenStyle.rim, lineWidth: 0.8))
                        .animation(reduceMotion ? nil : LumenStyle.feedback, value: navigation.page)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(navigation.page.rawValue).font(.system(size: 22, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                        Text(navigation.page.summary).font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
                    }.layoutPriority(1)
                    Spacer(minLength: 0)
                    if navigation.open && navigation.page == .files {
                        IndexControls(launcher: launcher) { update { try launcher.rebuildIndex() } }
                    } else {
                        SettingsWave(page: navigation.page)
                            .frame(maxWidth: 310, maxHeight: 68)
                    }
                }
                .padding(.horizontal, 26).frame(height: 84)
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
                .pageSlide(from: .trailing)
                .id(navigation.page)
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 760, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .background(RadialGradient(colors: [navigation.page.tint.opacity(0.14), .clear],
                                   center: UnitPoint(x: 0.45, y: -0.15), startRadius: 0, endRadius: 500))
        .background(LinearGradient(colors: [.clear, LumenStyle.primary.opacity(0.055)],
                                   startPoint: .top, endPoint: .bottomTrailing))
        .background(LumenStyle.background)
        .tint(LumenStyle.accent)
        .environment(\.colorScheme, .dark)
        .onChange(of: navigation.page) { error = nil; shortcutFailure = nil }
        .onChange(of: navigation.open && navigation.page == .general, initial: true) { _, visible in
            if visible { syncLogin() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
            if navigation.open && navigation.page == .general { syncLogin() }
        }
    }
}

private struct IndexControls: View {
    let launcher: Launcher
    let rebuild: () -> Void

    var body: some View {
        let status = launcher.status
        let warning = !status.scanning && status.errors > 0
        HStack(spacing: 6) {
            Circle().fill(launcher.folders.roots.isEmpty ? LumenStyle.secondary : warning ? Color.orange : LumenStyle.mint)
                .frame(width: 7, height: 7)
            if launcher.folders.roots.isEmpty {
                Text("未设置索引范围")
            } else if warning {
                Text("已索引 \(status.count.formatted()) 项 · \(status.errors) 个错误")
            } else {
                Text("\(status.scanning ? "正在索引" : "已索引") \(status.count.formatted()) 项")
            }
        }
        .font(.system(size: 12)).monospacedDigit().foregroundStyle(LumenStyle.secondary)
        .task(id: launcher.folders.roots.isEmpty) { await launcher.observeIndex() }

        Button("重建索引", systemImage: "arrow.clockwise", action: rebuild)
            .buttonStyle(LumenButton(.secondary)).controlSize(.small)
            .disabled(!launcher.canRebuildIndex)
            .help("跳过缓存，按当前索引范围和排除规则重新扫描")
    }
}

private struct SettingsSidebar: View {
    let navigation: SettingsNavigation
    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sparkle = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 40, height: 40)
                    .overlay {
                        RadialGradient(colors: [.white, .cyan.opacity(0.5), .clear],
                                       center: UnitPoint(x: 0.66, y: 0.39), startRadius: 0, endRadius: 12)
                            .keyframeAnimator(initialValue: 0.0, trigger: sparkle) { glow, intensity in
                                glow.opacity(intensity)
                            } keyframes: { _ in
                                CubicKeyframe(0.9, duration: 0.14)
                                CubicKeyframe(0, duration: 0.32)
                            }
                    }
                    .onHover { if $0 && !reduceMotion { sparkle.toggle() } }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Lumen").font(.system(size: 19, weight: .bold, design: .rounded))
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
                                    SettingsButton(page: page, navigation: navigation, group: group.title, selection: selection)
                                        .id(page)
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
        .background(LinearGradient(colors: [LumenStyle.accent.opacity(0.09), .clear, LumenStyle.primary.opacity(0.055)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .background(LumenStyle.background)
    }
}

private struct SettingsButton: View {
    let page: SettingsPage
    let navigation: SettingsNavigation
    let group: String
    let selection: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let selected = navigation.page == page
        Button { if !selected { navigation.page = page } } label: {
            HStack(spacing: 10) {
                Image(systemName: page.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(page.tint)
                    .frame(width: 23, height: 23)
                    .background(page.tint.opacity(selected ? 0.21 : 0.09).gradient, in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityHidden(true)
                Text(page.rawValue).font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.white : Color.white.opacity(0.88))
                Spacer()
            }
            .padding(.horizontal, 9).frame(height: 33)
            .background {
                if selected {
                    LumenStyle.control.fill(LinearGradient(colors: [page.tint.opacity(0.25), page.tint.opacity(0.07)],
                                                           startPoint: .topLeading, endPoint: .bottomTrailing))
                        .overlay(LumenStyle.control.strokeBorder(page.tint.opacity(0.25), lineWidth: 0.7))
                        .overlay(alignment: .leading) {
                            Capsule().fill(page.tint.gradient).frame(width: 3, height: 16)
                                .shadow(color: page.tint.opacity(0.6), radius: 3)
                        }
                        // Crossfade between groups instead of sweeping across section headings.
                        .matchedGeometryEffect(id: group, in: selection, properties: .position)
                        .allowsHitTesting(false)
                } else if hovered {
                    LumenStyle.control.fill(page.tint.opacity(0.08))
                }
            }
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .smooth(duration: LumenStyle.pageDuration), value: selected)
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        }
        .onHover { hovered = $0 }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private extension SettingsView {
    var resetDescription: String {
        switch launcher.resetDelay {
        case 0: "收起窗口时清空输入，返回「全部」标签。"
        case -1: "不自动重置。再次打开时恢复上次的页面、输入和标签。"
        default: "收起后开始计时。到时清空输入，返回「全部」标签。"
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
            keyHint("切换到下一个搜索标签", "Tab")
            Divider()
            keyHint("切换到上一个搜索标签", "⇧Tab")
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
                caption("在桌面右下角显示按键", "录屏时暂停桌面显示。要在视频中显示按键，请打开录屏工具栏的「按键」。")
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
                caption("屏幕录制权限", "截图、录屏、框选 OCR、文档矫正、画框翻译和窗口预览需要此权限。")
                Spacer()
                permissionStatus(canCapture)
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

    private func permissionStatus(_ granted: Bool) -> some View {
        Label(granted ? "已授权" : "未授权", systemImage: granted ? "checkmark.circle.fill" : "info.circle")
            .font(.system(size: 12)).foregroundStyle(granted ? Color.green : .orange)
            .fixedSize()
    }

    private func caption(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 14, weight: .medium))
            Text(detail).font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
        }
    }

    private func folderList(excluding: Bool) -> some View {
        let title = excluding ? "排除目录" : "索引范围"
        let paths = excluding ? launcher.folders.excluded : launcher.folders.roots
        return VStack(spacing: 0) {
            HStack {
                caption(title, excluding ? "排除优先于索引范围。不会删除文件夹或其中的内容。" : "搜索所选文件夹及其子目录。移除所有文件夹可停用文件索引。")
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
        case .imageTranslation where navigation.page == .translation: "将选区文字发送给模型，译为首选语言。快捷键与「截图与录屏」同步。"
        case .imageTranslation: "将选区文字发送给模型，译为「翻译」中设置的首选语言。"
        case .clipboard: "显示或收起剪贴板历史。"
        default: "点击右侧按键框更改快捷键，按 Esc 取消。"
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
                        .foregroundStyle(LumenStyle.spectrum)
                    Text("搜索应用、命令、文件或文件夹")
                    Spacer()
                }
                .font(.system(size: 13)).foregroundStyle(Color.primary.opacity(0.65))
                .padding(.horizontal, 14).frame(height: 36)
                .background(LumenStyle.headerLight)
                Divider()
                VStack(spacing: 2) {
                    HStack(spacing: 8) {
                        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 19, height: 19)
                        Text("Lumen")
                        Spacer()
                        Text("应用").foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8).frame(height: 29)
                    .background(LumenStyle.rowSelection, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(alignment: .leading) { Capsule().fill(LumenStyle.spectrum).frame(width: 2, height: 16) }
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
                        row("text.alignleft", ClipKind.text.tint, 48)
                    }
                    Divider()
                    photo
                }
            } else {
                HStack(spacing: 6) {
                    tile(.image) { photo }
                    tile(.text) {
                        VStack(alignment: .leading, spacing: 3) {
                            Capsule().frame(height: 3)
                            Capsule().frame(height: 3)
                            Capsule().frame(width: 22, height: 3)
                        }.foregroundStyle(.white.opacity(0.55)).padding(.horizontal, 8)
                    }
                    tile(.link) {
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

    private func tile(_ kind: ClipKind, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: kind.symbol).font(.system(size: 7, weight: .bold))
                Capsule().frame(width: 16, height: 3)
                Spacer()
            }.padding(.horizontal, 5).frame(height: 13)
                .background(kind.cardHeader)
            content().frame(maxWidth: .infinity, maxHeight: .infinity).padding(2)
        }
        .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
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
                    caption("自动粘贴", canPaste ? "选择记录后可直接粘贴到原应用" : "需要辅助功能权限，也可用 ⌘V 手动粘贴")
                    Spacer()
                    permissionStatus(canPaste)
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
