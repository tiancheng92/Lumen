@preconcurrency import ApplicationServices
import SwiftUI

struct WindowSettings: View {
    let manager: WindowManager
    unowned let window: NSWindow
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
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("辅助功能权限").font(.headline)
                        Text("用于移动和调整当前窗口").foregroundStyle(LumenStyle.secondary)
                    }
                    Spacer()
                    Label(access.rawValue, systemImage: access == .all ? "checkmark.circle.fill" : "info.circle")
                        .foregroundStyle(access == .all ? Color.green : .orange)
                    Button("打开系统设置…", action: openPermissions)
                }.frame(minHeight: 64)
                if let chromeAccess {
                    Divider()
                    HStack {
                        Text("Chrome 窗口动画")
                        Spacer()
                        if chromeAccess == noErr {
                            Label("已授权同步移动与缩放", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else if chromeAccess == errAEEventWouldRequireUserConsent {
                            Button("授权同步移动与缩放…") { Task { await checkChrome(prompt: true) } }
                        } else {
                            Button("打开自动化设置…") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                    }.frame(minHeight: 44)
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
                HStack {
                    Text("重复执行半屏命令")
                    Spacer()
                    Picker("半屏循环", selection: Binding(get: { manager.cycle }, set: { value in
                        update { try manager.setCycle(value) }
                    })) {
                        ForEach(WindowCycle.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().frame(width: 180)
                }.frame(minHeight: 44)
            }
            .padding(.horizontal, 16).lumenCard()
            if let failure, failure.command == nil {
                Text(failure.message).foregroundStyle(.orange)
            }
            HStack {
                Text("全局快捷键").font(.headline)
                Spacer()
                if !manager.conflicts.isEmpty {
                    Text("请更换冲突的快捷键，或在其他应用中取消占用。").foregroundStyle(.orange).font(.caption)
                    Button("重试") { failure = nil; manager.retry() }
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
        return HStack {
            Text(title)
            Spacer()
            Picker(title, selection: Binding(get: { value }, set: { gap in update { try apply(gap) } })) {
                ForEach(Array(zip(names, WindowManager.gaps)), id: \.1) { name, gap in
                    Text(gap == 0 ? name : "\(name) · \(gap) pt").tag(gap)
                }
            }.labelsHidden().frame(width: 180)
        }.frame(minHeight: 44)
    }

    @ViewBuilder private func shortcutRow(_ command: WindowCommand) -> some View {
        let shortcut = manager.shortcuts[command]
        HStack {
            Image(systemName: command.symbol).frame(width: 18).foregroundStyle(LumenStyle.accent)
            Text(command.title).help(command.rawValue)
            Spacer()
            if manager.conflicts.contains(command) {
                Text("已占用").font(.caption).foregroundStyle(.orange)
            }
            ShortcutRecorder(shortcut: shortcut, onChange: { choice in
                update(command) { try manager.bind(command, to: choice) }
            }, label: command.title + "快捷键")
            Button {
                update(command) { try manager.bind(command, to: nil) }
            } label: {
                Image(systemName: "xmark.circle").frame(width: 26, height: 30)
            }
            .buttonStyle(.plain).disabled(shortcut == nil)
            .help("清除快捷键").accessibilityLabel("清除\(command.title)快捷键")
        }.frame(minHeight: 48)
        if let failure, failure.command == command {
            Text(failure.message).foregroundStyle(.orange).padding(.bottom, 8)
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
