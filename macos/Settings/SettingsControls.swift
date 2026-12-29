import SwiftUI

enum SettingsLayout {
    static let rowHeight: CGFloat = 60
    static let compactRowHeight: CGFloat = 44
    static let keyRowHeight: CGFloat = 40
    static let pickerWidth: CGFloat = 148
    static let widePickerWidth: CGFloat = 176
}

struct SettingsSearchField: View {
    let prompt: String
    @Binding var query: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(focused ? LumenStyle.accent : LumenStyle.secondary)
            TextField(prompt, text: $query)
                .textFieldStyle(.plain)
                .focused($focused)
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
        .lumenField(focused: focused)
    }
}

enum SettingsNoticeKind {
    case error, warning, info

    var icon: String {
        switch self {
        case .error: "exclamationmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .error: LumenStyle.coral
        case .warning: LumenStyle.amber
        case .info: LumenStyle.accent
        }
    }
}

@MainActor func settingsSectionTitle(_ title: String, top: CGFloat = 4) -> some View {
    Text(title)
        .font(.system(size: 13.5, weight: .semibold))
        .foregroundStyle(LumenStyle.ink)
        .padding(.top, top)
}

@MainActor func settingsNotice(_ message: String, kind: SettingsNoticeKind = .warning) -> some View {
    Label(message, systemImage: kind.icon)
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(kind.tint)
        .fixedSize(horizontal: false, vertical: true)
}

@MainActor func settingsKeyHint(_ text: String, _ keys: String...) -> some View {
    HStack(spacing: 4) {
        Text(text).font(.system(size: 13, weight: .medium))
        Spacer()
        ForEach(keys, id: \.self) { Text($0).lumenKey() }
    }.frame(minHeight: SettingsLayout.keyRowHeight)
}

@MainActor func settingsPermission(_ granted: Bool, grantedText: String = "已授权", deniedText: String = "未授权") -> some View {
    let color = granted ? LumenStyle.mint : LumenStyle.amber
    return Label(granted ? grantedText : deniedText,
                 systemImage: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(color)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(color.opacity(0.13), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.25), lineWidth: 0.6))
        .fixedSize()
}

@MainActor func settingsCaption(_ title: String, _ detail: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.system(size: 14, weight: .medium))
        Text(detail).font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor func settingsPermissionRow(
    title: String,
    detail: String,
    granted: Bool,
    grantedText: String = "已授权",
    deniedText: String = "未授权",
    actionTitle: String,
    action: @escaping () -> Void
) -> some View {
    HStack(spacing: 12) {
        settingsCaption(title, detail)
        Spacer(minLength: 8)
        settingsPermission(granted, grantedText: grantedText, deniedText: deniedText)
        Button(actionTitle, action: action)
            .buttonStyle(LumenButton(.secondary))
            .controlSize(.small)
    }
    .padding(.vertical, 10)
    .frame(minHeight: SettingsLayout.rowHeight)
}

struct SettingsSection<Content: View>: View {
    let title: String
    var topSpacing: CGFloat = 4
    var footer: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            settingsSectionTitle(title, top: topSpacing)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .padding(.horizontal, 16)
            .lumenCard()
            if let footer, !footer.isEmpty {
                Text(footer)
                    .font(.system(size: 12))
                    .foregroundStyle(LumenStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 1)
            }
        }
    }
}

extension SettingsView {
    func shortcutRow(_ label: String, for action: LauncherKey) -> some View {
        let failure = launcher.hotkeys[action]?.error
        let shortcut = launcher.binding(for: action)
        let canClear = action != .search
        let hint = switch action {
        case .search: "按一次打开搜索，再按一次收起窗口。"
        case .lockScreen where shortcut == action.fallback: "⌘L 会锁定 Mac，浏览器将无法用它定位地址栏。"
        case .lockScreen where shortcut == nil: "未设置全局快捷键，仍可通过搜索或菜单栏锁屏。"
        case .capture where shortcut == nil: "未设置全局快捷键，仍可通过搜索或菜单栏截图。"
        case .capture: "选区后可标注。按 ⌘S 直接保存到「下载」文件夹。"
        case .recording where shortcut == nil: "未设置全局快捷键，仍可通过搜索或菜单栏录屏。"
        case .recording: "系统声音和麦克风可独立开关。两项都关闭时只录画面。"
        case .ocr where shortcut == nil: "未设置全局快捷键，仍可通过搜索或菜单栏框选 OCR。"
        case .ocr: "在本机识别文字，置顶截图后可选取并复制。"
        case .document where shortcut == action.fallback: "矫正倾斜页面。⌃⌘D 可能与系统查词快捷键冲突。"
        case .document where shortcut == nil: "未设置全局快捷键，仍可通过搜索或菜单栏矫正文档。"
        case .document: "调整文档四角后按回车置顶，按空格对照原图。"
        case .imageTranslation where shortcut == nil: "未设置全局快捷键，仍可通过搜索或菜单栏画框翻译。"
        case .imageTranslation where navigation.page == .translation: "将选区文字发送给模型，译为首选语言。快捷键与「截图与录屏」同步。"
        case .imageTranslation: "将选区文字发送给模型，译为「翻译」中设置的首选语言。"
        case .clipboard where shortcut == nil: "未设置全局快捷键，仍可通过菜单栏打开剪贴板。"
        case .clipboard: "显示或收起剪贴板历史。"
        case .assistant: "再次按下立即停止助手并收起悬浮条。"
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
            HStack(spacing: 8) {
                settingsCaption(label, hint)
                Spacer(minLength: 8)
                ShortcutRecorder(shortcut: shortcut, onChange: { apply($0) }, label: label)
                if canClear && (shortcut != nil || failure != nil) {
                    Button { apply(nil) } label: {
                        Image(systemName: "xmark").frame(width: 30, height: 30)
                    }.buttonStyle(LumenButton(.icon)).accessibilityLabel("清除\(label)").help("清除\(label)")
                }
                Button { apply(action.fallback) } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 30, height: 30)
                }
                .buttonStyle(LumenButton(.icon))
                .disabled(shortcut == action.fallback && failure == nil)
                .accessibilityLabel("恢复默认\(label)").help("恢复为 \(action.fallback.title)")
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)
            if let warning {
                settingsNotice(warning, kind: .warning)
                    .padding(.bottom, 10)
            }
        }
    }

    func update(_ work: () throws -> Void) {
        do { try work(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}
