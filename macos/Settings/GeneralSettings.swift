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
        SettingsSection(
            title: "启动与搜索",
            topSpacing: 0,
            footer: launcher.resetDelay != 0
                ? "剪贴板和 1Password 页面不会自动恢复。退出 Lumen 后不保留页面和输入。"
                : nil
        ) {
            HStack(spacing: 12) {
                settingsCaption("登录时启动", "登录 Mac 后在后台运行 Lumen")
                Spacer()
                Toggle("登录时启动", isOn: Binding(get: { login == .enabled }, set: setLogin))
                    .labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary).accessibilityLabel("登录时启动")
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)
            if login == .requiresApproval {
                HStack {
                    settingsNotice("需要在系统设置中允许 Lumen 登录时启动。", kind: .warning)
                    Spacer()
                    Button("打开登录项设置…") { SMAppService.openSystemSettingsLoginItems() }
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
                .padding(.bottom, 12)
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
                }
                .labelsHidden().pickerStyle(.menu).frame(width: SettingsLayout.pickerWidth)
                .accessibilityHint(resetDescription)
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)
        }

        AttendanceSettings(reminder: launcher.attendance)

        SettingsSection(title: "全局快捷键") {
            shortcutRow("搜索窗口", for: .search)
            Divider()
            shortcutRow("剪贴板历史", for: .clipboard)
            Divider()
            shortcutRow("锁定屏幕", for: .lockScreen)
            Divider()
            HStack(spacing: 12) {
                settingsCaption("全部命令快捷键与别名", "为全部 \(CommandCatalog.all.count) 个内置命令配置快捷键、别名和内联触发词")
                Spacer()
                Button("前往「命令管理」…") { navigation.page = .commands }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
            }
            .padding(.vertical, 8)
            .frame(minHeight: SettingsLayout.rowHeight)
        }

        if let error {
            settingsNotice(error, kind: .error)
        }

        SettingsSection(
            title: "搜索窗口内的操作与内联查询",
            footer: "选中任意支持内联查询的命令时，按 Tab 或输入空格即可直接进入内联输入；触发词可在「命令管理」中修改或关闭。"
        ) {
            settingsKeyHint("切换到下一个 / 上一个搜索标签", "Tab", "⇧Tab")
            Divider()
            settingsKeyHint("在访达中显示所选应用或文件", "⌘", "↵")
            Divider()
            settingsKeyHint("打开操作菜单 / 打开设置", "⌘K", "⌘,")
            Divider()
            inlineHintRow("Google 搜索", trigger: launcher.primaryInlineTrigger(for: .google), "空格或 Tab", "搜索词", "↵")
            Divider()
            inlineHintRow("大模型快捷翻译", trigger: launcher.primaryInlineTrigger(for: .translate), "空格或 Tab", "原文", "↵")
            Divider()
            inlineHintRow("IP 地域即时查询", trigger: launcher.primaryInlineTrigger(for: .ipLookup), "空格或 Tab", "IP（可留空）")
            Divider()
            inlinePairHintRow("HTTPS 证书 / WHOIS 速查",
                              triggers: [launcher.primaryInlineTrigger(for: .tlsInspect),
                                         launcher.primaryInlineTrigger(for: .whoisLookup)].compactMap { $0 },
                              "空格", "域名", "↵")
        }
    }

    @ViewBuilder private func inlineHintRow(_ title: String, trigger: String?, _ tail: String...) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 13, weight: .medium))
            Spacer()
            if let trigger {
                Text(trigger).lumenKey()
                ForEach(tail, id: \.self) { Text($0).lumenKey() }
            } else {
                Text("已关闭")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(LumenStyle.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
        }.frame(minHeight: SettingsLayout.keyRowHeight)
    }

    @ViewBuilder private func inlinePairHintRow(_ title: String, triggers: [String], _ tail: String...) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 13, weight: .medium))
            Spacer()
            if !triggers.isEmpty {
                ForEach(triggers, id: \.self) { Text($0).lumenKey() }
                ForEach(tail, id: \.self) { Text($0).lumenKey() }
            } else {
                Text("已关闭")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(LumenStyle.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
        }.frame(minHeight: SettingsLayout.keyRowHeight)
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
