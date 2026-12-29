import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

enum SettingsPage: String, CaseIterable {
    case general = "通用"
    case appearance = "外观"
    case widgets = "小组件"
    case commands = "命令管理"
    case applications = "应用管理"
    case switcher = "应用切换"
    case windows = "窗口管理"
    case files = "文件搜索"
    case clipboard = "剪贴板"
    case capture = "截图与录屏"
    case translation = "翻译"
    case assistant = "桌面助手"
    case model = "大模型"
    case passwords = "1Password"
    case cloudMusic = "网易云音乐"

    static let groups: [(title: String, pages: [SettingsPage])] = [
        ("启动与界面", [.general, .appearance, .widgets]),
        ("命令与应用", [.commands, .applications, .switcher, .windows]),
        ("内容工具", [.files, .clipboard, .capture, .translation]),
        ("服务与集成", [.assistant, .model, .passwords, .cloudMusic])
    ]

    var tint: Color {
        switch self {
        case .general, .appearance, .widgets, .assistant: LumenStyle.accent
        case .commands, .applications, .switcher, .windows: LumenStyle.sky
        case .files, .clipboard, .capture, .translation: LumenStyle.mint
        case .model, .passwords: LumenStyle.amber
        case .cloudMusic: LumenStyle.coral
        }
    }

    var summary: String {
        switch self {
        case .general: "启动行为、打卡提醒与快捷键"
        case .appearance: "搜索与剪贴板的背景颜色和透明度"
        case .widgets: "选择小组件，调整显示顺序"
        case .commands: "全部内置命令的别名、内联触发词与快捷键"
        case .applications: "设置应用别名、快捷键与搜索开关"
        case .switcher: "设置 ⌘Tab 的切换方式和预览样式"
        case .windows: "配置窗口布局与快捷键"
        case .files: "设置索引目录和排除规则"
        case .clipboard: "记录上限、保留时间与浏览样式"
        case .capture: "截图、录屏与文字识别快捷键"
        case .translation: "画框翻译、目标语言与模型"
        case .assistant: "语音输入、助手模型与桌面操作权限"
        case .model: "管理 OpenAI 兼容来源和连接信息"
        case .passwords: "管理可用于搜索的 1Password 账户"
        case .cloudMusic: "账号登录、音质规格与桌面字幕"
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintpalette"
        case .widgets: "rectangle.3.group"
        case .commands: "terminal"
        case .applications: "square.grid.2x2"
        case .switcher: "square.stack.3d.up"
        case .windows: "macwindow.on.rectangle"
        case .capture: "viewfinder"
        case .files: "folder.badge.gearshape"
        case .clipboard: "clipboard"
        case .assistant: "sparkles"
        case .model: "cpu"
        case .translation: "character.bubble"
        case .passwords: "lock.shield"
        case .cloudMusic: "music.note"
        }
    }
}

@Observable final class SettingsNavigation {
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
        launcher.hide()
        if let page { navigation.page = page }
        if navigation.page == .clipboard { launcher.clipboard.load() }
        navigation.open = true
        makeKeyAndOrderFront(nil)
        // The nonactivating search panel can be key while another app owns the foreground.
        if !isKeyWindow {
            orderFrontRegardless()
            NSApp.activate()
        }
    }

    override func close() {
        launcher.assistant.speechTest.reset()
        navigation.open = false
        super.close()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == kVK_Escape, launcher.assistant.speechTest.active {
            launcher.assistant.speechTest.reset()
            return
        }
        if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true,
           let shortcut = Shortcut(event: event) {
            if shortcut == launcher.binding(for: .search) {
                if !event.isARepeat { launcher.show() }
                return
            }
            if shortcut == launcher.binding(for: .assistant) {
                if !event.isARepeat { launcher.toggleAssistant() }
                return
            }
            if shortcut == launcher.binding(for: .clipboard) {
                if !event.isARepeat { launcher.showClipboard() }
                return
            }
            if launcher.handleScreenShortcut(shortcut, repeating: event.isARepeat) { return }
            if launcher.handleCommandShortcut(shortcut, repeating: event.isARepeat) { return }
            // Some key events reach the field editor without a key-equivalent pass.
            if handleEditing(event) { return }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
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

struct SettingsView: View {
    unowned let window: SettingsWindow
    let navigation: SettingsNavigation
    let launcher: Launcher
    let register: (Shortcut?, LauncherKey) throws -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State var login = SMAppService.mainApp.status
    @State var error: String?
    @State var shortcutFailure: (action: LauncherKey, message: String)?
    @State var canCapture = false

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(navigation: navigation)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 13) {
                    Group {
                        if navigation.page == .cloudMusic {
                            CloudMusicGlyph(size: 28)
                                .foregroundStyle(navigation.page.tint)
                        } else {
                            Image(systemName: navigation.page.icon)
                                .font(.system(size: 21, weight: .medium))
                                .foregroundStyle(navigation.page.tint)
                                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace, options: .speed(2)))
                        }
                    }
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
                Divider().opacity(0.45)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch navigation.page {
                        case .general:
                            general
                        case .appearance:
                            appearanceSettings
                        case .widgets:
                            WidgetSettings(launcher: launcher)
                        case .commands:
                            CommandSettings(launcher: launcher, register: register)
                        case .applications:
                            ApplicationSettings(launcher: launcher, window: window)
                        case .switcher:
                            switcherSettings
                            if let error { settingsNotice(error, kind: .error) }
                        case .windows:
                            WindowSettings(launcher: launcher, window: window)
                        case .capture:
                            captureSettings
                        case .files:
                            FileSettings(launcher: launcher, window: window, error: $error)
                        case .clipboard:
                            ClipboardSettings(history: launcher.clipboard, window: window,
                                              shortcut: shortcutRow("剪贴板快捷键", for: .clipboard))
                        case .assistant:
                            AssistantSettings(launcher: launcher, register: register, shortcut: shortcutRow("唤起快捷键", for: .assistant))
                        case .model:
                            ModelSettings(store: launcher.store, changed: launcher.assistant.reloadSettings)
                        case .translation:
                            SettingsSection(title: "画框翻译快捷键", topSpacing: 0) {
                                shortcutRow("画框翻译快捷键", for: .imageTranslation)
                            }
                            if let error { settingsNotice(error, kind: .error) }
                            TranslationSettings(store: launcher.store) { navigation.page = .model }
                        case .passwords:
                            PasswordAccountSettings(launcher: launcher, open: navigation.open)
                        case .cloudMusic:
                            CloudMusicSettings(store: launcher.store, music: launcher.music, open: navigation.open)
                        }
                        if navigation.page == .files, let error {
                            settingsNotice(error, kind: .error)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 26).padding(.top, 14).padding(.bottom, 24)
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
            }.padding(.leading, 18).padding(.top, 30).padding(.bottom, 14)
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
                .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary).padding(.leading, 21).frame(height: 36)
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
                Group {
                    if page == .cloudMusic {
                        CloudMusicGlyph(size: 17)
                            .foregroundStyle(page.tint)
                    } else {
                        Image(systemName: page.icon)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(page.tint)
                    }
                }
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
