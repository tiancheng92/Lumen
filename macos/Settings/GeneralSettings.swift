import ServiceManagement
import SwiftUI

extension SettingsView {
    private var resetDescription: String {
        switch launcher.resetDelay {
        case 0: "收起窗口时清空输入，返回「全部」标签。"
        case -1: "不自动重置。再次打开时恢复上次的页面、输入和标签。"
        default: "收起后开始计时。到时清空输入，返回「全部」标签。"
        }
    }

    @ViewBuilder var general: some View {
        Text("启动与搜索").font(.headline)
        VStack(spacing: 0) {
            HStack {
                settingsCaption("登录时启动", "登录 Mac 后在后台运行 Lumen")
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
                settingsCaption("返回主搜索", resetDescription)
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
            shortcutRow("锁定屏幕", for: .lockScreen)
        }.padding(.horizontal, 16).lumenCard()
        if let error {
            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange).font(.system(size: 13))
        }
        Text("搜索窗口内的操作").font(.headline)
        VStack(spacing: 0) {
            settingsKeyHint("切换到下一个搜索标签", "Tab")
            Divider()
            settingsKeyHint("切换到上一个搜索标签", "⇧Tab")
            Divider()
            settingsKeyHint("在访达中显示所选应用或文件", "⌘", "↵")
            Divider()
            settingsKeyHint("打开设置", "⌘", ",")
            Divider()
            settingsKeyHint("使用 Google 搜索", "gs", "空格或 Tab", "搜索词", "↵")
        }
        .padding(.horizontal, 16).lumenCard()
        Text("选中「翻译」或「Google 搜索」时，按 Tab 进入输入框。")
            .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
    }

    func syncLogin() {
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
