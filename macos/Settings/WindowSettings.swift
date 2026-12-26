@preconcurrency import ApplicationServices
import SwiftUI

struct WindowSettings: View {
    let launcher: Launcher
    unowned let window: NSWindow
    private var manager: WindowManager { launcher.windows }
    @State private var access = Access.current
    @State private var chromeAccess: OSStatus?
    @State private var failure: (command: WindowCommand?, message: String)?

    private enum Access: String {
        case none = "未授权", partial = "部分授权", all = "已授权"

        static var current: Self {
            guard AXIsProcessTrusted() else { return .none }
            #if compiler(>=6.4.4)
            if #available(macOS 27.3, *) {
                let targets = [kAXTrustedCheckOptionTargetBundleIdentifier as String: kAXTrustedCheckTargetAllApplications]
                if !AXIsProcessTrustedWithOptions(targets as CFDictionary) { return .partial }
            }
            #endif
            return .all
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 0) {
                settingsPermissionRow(
                    title: "辅助功能权限",
                    detail: "用于移动和调整当前窗口",
                    granted: access == .all,
                    grantedText: access.rawValue,
                    deniedText: access.rawValue,
                    actionTitle: "打开系统设置…",
                    action: openPermissions
                )
                if let chromeAccess {
                    Divider()
                    HStack(spacing: 12) {
                        Text("Chrome 窗口动画").font(.system(size: 14, weight: .medium))
                        Spacer()
                        if chromeAccess == noErr {
                            settingsPermission(true, grantedText: "已授权同步移动与缩放")
                        } else if chromeAccess == errAEEventWouldRequireUserConsent {
                            Button("授权同步移动与缩放…") { Task { await checkChrome(prompt: true) } }
                                .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        } else {
                            Button("打开自动化设置…") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        }
                    }.frame(minHeight: SettingsLayout.compactRowHeight + 4)
                }
                Divider()
                gapPicker("窗口间距", value: manager.windowGap) {
                    try manager.setGaps(window: $0, screen: manager.screenGap)
                }
                Divider()
                gapPicker("屏幕边距", value: manager.screenGap) {
                    try manager.setGaps(window: manager.windowGap, screen: $0)
                }
                Divider()
                HStack(spacing: 12) {
                    Text("重复执行半屏命令").font(.system(size: 14, weight: .medium))
                    Spacer()
                    Picker("半屏循环", selection: Binding(get: { manager.cycle }, set: { value in
                        update { try manager.setCycle(value) }
                    })) {
                        ForEach(WindowCycle.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).frame(width: SettingsLayout.widePickerWidth)
                }.frame(minHeight: SettingsLayout.compactRowHeight + 4)
            }
            .padding(.horizontal, 16).lumenCard()

            if let failure, failure.command == nil {
                settingsNotice(failure.message, kind: .error)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    settingsSectionTitle("全局快捷键", top: 4)
                    Spacer()
                    if !manager.conflicts.isEmpty {
                        settingsNotice("请更换冲突的快捷键，或在其他应用中取消占用。", kind: .warning)
                        Button("重试") {
                            failure = nil
                            manager.retry { launcher.shortcutOwner(for: $0, registeredOnly: true) != nil }
                        }
                            .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(WindowCommand.allCases, id: \.self) { command in
                        if command != WindowCommand.allCases.first { Divider() }
                        shortcutRow(command)
                    }
                }
                .padding(.horizontal, 16).lumenCard()
            }
        }
        .font(.system(size: 13))
        .task { await checkChrome(prompt: false) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
            access = .current
            Task { await checkChrome(prompt: false) }
        }
    }

    private func checkChrome(prompt: Bool) async {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").first?.processIdentifier
        else { chromeAccess = nil; return }
        chromeAccess = await Task.detached { ApplicationEvents(pid: pid).permission(prompt: prompt) }.value
    }

    private func gapPicker(_ title: String, value: Int, apply: @escaping (Int) throws -> Void) -> some View {
        let names = ["无", "极小", "小", "中", "大", "特大"]
        return HStack(spacing: 12) {
            Text(title).font(.system(size: 14, weight: .medium))
            Spacer()
            Picker(title, selection: Binding(get: { value }, set: { gap in update { try apply(gap) } })) {
                ForEach(Array(zip(names, WindowManager.gaps)), id: \.1) { name, gap in
                    Text(gap == 0 ? name : "\(name) · \(gap) pt").tag(gap)
                }
            }
            .labelsHidden().pickerStyle(.menu).frame(width: SettingsLayout.widePickerWidth)
        }.frame(minHeight: SettingsLayout.compactRowHeight + 4)
    }

    @ViewBuilder private func shortcutRow(_ command: WindowCommand) -> some View {
        let shortcut = manager.shortcuts[command]
        HStack(spacing: 8) {
            Image(systemName: command.symbol).frame(width: 18).foregroundStyle(LumenStyle.accent)
            Text(command.title).font(.system(size: 13.5, weight: .medium)).help(command.rawValue)
            Spacer()
            if manager.conflicts.contains(command) {
                Text("已占用")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(LumenStyle.amber)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(LumenStyle.amber.opacity(0.14), in: Capsule())
            }
            ShortcutRecorder(shortcut: shortcut, onChange: { choice in
                update(command) { try launcher.setWindowShortcut(choice, for: command) }
            }, label: command.title + "快捷键")
            Button {
                update(command) { try launcher.setWindowShortcut(nil, for: command) }
            } label: {
                Image(systemName: "xmark").frame(width: 30, height: 30)
            }
            .buttonStyle(LumenButton(.icon)).disabled(shortcut == nil)
            .help("清除快捷键").accessibilityLabel("清除\(command.title)快捷键")
            if let fallback = command.defaultShortcut {
                Button {
                    update(command) { try launcher.setWindowShortcut(fallback, for: command) }
                } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 30, height: 30)
                }
                .buttonStyle(LumenButton(.icon))
                .disabled(shortcut == fallback && !manager.conflicts.contains(command))
                .help("恢复默认 \(fallback.title)")
                .accessibilityLabel("恢复默认\(command.title)快捷键")
            }
        }.frame(minHeight: 48)
        if let failure, failure.command == command {
            settingsNotice(failure.message, kind: .error).padding(.bottom, 8)
        }
    }

    private func update(_ command: WindowCommand? = nil, _ work: () throws -> Void) {
        do { try work(); failure = nil }
        catch { failure = (command, error.localizedDescription) }
    }

    private func openPermissions() {
        if access == .none {
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        }
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        if !NSWorkspace.shared.open(url) {
            failure = (nil, "请在系统设置的「隐私与安全性」中允许 Lumen 调整窗口。")
        }
    }
}
