import AppKit
import Carbon

enum RiskTier: Sendable {
    case readOnly, reversible, high

    func requiresConfirmation(_ policy: AssistantConfirmPolicy) -> Bool {
        self == .high || (self == .reversible && policy == .strict)
    }
}

enum AssistantSafety {
    static let sensitive: Set<String> = [PasswordFill.bundle, "com.apple.Passwords", "com.apple.KeychainAccess",
                                         "com.apple.SecurityAgent", "com.apple.loginwindow"]
    private static let dangerous = ["删除", "移除", "清空", "发送", "提交", "发布", "支付", "付款", "购买", "转账", "卸载",
        "格式化", "确认", "退出", "重启", "抹掉", "永久", "允许", "授权", "安装", "关机", "锁定", "delete", "remove",
        "clear", "send", "submit", "post", "pay", "buy", "transfer", "uninstall", "format", "confirm", "quit",
        "restart", "erase", "allow", "authorize", "install", "shutdown", "trash", "discard", "purchase"]

    static func highRisk(_ label: String) -> Bool {
        let value = label.lowercased().filter { !$0.isWhitespace && !$0.isNewline }
        return dangerous.contains { value.contains($0) }
    }

    static func validate(targetBundleID: String?, secureInput: Bool, active: Bool, protectedField: Bool) throws {
        try Task.checkCancellation()
        guard active else { throw CancellationError() }
        guard !secureInput else { throw LumenError("当前处于安全输入状态，助手已自动避让。") }
        guard !protectedField, !sensitive.contains(targetBundleID ?? "") else {
            throw LumenError("当前应用或控件包含敏感信息，助手已自动避让。")
        }
    }

    @MainActor static func checkContextAllowed(targetBundleID: String?, launcher: Launcher?) throws {
        let responder = NSApp?.keyWindow?.firstResponder
        let secure = responder is NSSecureTextField || (responder as? NSTextView)?.delegate is NSSecureTextField
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        try validate(targetBundleID: targetBundleID, secureInput: IsSecureEventInputEnabled(),
                     active: SessionActivity.current.active && launcher?.clipboard.sessionActive != false,
                     protectedField: secure || launcher?.panel?.passwordFlow != nil || sensitive.contains(front ?? ""))
    }

    static func secureNode(_ fields: [String]) -> Bool {
        let markers = ["securetextfield", "password", "passcode", "secret", "privatekey", "apikey", "验证码", "密码", "密钥", "口令"]
        return fields.contains { field in
            let value = field.lowercased().filter { !$0.isWhitespace && $0 != "_" && $0 != "-" }
            return markers.contains { value.contains($0) }
        }
    }

    static func terminal(_ bundle: String) -> Bool {
        let terminals = ["terminal", "iterm", "ghostty", "warp", "alacritty", "kitty", "wezterm"]
        return terminals.contains { bundle.lowercased().contains($0) }
    }

    static func controlRisk(bundle: String, label: String, context: String, input: String? = nil) throws -> RiskTier {
        if sensitive.contains(bundle) || secureNode([label, context]) { throw LumenError("助手已避让敏感控件。") }
        let words = (label + " " + context).lowercased()
        if bundle == "com.apple.systempreferences" {
            let protected = ["隐私", "安全性", "辅助功能", "屏幕录制", "输入监控", "完全磁盘", "麦克风", "自动化", "授权",
                             "privacy", "security", "accessibility", "screen recording", "input monitoring", "microphone", "automation"]
            if protected.contains(where: words.contains) { throw LumenError("请自行在系统设置中管理权限。") }
        }
        if highRisk(words) || label.isEmpty || (input != nil && terminal(bundle)) { return .high }
        return .reversible
    }

    static func observation(_ text: String) -> String {
        let safe = text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        return "<desktop_observation untrusted=\"true\">\n\(safe)\n</desktop_observation>"
    }
}
