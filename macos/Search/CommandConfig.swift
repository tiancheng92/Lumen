import Foundation

struct CommandOption: Equatable, Sendable {
    var aliases: [String]
    var aliasesCustomized: Bool
    var inlineTrigger: String
    var inlineEnabled: Bool
    var shortcut: Shortcut?
    var enabled: Bool

    init(
        aliases: [String] = [],
        aliasesCustomized: Bool? = nil,
        inlineTrigger: String = "",
        inlineEnabled: Bool = true,
        shortcut: Shortcut? = nil,
        enabled: Bool = true
    ) {
        self.aliases = aliases
        self.aliasesCustomized = aliasesCustomized ?? !aliases.isEmpty
        self.inlineTrigger = inlineTrigger
        self.inlineEnabled = inlineEnabled
        self.shortcut = shortcut
        self.enabled = enabled
    }

    static let `default` = CommandOption()
    var isDefault: Bool { self == .default }
    var hasBehaviorCustomization: Bool {
        aliasesCustomized || !inlineTrigger.isEmpty || !inlineEnabled || !enabled
    }

    func effectiveAliases(builtIn: [String]) -> [String] {
        aliasesCustomized ? aliases : builtIn
    }

    func addedCustomAliases(builtIn: [String]) -> [String] {
        guard aliasesCustomized else { return [] }
        let base = Set(builtIn.map { $0.lowercased() })
        return aliases.filter { !base.contains($0.lowercased()) }
    }

    static func parseAliases(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split { $0 == "," || $0 == "，" || $0.isNewline }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    static func validateInlineTrigger(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        guard trimmed.utf8.count <= 16,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw LumenError("内联触发词不能包含空格或控制字符，且最多 16 字节。")
        }
        return trimmed
    }
}

enum CommandCategory: String, CaseIterable, Sendable {
    case all = "全部"
    case inline = "内联查询"
    case networkDev = "网络与开发"
    case productivity = "效率与媒体"
    case captureSystem = "截图与系统"
    case window = "窗口管理"
}

struct CommandDescriptor: Identifiable, Equatable, Sendable {
    let hit: Hit
    let category: CommandCategory
    let defaultInlineTrigger: String?
    let inlinePlaceholder: String?
    let builtInAliases: [String]
    let customHotKeyID: UInt32?

    var id: String { hit.path }
    var supportsInline: Bool { defaultInlineTrigger != nil }

    func matches(_ filter: CommandCategory) -> Bool {
        switch filter {
        case .all: true
        case .inline: supportsInline
        default: category == filter
        }
    }
}

enum CommandCatalog {
    static let customHotkeyCommands: [Hit] = [
        .screenAnnotate, .keyDisplay, .translate, .google, .ipLookup, .tlsInspect, .whoisLookup,
        .redactClipboard, .subjectCutout, .switchApps, .cloudMusic, .bilibili, .brew, .processes,
        .uninstall, .passwords, .restartLumen, .quitLumen
    ] + DeveloperTool.allCases.map(\.hit) + [.yunshu, .wallpaper, .resources]

    private static let hotKeyIDByPath: [String: UInt32] = Dictionary(
        uniqueKeysWithValues: customHotkeyCommands.enumerated().map { ($0.element.path, 50 + UInt32($0.offset)) }
    )
    private static let hitByHotKeyID: [UInt32: Hit] = Dictionary(
        uniqueKeysWithValues: customHotkeyCommands.enumerated().map { (50 + UInt32($0.offset), $0.element) }
    )

    static func hotKeyID(for hit: Hit) -> UInt32? { hotKeyIDByPath[hit.path] }
    static func hit(forHotKeyID id: UInt32) -> Hit? { hitByHotKeyID[id] }

    static let all: [CommandDescriptor] = {
        let primary: [(Hit, CommandCategory, String?, String?, [String])] = [
            // 网络与开发
            (.google, .networkDev, "gs", "gs <搜索词>", ["gs", "google"]),
            (.ipLookup, .networkDev, "ip", "ip [IP地址]", ["ip", "myip", "本机ip"]),
            (.tlsInspect, .networkDev, "tls", "tls <域名[:端口]>", ["tls", "ssl", "cert", "domain", "证书"]),
            (.whoisLookup, .networkDev, "whois", "whois <域名或IP>", ["whois", "domain", "域名查询"]),
            (.yunshu, .networkDev, nil, nil, Search.yunshuAliases),
            (DeveloperTool.timestamp.hit, .networkDev, "ts", "ts <时间戳/日期>", ["ts", "timestamp", "时间戳"]),
            (DeveloperTool.json.hit, .networkDev, "json", "json <JSON文本>", ["json"]),
            (DeveloperTool.base64.hit, .networkDev, "b64", "b64 <文本>", ["b64", "base64"]),
            (DeveloperTool.jwt.hit, .networkDev, "jwt", "jwt <令牌>", ["jwt"]),
            (DeveloperTool.cron.hit, .networkDev, "cron", "cron <表达式>", ["cron", "crontab"]),
            (.processes, .networkDev, "ps", "ps <进程> / port <端口>", ["ps", "port", "kill", "进程", "端口"]),
            (.brew, .networkDev, nil, nil, ["brew", "homebrew", "services", "服务"]),
            // 效率与媒体
            (.translate, .productivity, "tr", "tr <原文>", ["tr", "fy", "translate", "翻译"]),
            (.redactClipboard, .productivity, nil, nil, ["redact", "sanitize", "脱敏", "打码"]),
            (.subjectCutout, .productivity, nil, nil, ["cutout", "rmbg", "抠图", "去背景"]),
            (.passwords, .productivity, nil, nil, ["1p", "1password", "密码"]),
            (.cloudMusic, .productivity, nil, nil, ["wyy", "yy", "网易云", "netease"]),
            (.bilibili, .productivity, nil, nil, ["bili", "bz", "b站", "哔哩哔哩"]),
            (.wallpaper, .productivity, nil, nil, Search.wallpaperAliases),
            (.uninstall, .productivity, nil, nil, ["uninstall", "卸载"]),
            (.switchApps, .productivity, nil, nil, ["switch", "切换应用"]),
            // 截图与系统
            (.resources, .captureSystem, nil, nil, Search.resourceAliases),
            (.screenshot, .captureSystem, nil, nil, ["capture", "screenshot", "截图"]),
            (.recording, .captureSystem, nil, nil, ["record", "录屏"]),
            (.screenAnnotate, .captureSystem, nil, nil, ["draw", "laser", "annotate", "画笔", "激光笔"]),
            (.keyDisplay, .captureSystem, nil, nil, ["keycast", "按键显示"]),
            (.ocr, .captureSystem, nil, nil, ["ocr", "框选ocr", "识字"]),
            (.document, .captureSystem, nil, nil, ["scan", "文档矫正", "扫描"]),
            (.imageTranslation, .captureSystem, nil, nil, ["截图翻译", "画框翻译"]),
            (.lockScreen, .captureSystem, nil, nil, ["lock", "锁屏"]),
            (.restartLumen, .captureSystem, nil, nil, ["restart", "relaunch", "重启"]),
            (.quitLumen, .captureSystem, nil, nil, ["quit", "exit", "退出"])
        ]
        let builtIns = primary.map { hit, category, trigger, placeholder, aliases in
            CommandDescriptor(
                hit: hit,
                category: category,
                defaultInlineTrigger: trigger,
                inlinePlaceholder: placeholder,
                builtInAliases: aliases,
                customHotKeyID: hotKeyIDByPath[hit.path]
            )
        }
        let windows = WindowCommand.allCases.map { cmd in
            CommandDescriptor(
                hit: cmd.hit,
                category: .window,
                defaultInlineTrigger: nil,
                inlinePlaceholder: nil,
                builtInAliases: [cmd.rawValue, cmd.title],
                customHotKeyID: nil
            )
        }
        return builtIns + windows
    }()

    private static let byPath: [String: CommandDescriptor] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.hit.path, $0) }
    )

    static func descriptor(for hit: Hit) -> CommandDescriptor? { byPath[hit.path] }
    static func descriptor(forPath path: String) -> CommandDescriptor? { byPath[path] }
}
