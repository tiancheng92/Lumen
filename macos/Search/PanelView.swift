import SwiftUI

struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        private var anchor = NSPoint.zero

        override func mouseDown(with event: NSEvent) {
            anchor = event.locationInWindow
            window?.performDrag(with: event)
        }

        // AppKit continues delivering drag events if the window server didn't take over.
        override func mouseDragged(with event: NSEvent) {
            guard let point = event.cgEvent?.unflippedLocation else { return }
            window?.setFrameOrigin(NSPoint(x: point.x - anchor.x, y: point.y - anchor.y))
        }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}
}

private struct SearchField: NSViewRepresentable {
    let launcher: Launcher
    let scope: Scope
    static let font = NSFont.systemFont(ofSize: 19)

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let launcher: Launcher
        init(_ launcher: Launcher) { self.launcher = launcher }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            launcher.editField(field.stringValue)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(launcher) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        // An unspecified content type makes AppKit probe password and code AutoFill on focus.
        field.contentType = NSTextContentType(rawValue: "search")
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Self.font
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        // Let TextKit lay out long pastes in chunks beyond the field editor's scroll width.
        field.lineBreakMode = .byCharWrapping
        field.maximumNumberOfLines = 1
        field.clipsToBounds = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        launcher.field = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let draft = launcher.inlineCommand
        let value = draft?.input ?? launcher.text
        // While editing, the field editor can be ahead of the search model.
        if field.currentEditor() == nil, field.stringValue != value {
            field.stringValue = value
        }
        let ink: NSColor = launcher.appearance.scheme == .dark ? .white : .black
        let colorChanged = field.textColor != ink
        if colorChanged { field.textColor = ink }
        let prompt = switch scope {
        case .all: launcher.folders.roots.isEmpty ? "搜索应用或命令，也可输入算式" : "搜索应用、命令、文件或文件夹"
        case .commands: "搜索命令，如截图、翻译或窗口管理"
        case .apps: "搜索应用名称、别名、拼音或首字母"
        case .files: "输入文件名、扩展名或路径"
        }
        let placeholder = draft.map {
            switch $0.hit {
            case .google: "输入搜索词"
            case .ipLookup: "输入 IP 地址，留空查询本机出口 IP"
            case .tlsInspect: "输入域名或地址，如 github.com 或 host:8443"
            case .whoisLookup: "输入域名或公网 IP，如 apple.com 或 1.1.1.1"
            default: "输入要翻译的文本"
            }
        } ?? prompt
        guard colorChanged || field.placeholderAttributedString?.string != placeholder else { return }
        field.setAccessibilityLabel(placeholder)
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .font: Self.font, .foregroundColor: ink.withAlphaComponent(0.54)
        ])
        // Updating the placeholder restarts the field editor when switching search scopes.
        if field.currentEditor() != nil { launcher.panel?.cancelSearchAutoFill() }
    }
}

extension Hit {
    var commandColor: Color {
        switch self {
        case .assistant: LumenStyle.accent
        case .recording, .uninstall, .cloudMusic, .quitLumen: Color(red: 0.75, green: 0.24, blue: 0.31)
        case .translate, .imageTranslation, .google: Color(red: 0.04, green: 0.45, blue: 0.46)
        case .ipLookup: Color(red: 0.06, green: 0.48, blue: 0.68)
        case .tlsInspect: Color(red: 0.08, green: 0.56, blue: 0.42)
        case .whoisLookup, .yunshu: Color(red: 0.16, green: 0.44, blue: 0.78)
        case .screenAnnotate: Color(red: 0.88, green: 0.34, blue: 0.24)
        case .redactClipboard: Color(red: 0.72, green: 0.34, blue: 0.22)
        case .subjectCutout: Color(red: 0.45, green: 0.34, blue: 0.82)
        case .ocr, .document, .processes, .brew: Color(red: 0.39, green: 0.34, blue: 0.76)
        case .keyDisplay, .switchApps, .restartLumen: Color(red: 0.22, green: 0.36, blue: 0.65)
        default: LumenStyle.primary
        }
    }

    var commandDetails: (icon: String, help: String, action: String)? {
        guard kind == .command else { return nil }
        if let tool = developerTool { return (tool.icon, tool.help, "打开工具") }
        switch self {
        case .screenshot: return ("viewfinder", "截取区域、窗口或整个屏幕", "开始截图")
        case .assistant: return ("sparkles", "用文字或语音执行操作、标注屏幕或提问", "唤起桌面助手")
        case .recording: return ("record.circle", "选择应用、区域或全屏后，按回车开始录制", "录屏")
        case .keyDisplay: return ("keyboard", "在桌面右下角显示按键。录屏时请用工具栏的「按键」开关", "切换按键显示")
        case .ocr: return ("text.viewfinder", "框选后将截图固定在原处，可选取并复制图中文字", "框选识别文字")
        case .document: return ("doc.viewfinder", "框选屏幕中的文档，调整四角并校正透视", "框选文档")
        case .lockScreen: return ("lock.fill", "立即锁定这台 Mac，保持应用运行", "锁定屏幕")
        case .restartLumen: return ("arrow.clockwise", "重新启动 Lumen，等待录制和写入安全完成后再启动", "重启 Lumen")
        case .quitLumen: return ("power", "安全退出 Lumen，若正在录屏会先保存视频", "退出 Lumen")
        case .imageTranslation: return ("character.textbox", "将选区文字译为首选语言，置顶显示译图", "画框翻译")
        case .translate: return ("character.bubble", "使用大模型翻译文本", "打开翻译")
        case .uninstall: return ("trash", "先预览应用及关联文件，确认后移到废纸篓", "选择应用")
        case .brew: return ("server.rack", "查看和控制本机 Homebrew 服务", "管理服务")
        case .processes: return ("waveform.path.ecg", "按名称、PID 或端口查找进程", "查看进程")
        case .passwords: return ("lock.shield", "查找登录或密码，打开并填充或复制字段", "搜索 1Password")
        case .google: return ("globe", "在默认浏览器中用 Google 搜索", "输入搜索词")
        case .ipLookup: return ("network", "查询指定 IP 或本机出口 IP 地域信息，并展示本机内网 IP", "查询 IP")
        case .tlsInspect: return ("lock.shield.fill", "直连检测域名 HTTPS / TLS 证书有效期、信任链、SAN 与指纹", "检测证书")
        case .whoisLookup: return ("doc.text.magnifyingglass", "查询域名或公网 IP 的 WHOIS 注册商、到期时间、NS 与原始报文", "查询 WHOIS")
        case .yunshu: return ("lock.icloud.fill", "通过云枢客户端连接或断开内网，需要辅助功能权限", "切换内网连接")
        case .screenAnnotate: return ("pencil.and.outline", "在实时桌面上直接涂鸦、画箭头和激光笔标注，支持鼠标穿透", "开启桌面画笔")
        case .redactClipboard: return ("eye.slash.fill", "本地识别并脱敏密钥、JWT、手机号、邮箱、证件号与 IP", "打开脱敏")
        case .subjectCutout: return ("wand.and.stars", "使用 macOS Vision 本地分离图片前景主体，导出透明 PNG", "打开抠图")
        case .cloudMusic: return ("music.note", "搜索网易云歌曲，播放个人云盘和本地音乐", "打开播放器")
        case .bilibili: return ("tv", "浏览热门视频和个人推荐，在默认浏览器中观看", "浏览视频")
        case .wallpaper: return ("photo.on.rectangle.angled", "管理视频、网页、场景壁纸和 Steam 创意工坊", "管理壁纸")
        case .switchApps: return ("square.stack.3d.up.fill", "按最近使用顺序切换正在运行的应用", "切换应用")
        default: return windowCommand.map { ($0.symbol, $0.rawValue, "调整窗口") }
        }
    }
    var commandAliasHint: String? {
        guard kind == .command else { return nil }
        if let tool = developerTool {
            switch tool {
            case .timestamp: return "timestamp"
            case .base64: return "base64"
            case .cron: return "crontab"
            case .json, .jwt: return nil
            }
        }
        switch self {
        case .screenshot: return "capture"
        case .assistant: return "ai · assistant"
        case .recording: return "record"
        case .keyDisplay: return "keycast"
        case .ocr: return "ocr"
        case .document: return "scan"
        case .lockScreen: return "lock"
        case .restartLumen: return "restart"
        case .quitLumen: return "quit"
        case .imageTranslation: return "截图翻译"
        case .translate: return "fy"
        case .uninstall: return "uninstall"
        case .brew: return "brew · services"
        case .processes: return "ps · port"
        case .passwords: return "1p"
        case .google: return nil
        case .ipLookup: return "myip"
        case .tlsInspect: return "ssl · domain"
        case .whoisLookup: return "domain"
        case .yunshu: return "ys · yunshu"
        case .screenAnnotate: return "draw · laser"
        case .redactClipboard: return "redact"
        case .subjectCutout: return "cutout · rmbg"
        case .cloudMusic: return "wyy"
        case .bilibili: return "bili · bz"
        case .wallpaper: return "wp · bizhi"
        case .switchApps: return "switch"
        default: return windowCommand?.rawValue
        }
    }
}

private struct ResultRow: View, Equatable {
    static let height: CGFloat = 38
    let hit: Hit
    let selected: Bool
    let running: Bool
    let favorite: Bool
    let aliasHint: String?
    let shortcutKey: String?
    let statusText: String?
    let statusActive: Bool
    let showKind: Bool
    let fileRevision: UInt?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.hit == rhs.hit && lhs.selected == rhs.selected && lhs.running == rhs.running &&
            lhs.favorite == rhs.favorite && lhs.aliasHint == rhs.aliasHint &&
            lhs.shortcutKey == rhs.shortcutKey && lhs.statusText == rhs.statusText &&
            lhs.statusActive == rhs.statusActive && lhs.showKind == rhs.showKind &&
            lhs.fileRevision == rhs.fileRevision
    }

    var body: some View {
        let command = hit.commandDetails
        HStack(spacing: 11) {
            if hit == .bilibili {
                BilibiliIcon()
            } else if hit == .cloudMusic {
                CloudMusicIcon()
            } else if let command {
                Image(systemName: command.icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white).frame(width: 24, height: 24)
                    .background(hit.commandColor.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Image(nsImage: Applications.icon(for: hit.path, fileRevision: fileRevision))
                    .resizable().frame(width: 24, height: 24)
                    .overlay(alignment: .bottom) {
                        if running {
                            Circle().fill(LumenStyle.accent).frame(width: 4, height: 4).offset(y: 5)
                        }
                    }
                    .accessibilityHidden(true)
            }
            Text(verbatim: hit.title).font(.system(size: 14))
                .foregroundStyle(LumenStyle.ink).truncationMode(.middle).layoutPriority(1)
            if hit.detectedInput != nil {
                Text("自动识别").font(.system(size: 11, weight: .medium)).foregroundStyle(.tint)
                    .padding(.horizontal, 7).padding(.vertical, 3).background(.tint.opacity(0.12), in: Capsule())
            }
            if hit.kind == .folder || hit.kind == .file {
                Text(verbatim: ((hit.path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                    .truncationMode(.middle).frame(minWidth: 110, alignment: .leading)
            } else if let aliasHint, !aliasHint.isEmpty {
                Text(verbatim: aliasHint)
                    .font(.system(size: 12))
                    .foregroundStyle(LumenStyle.secondary.opacity(0.85))
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
            if favorite {
                Image(systemName: "star.fill").font(.system(size: 12))
                    .foregroundStyle(.yellow).accessibilityLabel("已收藏")
            }
            if let statusText {
                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(statusActive ? LumenStyle.mint : LumenStyle.secondary)
                    .fixedSize()
            }
            if let shortcutKey, !shortcutKey.isEmpty {
                Text(shortcutKey).lumenKey().fixedSize()
            }
            if showKind {
                Text(hit.kind.title).font(.system(size: 12)).fixedSize()
            }
        }
        .font(.system(size: 13.5)).foregroundStyle(LumenStyle.secondary)
        .lineLimit(1).padding(.leading, 7).padding(.trailing, 9).frame(height: Self.height)
        .background {
            LumenStyle.control.fill(LumenStyle.rowSelection)
                .opacity(selected ? 1 : hovered ? 0.38 : 0)
                .overlay(alignment: .leading) {
                    if selected {
                        Capsule().fill(LumenStyle.spectrum).frame(width: 3, height: 21)
                            .shadow(color: LumenStyle.accent.opacity(0.6), radius: 3)
                            .transition(.scale(scale: 0.4).combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: selected)
                .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        }
        .contentShape(Rectangle()).onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .help(command?.help ?? hit.path)
        .accessibilityValue(running ? "正在运行" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension EnvironmentValues {
    @Entry var searchPaused = false
}

// orderOut keeps SwiftUI tasks alive. Restart them independently of the card layout.
private struct SearchTask<ID: Equatable>: ViewModifier {
    @Environment(\.searchPaused) private var paused
    let id: ID
    let action: @MainActor @Sendable () async -> Void

    func body(content: Content) -> some View {
        content.task(id: paused ? nil : id) {
            if !paused && !Task.isCancelled { await action() }
        }
    }
}

extension View {
    func searchTask(id: some Equatable = true, _ action: @escaping @MainActor @Sendable () async -> Void) -> some View {
        modifier(SearchTask(id: id, action: action))
    }
}

struct PanelView: View {
    let launcher: Launcher
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let mark = LumenMark.template(size: 24)

    var showsWidgets: Bool {
        launcher.text.isEmpty && launcher.inlineCommand?.hit != .ipLookup
            && launcher.widgets.layout.visible && !launcher.widgets.layout.items.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .background(WindowDragArea())
                .overlay(alignment: .bottom) { Divider() }
            if showsWidgets {
                Group {
                    if launcher.widgetStripReady {
                        WidgetStrip(widgets: launcher.widgets)
                            .environment(launcher.music)
                            .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: 4)))
                    } else {
                        // Keep the field responsive during activation and reserve the cards' space.
                        Color.clear.frame(height: WidgetStrip.height).searchTask {
                            try? await Task.sleep(for: .seconds(LumenStyle.openDuration))
                            if !Task.isCancelled {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { launcher.widgetStripReady = true }
                            }
                        }
                    }
                }
                .padding([.horizontal, .top], 8)
            }
            if launcher.inlineCommand?.hit == .ipLookup {
                IPLookupBody(flow: launcher.ipLookup) {
                    launcher.editField("")
                    launcher.focusField()
                }
            } else {
                SearchResults(launcher: launcher)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .pageSlide(from: .leading, tab: launcher.scope.tabIndex)
                    .opacity(launcher.previewedFile == nil ? 1 : 0)
                    .allowsHitTesting(launcher.previewedFile == nil)
                    .accessibilityHidden(launcher.previewedFile != nil)
                    .overlay {
                        if let hit = launcher.previewedFile {
                            FilePreview(url: hit.url)
                        }
                    }
            }
            if let hit = launcher.previewedFile {
                FilePreviewFooter(launcher: launcher, hit: hit).lumenFooter()
            } else {
                SearchFooter(launcher: launcher).lumenFooter()
            }
        }
        .frame(width: SearchPanel.size.width, height: SearchPanel.size.height)
        .actionMenu(launcher.actions)
        .onChange(of: launcher.previewedFile != nil) { _, previewing in
            if !previewing, !launcher.actions.isPresented, let panel = launcher.panel,
               panel.searchVisible, panel.isKeyWindow, let field = launcher.field,
               field.currentEditor() == nil { panel.makeFirstResponder(field) }
        }
        .onChange(of: launcher.actions.isPresented) { _, visible in
            if !visible, launcher.panel?.searchVisible == true, launcher.panel?.isKeyWindow == true { launcher.panel?.makeFirstResponder(launcher.field) }
        }
        .lumenPanel(launcher.appearance)
        .searchTask(id: launcher.folders.roots.isEmpty) { await launcher.observeIndex() }
        .environment(\.searchPaused, launcher.searchPaused)
    }

    private var header: some View {
        let draft = launcher.inlineCommand
        let selectedScope = launcher.scope
        let border = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return HStack(spacing: 9) {
            Image(nsImage: Self.mark).renderingMode(.template)
                .foregroundStyle(LumenStyle.spectrum)
                .shadow(color: LumenStyle.accent.opacity(0.33), radius: 5)
                .accessibilityHidden(true).allowsHitTesting(false)
            if let draft, let details = draft.hit.commandDetails {
                Text(draft.hit.title).font(.system(size: 19, weight: .medium)).foregroundStyle(LumenStyle.secondary)
                Image(systemName: details.icon).font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white).frame(width: 23, height: 23)
                    .background(draft.hit.commandColor.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
            }
            SearchField(launcher: launcher, scope: selectedScope)
                .padding(.leading, draft == nil ? 2 : 9).padding(.trailing, draft == nil ? 0 : 9)
                .frame(height: draft == nil ? 26 : 32)
                .frame(width: draft.map {
                    let width = (String($0.input.prefix(100)) as NSString).size(withAttributes: [.font: SearchField.font]).width
                    let limit: CGFloat = switch $0.hit {
                    case .google: 510
                    case .ipLookup: 490
                    case .tlsInspect, .whoisLookup: 470
                    default: 570
                    }
                    let floorWidth: CGFloat = switch $0.hit {
                    case .ipLookup: 280
                    case .tlsInspect, .whoisLookup: 260
                    default: 170
                    }
                    return min(limit, max(floorWidth, width + 34))
                })
                .background(Color.primary.opacity(draft == nil ? 0 : 0.06), in: border)
                .overlay(border.strokeBorder(LumenStyle.accent.opacity(draft == nil ? 0 : 0.6)).allowsHitTesting(false))
            if draft != nil {
                Spacer(minLength: 0)
            } else {
                LumenSegments(selection: selectedScope, spacing: 1) { scopes in
                    ForEach(Scope.allCases, id: \.self) { scope in
                        Button { launcher.selectScope(scope) } label: {
                            Text(scope.title).lumenSegment(selected: selectedScope == scope, in: scopes)
                        }
                        .buttonStyle(.plain).focusable(false)
                    }
                    Text("⇥").lumenKey().foregroundStyle(LumenStyle.secondary).padding(.leading, 5)
                }
                .font(.system(size: 13, weight: .medium)).fixedSize()
                .help("按 Tab 切换搜索范围，按 ⇧Tab 反向切换")
            }
        }
        .padding(.leading, 15).padding(.trailing, 20).frame(height: 61)
    }
}

private struct SearchResults: View {
    let launcher: Launcher

    var body: some View {
        ResultList(launcher: launcher, browsing: launcher.text.allSatisfy(\.isWhitespace))
    }
}

extension Launcher {
    func rowMetadata(for hit: Hit) -> (aliasHint: String?, shortcutKey: String?) {
        switch hit.kind {
        case .command:
            let opt = commandOption(for: hit)
            let globalShortcut: String?
            if let key = hit.captureKey {
                globalShortcut = binding(for: key)?.title
            } else if hit == .assistant {
                globalShortcut = binding(for: .assistant)?.title
            } else if hit == .lockScreen {
                globalShortcut = binding(for: .lockScreen)?.title
            } else if hit == .switchApps {
                globalShortcut = commandShortcut(for: hit)?.title ?? (appSwitcher.active ? "⌘ Tab" : nil)
            } else if let command = hit.windowCommand, !windows.conflicts.contains(command) {
                globalShortcut = windows.shortcuts[command]?.title
            } else {
                globalShortcut = commandShortcut(for: hit)?.title
            }
            let inlineTrigger = primaryInlineTrigger(for: hit)
            let keycap = globalShortcut ?? inlineTrigger

            var hints: [String] = []
            var seen = Set<String>()
            if let keycap { seen.insert(keycap.lowercased()) }
            if opt.aliasesCustomized {
                let builtIn = CommandCatalog.descriptor(for: hit)?.builtInAliases ?? []
                // Prioritize newly added custom aliases first, then kept built-in aliases.
                let ordered = opt.addedCustomAliases(builtIn: builtIn) + opt.aliases
                for alias in ordered {
                    if seen.insert(alias.lowercased()).inserted { hints.append(alias) }
                }
                if globalShortcut != nil, let inlineTrigger, seen.insert(inlineTrigger.lowercased()).inserted {
                    hints.append(inlineTrigger)
                }
            } else {
                if globalShortcut != nil, let inlineTrigger, seen.insert(inlineTrigger.lowercased()).inserted {
                    hints.append(inlineTrigger)
                }
                if let builtIn = hit.commandAliasHint {
                    for part in builtIn.components(separatedBy: " · ") {
                        let trimmed = part.trimmingCharacters(in: .whitespaces)
                        if !trimmed.isEmpty && seen.insert(trimmed.lowercased()).inserted {
                            hints.append(trimmed)
                        }
                    }
                }
            }
            let aliasHint = hints.isEmpty ? nil : hints.prefix(3).joined(separator: " · ")
            return (aliasHint, keycap)
        case .app:
            let aliases = appSearchOptions[hit.path]?.aliases ?? []
            let aliasHint = aliases.isEmpty ? nil : aliases.prefix(3).joined(separator: " · ")
            let shortcut = appShortcuts.conflicts.contains(hit.path) ? nil : appShortcuts.bindings[hit.path]?.title
            return (aliasHint, shortcut)
        case .folder, .file:
            return (nil, nil)
        }
    }
}

private struct ResultButton: View {
    let launcher: Launcher
    let hit: Hit
    let index: Int

    private var statusBadge: (text: String, active: Bool)? {
        if hit == .keyDisplay {
            return (launcher.keyDisplay.enabled ? "已开启" : "已关闭", launcher.keyDisplay.enabled)
        }
        if hit == .screenAnnotate {
            let active = ScreenAnnotateController.shared.isActive
            return (active ? "已开启" : "已关闭", active)
        }
        return nil
    }

    var body: some View {
        let metadata = launcher.rowMetadata(for: hit)
        let status = statusBadge
        Button { launcher.openResult(hit, at: index) } label: {
            ResultRow(hit: hit, selected: launcher.inlineCommand == nil && launcher.selected == index,
                      running: hit.kind == .app && launcher.runningPaths.contains(hit.path),
                      favorite: hit.kind == .app && launcher.favoritePaths.contains(hit.path),
                      aliasHint: metadata.aliasHint,
                      shortcutKey: metadata.shortcutKey,
                      statusText: status?.text,
                      statusActive: status?.active ?? false,
                      showKind: launcher.scope == .all || (launcher.scope == .files && hit.kind != .command),
                      fileRevision: hit.kind == .file || hit.kind == .folder ? launcher.status.revision : nil).equatable()
        }
        .buttonStyle(.plain).focusable(false)
        .overlay {
            if hit.kind != .command {
                SecondaryClick { launcher.showActions(for: hit) }
            }
        }
        .accessibilityActions {
            if hit.kind != .command {
                Button("操作") { launcher.showActions(for: hit) }
            }
        }
    }
}

private struct ResultList: View {
    let launcher: Launcher
    let browsing: Bool

    private var browseTitle: String {
        switch launcher.scope {
        case .all: return "常用项目与应用"
        case .commands: return "内置命令"
        case .apps: return "全部应用 · \(launcher.hits.count)"
        case .files: return "常用文件与文件夹"
        }
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(LumenStyle.secondary)
            .padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading).frame(height: 27)
    }

    private var emptyState: some View {
        let noFolders = launcher.scope == .files && launcher.folders.roots.isEmpty
        let (title, hint) = if noFolders {
            ("尚未设置文件搜索范围", "在「设置 → 文件搜索」中添加文件夹")
        } else if launcher.status.scanning && (launcher.scope == .all || launcher.scope == .files) {
            ("正在建立文件索引…", "索引期间也可以搜索，结果会自动更新")
        } else if browsing && launcher.scope == .files {
            ("暂无常用文件或文件夹", "输入文件名、扩展名或路径开始搜索")
        } else {
            ("没有找到匹配项", "试试更短的关键词，或按 Tab 切换搜索范围")
        }
        return VStack(spacing: 12) {
            Image(systemName: noFolders ? "folder.badge.plus" : "sparkle.magnifyingglass")
                .font(.system(size: 32)).foregroundStyle(LumenStyle.accent)
            Text(title).font(.system(size: 16, weight: .medium))
            Text(hint).font(.system(size: 13)).foregroundStyle(LumenStyle.secondary)
        }
        .opacity(launcher.pending ? 0 : 1)
        .accessibilityHidden(launcher.pending)
    }

    var body: some View {
        let hits = launcher.hits
        ZStack {
            let sectionTitle = browsing ? browseTitle : "搜索结果"
            let count = browsing ? hits.prefix { $0.kind == .app && launcher.favoritePaths.contains($0.path) }.count : 0
            let firstWindowIndex = browsing && launcher.scope == .commands ? hits.firstIndex { $0.windowCommand != nil } : nil
            let topHeader = launcher.calculator.result?.title
                ?? (count > 0 ? "收藏" : (firstWindowIndex == 0 ? "窗口管理" : sectionTitle))
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        section(topHeader).id("list-top")
                        LazyVStack(spacing: 0) {
                            // Each keystroke can replace every hit. Reuse the visible row positions.
                            ForEach(hits.indices, id: \.self) { index in
                                let hit = hits[index]
                                VStack(spacing: 0) {
                                    if hit == .calculation {
                                        if let result = launcher.calculator.result {
                                            Button {
                                                launcher.selected = index
                                                launcher.calculator.copy()
                                            } label: {
                                                CalculationRow(result: result, selected: launcher.selected == index)
                                            }
                                            .buttonStyle(.plain).focusable(false).disabled(result.output == nil)
                                            .accessibilityHint("按 Command 回车复制结果")
                                        }
                                    } else {
                                        if let firstWindowIndex, firstWindowIndex > 0, index == firstWindowIndex {
                                            section("窗口管理").padding(.top, 6)
                                        } else if index > 0, index == count || (index == 1 && hits.first == .calculation) {
                                            section(sectionTitle).padding(.top, 6)
                                        }
                                        ResultButton(launcher: launcher, hit: hit, index: index)
                                    }
                                }
                            }
                        }
                    }.padding(.horizontal, 8)
                }
                .onChange(of: launcher.selected) { previous, selection in
                    guard selection != 0, hits.indices.contains(selection) else { return }
                    // SwiftUI may not have a measured frame for a distant lazy row.
                    let distance = CGFloat(abs(previous - selection)) * ResultRow.height
                    proxy.scrollTo(selection, anchor: distance > SearchPanel.size.height ? .center : nil)
                }
                .onChange(of: launcher.selected == 0 ? hits : []) { _, rows in
                    if !rows.isEmpty { proxy.scrollTo("list-top", anchor: .top) }
                }
            }
            .opacity(hits.isEmpty ? 0 : 1)
            .accessibilityHidden(hits.isEmpty)
            if hits.isEmpty { emptyState }
        }
    }
}

private struct SearchFooter: View {
    let launcher: Launcher

    var body: some View {
        let hit = launcher.hits.indices.contains(launcher.selected) ? launcher.hits[launcher.selected] : nil
        HStack(spacing: 11) {
            HStack(spacing: 1) {
                Button { launcher.showSettings(nil) } label: {
                    Image(systemName: "gearshape").frame(width: 31, height: 30)
                }
                .accessibilityLabel("设置").help("打开设置  ⌘,")
                Button(action: launcher.showClipboard) {
                    Image(systemName: "clipboard").frame(width: 31, height: 30)
                }
                .accessibilityLabel("剪贴板历史")
                .help("剪贴板历史  " + (launcher.binding(for: .clipboard)?.title ?? ""))
            }
            .font(.system(size: 14, weight: .medium)).buttonStyle(LumenButton(.icon))
            if let draft = launcher.inlineCommand {
                let exitLabel = switch draft.hit {
                case .google: "退出快捷搜索"
                case .ipLookup: "退出 IP 查询"
                case .tlsInspect: "退出证书查询"
                case .whoisLookup: "退出 WHOIS 查询"
                default: "退出快捷翻译"
                }
                Button(action: launcher.cancelInline) {
                    HStack(spacing: 5) {
                        Text(exitLabel)
                        Text("Esc").lumenKey()
                    }
                }
                if draft.hit == .ipLookup && !launcher.ipLookup.copied.isEmpty {
                    Label("已复制", systemImage: "checkmark.circle.fill").foregroundStyle(LumenStyle.mint)
                } else if let message = launcher.message {
                    Text(message).foregroundStyle(.orange).help(message)
                }
            } else if let message = launcher.message {
                Text(message).foregroundStyle(.orange).help(message)
            } else if hit == .google {
                Label("输入搜索词后，在默认浏览器中搜索", systemImage: "globe")
            } else if hit == .passwords && launcher.passwordAccounts.isEmpty {
                Text("请先在设置中添加 1Password 账户")
            } else if hit?.windowCommand != nil {
                Label(launcher.windowTarget?.localizedName ?? "请先选中要调整的窗口", systemImage: "macwindow")
            } else if launcher.scope == .commands {
                if let details = hit?.commandDetails {
                    if hit == .recording, let recording = launcher.recording {
                        Text(recording.isStopping ? "正在将录屏保存到「下载」文件夹" : "按回车停止录制并保存视频")
                    } else {
                        Text(details.help).help(details.help)
                    }
                }
            } else if launcher.scope == .apps {
                Text("支持应用名称、别名、拼音和首字母")
            } else if launcher.folders.roots.isEmpty {
                Button("设置文件搜索范围…") { launcher.showSettings(.files) }
                    .foregroundStyle(.tint).help("打开「文件搜索」设置，添加要搜索的文件夹")
            } else if launcher.status.scanning {
                Text("正在索引 · \(launcher.status.count.formatted()) 项").monospacedDigit()
            } else if launcher.status.errors > 0 {
                Label("索引时遇到 \(launcher.status.errors) 个错误", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    .help("已索引 \(launcher.status.count) 项，\(launcher.status.errors) 个索引错误")
            } else {
                Text("已索引 \(launcher.status.count.formatted()) 项")
            }
            Spacer(minLength: 0)
            if let draft = launcher.inlineCommand {
                let google = draft.hit == .google
                let ipMode = draft.hit == .ipLookup
                let empty = draft.input.allSatisfy(\.isWhitespace)
                if ipMode {
                    HStack(spacing: 8) {
                        Button { launcher.ipLookup.copySummary() } label: {
                            HStack(spacing: 5) {
                                Text(launcher.ipLookup.info != nil && launcher.ipLookup.copied == launcher.ipLookup.info?.summary ? "已复制" : "复制信息")
                                Text("⌘").lumenKey()
                                Text("↵").lumenKey()
                            }.font(.system(size: 13))
                        }
                        .buttonStyle(LumenButton(.secondary))
                        .disabled(launcher.ipLookup.info == nil)
                        Button(action: launcher.submitInline) {
                            HStack(spacing: 7) {
                                Text(empty ? "查本机出口" : "查询地域")
                                Text("↵").lumenKey()
                            }.font(.system(size: 13))
                        }
                        .buttonStyle(LumenButton(.primary))
                        .help(empty ? "查询当前出口 IP 地域信息" : "立即查询所输入 IP 的地域信息")
                    }
                } else {
                    let submitTitle = switch draft.hit {
                    case .google: "用 Google 搜索"
                    case .tlsInspect: empty ? "打开证书页" : "检测证书"
                    case .whoisLookup: empty ? "打开 WHOIS 页" : "查询 WHOIS"
                    default: empty ? "打开翻译页" : "用大模型翻译"
                    }
                    let submitHelp = switch draft.hit {
                    case .google: "在默认浏览器中用 Google 搜索"
                    case .tlsInspect: "直连目标主机检测 HTTPS / TLS 证书"
                    case .whoisLookup: "查询域名或公网 IP 的 WHOIS 注册信息"
                    default: "在翻译页使用大模型翻译原文"
                    }
                    Button(action: launcher.submitInline) {
                        HStack(spacing: 7) {
                            Text(submitTitle)
                            Text("↵").lumenKey()
                        }.font(.system(size: 13))
                    }
                    .buttonStyle(LumenButton(.primary))
                    .disabled(google && empty)
                    .help(submitHelp)
                }
            } else if hit == .calculation {
                Button { launcher.calculator.copy() } label: {
                    HStack(spacing: 5) {
                        Text(launcher.calculator.copied ? "已复制" : "复制结果")
                            .padding(.trailing, 3)
                        Text("⌘").lumenKey()
                        Text("↵").lumenKey()
                    }.font(.system(size: 13))
                }.buttonStyle(LumenButton(.primary)).disabled(launcher.calculator.result?.output == nil)
                .help("复制不带单位和千位分隔符的数值")
            } else if let hit {
                HStack(spacing: 8) {
                    Button { launcher.openResult(hit, at: launcher.selected) } label: {
                        HStack(spacing: 7) {
                            if hit == .passwords && launcher.passwordAccounts.isEmpty {
                                Text("设置 1Password")
                            } else if hit == .keyDisplay {
                                Text(launcher.keyDisplay.enabled ? "关闭按键显示" : "开启按键显示")
                            } else if hit == .screenAnnotate {
                                Text(ScreenAnnotateController.shared.isActive ? "关闭桌面画笔" : "开启桌面画笔")
                            } else {
                                Text(hit == .recording ? launcher.recordingAction : hit.commandDetails?.action ?? "打开" + hit.kind.title)
                            }
                            Text("↵").lumenKey()
                            if hit == .google && hit == launcher.inlineCandidate {
                                Text("或").font(.caption)
                                Text("⇥").lumenKey()
                            }
                        }
                    }
                    .buttonStyle(LumenButton(.primary))
                    if (hit == .translate || hit == .ipLookup || hit == .tlsInspect || hit == .whoisLookup) && hit == launcher.inlineCandidate {
                        let inlineLabel = switch hit {
                        case .ipLookup: "输入 IP"
                        case .tlsInspect: "输入域名"
                        case .whoisLookup: "输入域名/IP"
                        default: "输入原文"
                        }
                        Button { launcher.beginInline(hit, command: launcher.text) } label: {
                            HStack(spacing: 5) {
                                Text(inlineLabel)
                                Text("⇥").lumenKey()
                            }
                        }.buttonStyle(LumenButton(.secondary)).help("按 Tab 或在命令后输入空格")
                    } else if hit.kind != .command {
                        if hit.supportsFilePreview {
                            Button { launcher.previewedFile = launcher.filePreviewCandidate } label: {
                                HStack(spacing: 5) {
                                    Text("预览")
                                    Text("空格").lumenKey()
                                }
                            }
                            .buttonStyle(LumenButton(.secondary))
                            .disabled(launcher.filePreviewCandidate == nil)
                            .help("按空格快速预览，按 ⇧空格输入空格")
                        }
                        Button { launcher.showActions(for: hit) } label: {
                            HStack(spacing: 3) {
                                Text("操作").padding(.trailing, 4)
                                Text("⌘").lumenKey()
                                Text("K").lumenKey()
                            }
                        }.buttonStyle(LumenButton(.secondary))
                    }
                }
                .font(.system(size: 13)).fixedSize()
            }
        }
        .buttonStyle(.plain).focusable(false)
        .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary).lineLimit(1)
    }
}
