import SwiftUI

extension SettingsView {
    var switcherSettings: some View {
        let switcher = launcher.appSwitcher
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                settingsCaption("用 ⌘Tab 打开 Lumen 切换器", "按住 ⌘，用 Tab 或 ⇧Tab 切换应用，松开 ⌘ 确认。")
                Spacer()
                Toggle("用 ⌘Tab 打开 Lumen 切换器", isOn: Binding(get: { switcher.enabled }, set: { enabled in
                    do { try switcher.setEnabled(enabled); error = nil }
                    catch { self.error = error.localizedDescription }
                }))
                .labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary)
                .accessibilityLabel("用 ⌘Tab 打开 Lumen 切换器")
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)

            Divider()

            HStack(spacing: 12) {
                settingsCaption(
                    "切换器样式",
                    switcher.style == .ring
                        ? "内圈选应用，外圈选窗口、标签页或操作；用 ↑↓ 选择，滚动翻页。"
                        : "每个应用一张窗口预览，按 ↑↓ 切换窗口。"
                )
                Spacer()
                LumenSegments(selection: switcher.style, spacing: 2) { styles in
                    ForEach([SwitcherStyle.row, .ring], id: \.self) { style in
                        Button {
                            do { try switcher.setStyle(style); error = nil }
                            catch { self.error = error.localizedDescription }
                        } label: {
                            Text(style == .row ? "窗口预览" : "圆环")
                                .font(.system(size: 12.5, weight: switcher.style == style ? .semibold : .medium))
                                .lumenSegment(selected: switcher.style == style, in: styles)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(Color.primary.opacity(0.055), in: LumenStyle.control)
                .overlay(LumenStyle.control.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7))
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)

            if switcher.style == .row && !canCapture {
                Divider()
                HStack(spacing: 10) {
                    settingsNotice("窗口预览需要屏幕录制权限。", kind: .info)
                    Spacer()
                    Button("前往「截图与录屏」…") { navigation.page = .capture }
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
                .padding(.vertical, 10)
            }

            if switcher.enabled && !switcher.active {
                Divider()
                HStack(spacing: 8) {
                    settingsNotice("暂由系统切换，请允许 Lumen 使用辅助功能。", kind: .warning)
                    Spacer()
                    Button("打开系统设置…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                    Button("重试") { switcher.updateTap() }
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
                .padding(.vertical, 10)
            }
        }
        .padding(.horizontal, 16)
        .lumenCard()
        .onAppear { switcher.updateTap(); canCapture = CGPreflightScreenCaptureAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
            guard navigation.open else { return }
            switcher.updateTap()
            canCapture = CGPreflightScreenCaptureAccess()
        }
    }

    @ViewBuilder var captureSettings: some View {
        SettingsSection(
            title: "截图与录屏快捷键",
            topSpacing: 0,
            footer: "录屏时，单击窗口选择整个应用，拖动选择区域，按 F 选择全屏。按回车开始，再按录屏快捷键停止并保存到「下载」文件夹。"
        ) {
            shortcutRow("截图", for: .capture)
            Divider()
            shortcutRow("录屏", for: .recording)
        }

        SettingsSection(title: "桌面辅助工具") {
            HStack(spacing: 12) {
                settingsCaption("在桌面右下角显示按键", "录屏时暂停桌面显示。要在视频中显示按键，请打开录屏工具栏的「按键」。")
                Spacer()
                Toggle("按键显示", isOn: Binding(get: { launcher.keyDisplay.enabled }, set: { enabled in
                    update { try launcher.keyDisplay.setEnabled(enabled) }
                }))
                .labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary)
                .accessibilityLabel("桌面按键显示")
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)
            Divider()
            HStack(spacing: 8) {
                settingsCaption("桌面画笔快捷键", "在实时桌面上直接画笔、箭头、荧光笔和激光笔标注，按 Tab 切换鼠标穿透。")
                Spacer(minLength: 8)
                let annotateShortcut = launcher.commandShortcut(for: .screenAnnotate)
                ShortcutRecorder(shortcut: annotateShortcut, onChange: { choice in
                    update { try launcher.setCommandShortcut(choice, for: .screenAnnotate) }
                }, label: "桌面画笔快捷键")
                if annotateShortcut != nil || launcher.commandHotkeys[Hit.screenAnnotate.path]?.error != nil {
                    Button {
                        update { try launcher.setCommandShortcut(nil, for: .screenAnnotate) }
                    } label: {
                        Image(systemName: "xmark").frame(width: 30, height: 30)
                    }
                    .buttonStyle(LumenButton(.icon))
                    .accessibilityLabel("清除桌面画笔快捷键")
                    .help("清除桌面画笔快捷键")
                }
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)
            if let annotateError = launcher.commandHotkeys[Hit.screenAnnotate.path]?.error {
                settingsNotice(annotateError, kind: .warning)
                    .padding(.bottom, 10)
            }
        }

        if let error {
            settingsNotice(error, kind: .error)
        }

        SettingsSection(title: "识别、矫正与翻译") {
            shortcutRow("框选 OCR", for: .ocr)
            Divider()
            shortcutRow("文档矫正", for: .document)
            Divider()
            shortcutRow("画框翻译", for: .imageTranslation)
        }

        SettingsSection(
            title: "系统权限",
            footer: !canCapture ? "授权后，请按系统提示重新打开 Lumen。" : nil
        ) {
            settingsPermissionRow(
                title: "屏幕录制权限",
                detail: "截图、录屏、框选 OCR、文档矫正、画框翻译和窗口预览需要此权限。",
                granted: canCapture,
                actionTitle: "打开系统设置…"
            ) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
            .onAppear { canCapture = CGPreflightScreenCaptureAccess() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
                canCapture = CGPreflightScreenCaptureAccess()
            }
        }

        SettingsSection(title: "截图操作") {
            settingsKeyHint("选择整个屏幕", "F")
            Divider()
            settingsKeyHint("选区后开始长截图", "S")
            Divider()
            settingsKeyHint("单击放置序号，双击序号编辑右侧批注", "N")
            Divider()
            settingsKeyHint("复制截图", "↵")
            Divider()
            settingsKeyHint("将截图保存到「下载」文件夹", "⌘", "S")
            Divider()
            settingsKeyHint("贴图置顶", "P")
            Divider()
            settingsKeyHint("取消截图", "Esc")
        }
    }
}
