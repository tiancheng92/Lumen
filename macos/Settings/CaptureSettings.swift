import SwiftUI

extension SettingsView {
    var switcherSettings: some View {
        let switcher = launcher.appSwitcher
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                settingsCaption("用 ⌘Tab 打开 Lumen 切换器", "按住 ⌘，用 Tab 或 ⇧Tab 切换应用，松开 ⌘ 确认。")
                Spacer()
                Toggle("用 ⌘Tab 打开 Lumen 切换器", isOn: Binding(get: { switcher.enabled }, set: { enabled in
                    do { try switcher.setEnabled(enabled); error = nil }
                    catch { self.error = error.localizedDescription }
                })).labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary).accessibilityLabel("用 ⌘Tab 打开 Lumen 切换器")
            }
            Divider()
            HStack {
                settingsCaption("切换器样式", switcher.style == .ring ? "内圈选应用，外圈选窗口、标签页或操作" : "每个应用一张预览，按 ↑↓ 切换窗口")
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

    @ViewBuilder var captureSettings: some View {
        Text("截图与录屏快捷键").font(.headline)
        VStack(spacing: 0) {
            shortcutRow("截图", for: .capture)
            Divider()
            shortcutRow("录屏", for: .recording)
        }.padding(.horizontal, 16).lumenCard()
        Text("录屏时，单击窗口选择整个应用，拖动选择区域，按 F 选择全屏。按回车开始，再按录屏快捷键停止并保存到「下载」文件夹。")
            .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary).fixedSize(horizontal: false, vertical: true)
        Text("按键显示").font(.headline)
        VStack(spacing: 0) {
            HStack {
                settingsCaption("在桌面右下角显示按键", "录屏时暂停桌面显示。要在视频中显示按键，请打开录屏工具栏的「按键」。")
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
            shortcutRow("框选 OCR", for: .ocr)
            Divider()
            shortcutRow("文档矫正", for: .document)
            Divider()
            shortcutRow("画框翻译", for: .imageTranslation)
        }.padding(.horizontal, 16).lumenCard()
        Text("系统权限").font(.headline)
        VStack(spacing: 0) {
            HStack {
                settingsCaption("屏幕录制权限", "截图、录屏、框选 OCR、文档矫正、画框翻译和窗口预览需要此权限。")
                Spacer()
                settingsPermission(canCapture)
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
        .padding(.horizontal, 16).lumenCard()
    }
}
