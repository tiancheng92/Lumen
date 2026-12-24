import SwiftUI

@MainActor func settingsKeyHint(_ text: String, _ keys: String...) -> some View {
    HStack(spacing: 4) {
        Text(text)
        Spacer()
        ForEach(keys, id: \.self) { Text($0).lumenKey() }
    }.frame(height: 37)
}

@MainActor func settingsPermission(_ granted: Bool) -> some View {
    Label(granted ? "已授权" : "未授权", systemImage: granted ? "checkmark.circle.fill" : "info.circle")
        .font(.system(size: 12)).foregroundStyle(granted ? Color.green : .orange)
        .fixedSize()
}

@MainActor func settingsCaption(_ title: String, _ detail: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
        Text(title).font(.system(size: 14, weight: .medium))
        Text(detail).font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
    }
}

extension SettingsView {
    func shortcutRow(_ label: String, for action: LauncherKey) -> some View {
        let failure = launcher.hotkeys[action]?.error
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
                settingsCaption(label, hint)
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

    func update(_ work: () throws -> Void) {
        do { try work(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}
