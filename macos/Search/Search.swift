import Foundation
import os

enum Scope: UInt8, CaseIterable {
    // SQLite and the Rust search API use the original values, independently of tab order.
    case all = 0, commands = 3, apps = 1, files = 2

    var title: String {
        switch self {
        case .all: "全部"
        case .commands: "命令"
        case .apps: "应用"
        case .files: "文件"
        }
    }

    var tabIndex: Int { Self.allCases.firstIndex(of: self)! }

    func next(backwards: Bool) -> Self {
        let tabs = Self.allCases
        return tabs[(tabIndex + (backwards ? tabs.count - 1 : 1)) % tabs.count]
    }
}

struct Hit: Decodable, Sendable, Equatable {
    enum Kind: String, Decodable { case app, folder, file, command }
    let title: String
    let path: String
    let kind: Kind
    var detectedInput: String?
    var url: URL { URL(fileURLWithPath: path, isDirectory: kind != .file) }

    static let uninstall = Hit(title: "卸载应用", path: "lumen:uninstall", kind: .command)
    static let translate = Hit(title: "翻译", path: "lumen:translate", kind: .command)
    static let screenshot = Hit(title: "截图", path: "lumen:screenshot", kind: .command)
    static let recording = Hit(title: "录屏", path: "lumen:recording", kind: .command)
    static let keyDisplay = Hit(title: "按键显示", path: "lumen:key-display", kind: .command)
    static let ocr = Hit(title: "框选 OCR", path: "lumen:ocr", kind: .command)
    static let document = Hit(title: "文档矫正", path: "lumen:document", kind: .command)
    static let lockScreen = Hit(title: "锁定屏幕", path: "lumen:lock-screen", kind: .command)
    static let restartLumen = Hit(title: "重启 Lumen", path: "lumen:restart", kind: .command)
    static let quitLumen = Hit(title: "退出 Lumen", path: "lumen:quit", kind: .command)
    static let imageTranslation = Hit(title: "画框翻译", path: "lumen:image-translation", kind: .command)
    static let calculation = Hit(title: "计算器", path: "lumen:calculation", kind: .command)
    static let brew = Hit(title: "管理 Homebrew 服务", path: "lumen:brew-services", kind: .command)
    static let processes = Hit(title: "进程与端口", path: "lumen:processes", kind: .command)
    static let resources = Hit(title: "资源监控", path: "lumen:resources", kind: .command)
    static let passwords = Hit(title: "搜索 1Password", path: "lumen:1password", kind: .command)
    static let google = Hit(title: "Google 搜索", path: "lumen:google", kind: .command)
    static let ipLookup = Hit(title: "IP 地域查询", path: "lumen:ip-lookup", kind: .command)
    static let tlsInspect = Hit(title: "HTTPS 证书速查", path: "lumen:tls", kind: .command)
    static let whoisLookup = Hit(title: "WHOIS 查询", path: "lumen:whois", kind: .command)
    static let yunshu = Hit(title: "切换云枢内网连接", path: "lumen:yunshu", kind: .command)
    static let screenAnnotate = Hit(title: "桌面画笔", path: "lumen:screen-annotate", kind: .command)
    static let redactClipboard = Hit(title: "剪贴板隐私脱敏", path: "lumen:redact", kind: .command)
    static let subjectCutout = Hit(title: "一键抠图", path: "lumen:cutout", kind: .command)
    static let cloudMusic = Hit(title: "网易云音乐", path: "lumen:cloud-music", kind: .command)
    static let bilibili = Hit(title: "B 站视频", path: "lumen:bilibili", kind: .command)
    static let wallpaper = Hit(title: "动态壁纸", path: "lumen:wallpaper", kind: .command)
    static let switchApps = Hit(title: "切换应用", path: "lumen:switch-apps", kind: .command)
}

extension Hit.Kind {
    var title: String {
        switch self {
        case .app: "应用"
        case .folder: "文件夹"
        case .file: "文件"
        case .command: "命令"
        }
    }
}

enum Search {
    static let passwordAliases = ["1p", "1password", "密码", "密码库", "搜索1password", "mima", "password"]
    static let translationAliases = ["翻译", "fy", "fanyi", "tr", "translate"]
    static let ipInlineAliases = ["ip", "ip查询", "ip地域", "ip归属", "iplookup", "ipinfo"]
    static let ipLookupAliases = ipInlineAliases + ["ip地域查询", "ip地址", "本机ip", "公网ip", "出口ip", "内网ip", "myip"]
    static let tlsInlineAliases = ["tls", "ssl", "证书", "证书查询", "cert"]
    static let tlsAliases = tlsInlineAliases + ["https证书", "https证书速查", "ssl证书", "tls证书", "证书速查", "zhengshu", "domain"]
    static let whoisInlineAliases = ["whois", "域名查询", "域名whois"]
    static let whoisAliases = whoisInlineAliases + ["whois查询", "域名信息", "域名注册", "yuming", "domain"]
    static let yunshuAliases = ["ys", "yunshu", "云枢", "内网", "内网连接", "neiwang"]
    static let wallpaperAliases = ["壁纸", "bzhi", "bizhi", "dongtaibizhi", "wp", "wallpaper", "创意工坊", "wallpaper engine"]
    static let screenAnnotateAliases = ["桌面画笔", "屏幕画笔", "动态画笔", "激光笔", "画笔", "屏幕标注", "演示画笔", "annotate", "draw", "whiteboard", "laser", "huabi"]
    static let redactAliases = ["剪贴板隐私脱敏", "隐私脱敏", "剪贴板脱敏", "一键脱敏", "脱敏", "打码", "redact", "sanitize", "mask", "tuomin", "yinsituomin"]
    static let cutoutAliases = ["一键抠图", "抠图", "去背景", "移除背景", "透明背景", "主体提取", "cutout", "removebg", "rmbg", "koutu", "qubeijing"]
    private static let cloudMusicAliases = [Hit.cloudMusic.title, "网易云", "yy", "wyy", "wyyy", "wangyiyun", "wangyiyunyinyue",
                                            "netease", "neteasecloudmusic", "cloudmusic"]
    private static let bilibiliAliases = ["b站视频", "b站", "bz", "bzhan", "bl", "bili", "bilibili", "哔哩哔哩"]
    static let switchAliases = ["切换应用", "应用切换", "切换窗口", "switchapps", "switchwindows", "qiehuanyingyong"]
    static let captureAliases = ["截图", "截屏", "jietu", "jieping", "screenshot", "capture"]
    static let recordingAliases = ["录屏", "屏幕录制", "录制屏幕", "luping", "record", "screenrecording"]
    static let keyDisplayAliases = [Hit.keyDisplay.title, "显示按键", "键盘显示", "keycast", "anjianxianshi"]
    static let ocrAliases = ["ocr", "框选ocr", "屏幕取词", "文字识别", "识别文字", "提取文字", "截图识字"]
    static let documentAliases = [Hit.document.title, "文档校正", "透视矫正", "透视校正", "文档扫描", "扫描文档",
                                  "扫描", "scan", "docscan", "documentscan", "saomiao", "wendangjiaozheng"]
    static let lockScreenAliases = ["锁屏", "锁定屏幕", "锁定mac", "suoping", "lock", "lockscreen"]
    static let restartLumenAliases = ["重启lumen", "重新启动lumen", "重启", "重新启动", "chongqi", "restart", "restartlumen", "relaunch", "relaunchlumen"]
    static let quitLumenAliases = ["退出lumen", "关闭lumen", "退出", "tuichu", "quit", "quitlumen", "exit", "exitlumen"]
    static let imageTranslationAliases = ["画框翻译", "截图翻译", "图片翻译", "huakuangfanyi", "imagetranslation"]
    static let uninstallAliases = ["卸载应用", "卸载app", "卸载软件", "uninstallapplications", "xiezai"]
    private static let processAliases = [Hit.processes.title, "进程", "进程管理", "ps", "process", "processes", "kill", "jincheng"]
    static let portAliases = ["端口", "端口号", "port", "ports", "duankou"]
    static let resourceAliases = ["监控", "资源监视器", "性能监控", "进程监控", "ziyuanjiankong",
                                  "zyjk", "monitor", "resources", "cpu", "gpu", "内存", "功耗", "网络流量"]

    private static let commandOptionsLock = OSAllocatedUnfairLock(initialState: [String: CommandOption]())

    static func updateCommandOptions(_ options: [String: CommandOption]) {
        commandOptionsLock.withLock { $0 = options }
    }

    static func commandOptionsSnapshot() -> [String: CommandOption] {
        commandOptionsLock.withLock { $0 }
    }

    static func commandOption(for hit: Hit) -> CommandOption {
        commandOptionsLock.withLock { $0[hit.path] ?? .default }
    }

    // Inspect only the command before a potentially large pasted document.
    private static let commandLimit = 24
    static func commandWord(in text: Substring) -> Substring? {
        let word = text.prefix(commandLimit + 1).prefix { !$0.isWhitespace }
        return word.utf8.count <= commandLimit ? word : nil
    }

    private static let inlineBarHits: [Hit] = [.google, .ipLookup, .tlsInspect, .whoisLookup, .translate]

    private static func defaultInlineAliasList(for hit: Hit) -> [String] {
        if hit == .google { return ["gs"] }
        if hit == .ipLookup { return ipInlineAliases }
        if hit == .tlsInspect { return tlsInlineAliases }
        if hit == .whoisLookup { return whoisInlineAliases }
        if hit == .translate { return translationAliases }
        if hit == .processes { return processAliases + portAliases }
        if let tool = hit.developerTool { return tool.aliases }
        return []
    }

    /// Returns the currently active inline triggers for a command, used consistently by
    /// both runtime inline matching and settings conflict detection.
    static func activeInlineTriggers(for hit: Hit, option opt: CommandOption) -> Set<String> {
        guard opt.enabled && opt.inlineEnabled,
              let descriptor = CommandCatalog.descriptor(for: hit),
              let primary = descriptor.defaultInlineTrigger else { return [] }
        // A custom inline trigger replaces the built-in triggers for this command.
        if !opt.inlineTrigger.isEmpty {
            return [opt.inlineTrigger]
        }
        var triggers: Set<String> = [primary]
        if opt.aliasesCustomized {
            let kept = Set(opt.aliases.map { $0.lowercased() })
            for alias in defaultInlineAliasList(for: hit) {
                let lower = alias.lowercased()
                if kept.contains(lower) {
                    triggers.insert(lower)
                }
            }
        } else {
            for alias in defaultInlineAliasList(for: hit) {
                triggers.insert(alias.lowercased())
            }
        }
        return triggers
    }

    static func inlineHit(for command: String, options: [String: CommandOption] = commandOptionsSnapshot()) -> Hit? {
        guard command.utf8.count <= commandLimit else { return nil }
        let key = command.lowercased()
        for candidate in inlineBarHits {
            let opt = options[candidate.path] ?? .default
            if activeInlineTriggers(for: candidate, option: opt).contains(key) {
                return candidate
            }
        }
        return nil
    }

    // Every alias, including "kill", only supplies a filter to the process browser.
    static func processQuery(_ text: String) -> String? {
        let opt = commandOption(for: .processes)
        guard opt.enabled else { return nil }
        guard let word = commandWord(in: text.drop(while: \.isWhitespace)) else { return nil }
        let command = word.lowercased()
        let query = text[word.endIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
        let activeInline = activeInlineTriggers(for: .processes, option: opt)
        if !query.isEmpty {
            guard activeInline.contains(command) else { return nil }
            let port = portAliases.contains(command)
            guard query.utf8.allSatisfy({ (48...57).contains($0) }) else { return query }
            return (port ? ":" : "pid:") + query
        }
        let matchedTitle = Hit.processes.title.lowercased() == command
        let matchedCustomTrigger = opt.inlineEnabled && !opt.inlineTrigger.isEmpty && opt.inlineTrigger == command
        if opt.aliasesCustomized {
            let matchedAlias = opt.aliases.contains { $0.lowercased() == command }
            guard matchedTitle || matchedAlias || matchedCustomTrigger else { return nil }
            return ""
        }
        let matchedBuiltIn = portAliases.contains(command) || processAliases.contains(command)
        guard matchedBuiltIn || matchedTitle || matchedCustomTrigger else { return nil }
        return ""
    }

    private struct Candidate {
        let raw: String
        let compact: String
        let lenPenalty: Int
        let words: [String]
        let initials: String
        let compactChars: [Character]
        let rawChars: [Character]
        let startPositions: [Int]

        init(_ raw: String) {
            self.raw = raw
            let compact = raw.filter { !$0.isWhitespace }
            self.compact = compact
            lenPenalty = min(compact.count, 40)
            if raw.contains(" ") {
                let parts = raw.split(separator: " ")
                words = parts.map(String.init)
                initials = parts.count >= 2 ? String(parts.compactMap(\.first)) : ""
            } else {
                words = []
                initials = ""
            }
            compactChars = Array(compact)
            let chars = Array(raw)
            rawChars = chars
            var starts = [0]
            if chars.count > 1 {
                for i in 1..<chars.count where chars[i - 1] == " " && chars[i] != " " {
                    starts.append(i)
                }
            }
            startPositions = starts
        }
    }

    private struct TermQuery {
        let term: String
        let count: Int
        let hasCJK: Bool
        let chars: [Character]

        init(_ term: String) {
            self.term = term
            let chars = Array(term)
            self.chars = chars
            count = chars.count
            hasCJK = Search.containsCJK(term)
        }
    }

    private struct CommandEntry {
        let hit: Hit
        let titleCompact: String
        let candidates: [Candidate]
    }

    private static let commands: [CommandEntry] = {
        let entries: [(Hit, [String])] = [
            (.screenshot, captureAliases + ["screen shot"]),
            (.recording, recordingAliases + ["screen recording"]),
            (.keyDisplay, keyDisplayAliases + ["key cast"]),
            (.translate, translationAliases),
            (.ocr, ocrAliases),
            (.document, documentAliases + ["document scan"]),
            (.imageTranslation, imageTranslationAliases + ["image translation"]),
            (.google, ["gs", "google", "google 搜索", "google search"]),
            (.ipLookup, ipLookupAliases + ["ip lookup"]),
            (.tlsInspect, tlsAliases + ["https cert", "ssl cert"]),
            (.whoisLookup, whoisAliases),
            (.yunshu, yunshuAliases),
            (.screenAnnotate, screenAnnotateAliases),
            (.redactClipboard, redactAliases + ["privacy redact"]),
            (.subjectCutout, cutoutAliases + ["remove bg", "subject cutout"]),
            (.switchApps, switchAliases + ["switch apps", "switch windows"]),
            (.cloudMusic, cloudMusicAliases + ["cloud music", "netease cloud music"]),
            (.bilibili, bilibiliAliases),
            (.wallpaper, wallpaperAliases),
            (.brew, ["brew", "homebrew", "services", "service", "fuwu", "服务", "管理服务",
                     "brew服务", "homebrew服务", "管理homebrew服务", "brew services",
                     "homebrew services", "manage services"]),
            (.processes, processAliases + portAliases),
            (.resources, resourceAliases),
            (.uninstall, uninstallAliases + ["uninstall app", "uninstall applications"]),
            (.passwords, passwordAliases),
            (.lockScreen, lockScreenAliases + ["lock screen"]),
            (.restartLumen, restartLumenAliases + ["restart lumen", "relaunch lumen"]),
            (.quitLumen, quitLumenAliases + ["quit lumen", "exit lumen"])
        ] + DeveloperTool.allCases.map { ($0.hit, $0.aliases) }
        return entries.map { hit, aliases in
            let titleLower = hit.title.lowercased()
            let titleCompact = commandTerm(hit.title)
            var seen = Set<String>()
            var candidates: [Candidate] = []
            for raw in [titleLower] + aliases.map({ $0.lowercased() }) {
                if seen.insert(raw).inserted { candidates.append(Candidate(raw)) }
            }
            return CommandEntry(hit: hit, titleCompact: titleCompact, candidates: candidates)
        }
    }()
    private static let windowEntries: [CommandEntry] = WindowCommand.allCases.map { cmd in
        let titleCompact = commandTerm(cmd.title)
        var seen = Set<String>()
        var candidates: [Candidate] = []
        for raw in [cmd.title.lowercased(), cmd.rawValue.lowercased()] + cmd.searchAliases {
            if seen.insert(raw).inserted { candidates.append(Candidate(raw)) }
        }
        return CommandEntry(hit: cmd.hit, titleCompact: titleCompact, candidates: candidates)
    }
    private static let windowGroupCandidates: [Candidate] = WindowCommand.groupAliases.map(Candidate.init)
    private static let allCommands = commands.map(\.hit) + WindowCommand.allCases.map(\.hit)

    private static func commandTerm(_ text: String) -> String {
        String(text.lazy.filter { !$0.isWhitespace }.prefix(commandLimit + 1)).lowercased()
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x3000...0x30FF).contains(v)
        }
    }

    static func commandMatchScore(candidate raw: String, titleCompact: String, term: String,
                                  isTitle: Bool, allowFuzzy: Bool) -> Int? {
        commandMatchScore(candidate: Candidate(raw), titleCompact: titleCompact, query: TermQuery(term),
                          isTitle: isTitle, allowFuzzy: allowFuzzy)
    }

    private static func commandMatchScore(candidate: Candidate, titleCompact: String, query: TermQuery,
                                          isTitle: Bool, allowFuzzy: Bool) -> Int? {
        let compact = candidate.compact
        let term = query.term
        guard !compact.isEmpty, !term.isEmpty else { return nil }
        let lenPenalty = candidate.lenPenalty
        if compact == term {
            return 1000 + (compact == titleCompact ? 20 : 0)
        }
        if compact.hasPrefix(term) {
            return 860 - lenPenalty
        }
        let hasCJK = query.hasCJK
        if !candidate.words.isEmpty {
            for (idx, word) in candidate.words.enumerated() where word.hasPrefix(term) {
                return 780 - min(idx * 12, 60) - lenPenalty
            }
            if !hasCJK && query.count >= 2 && !candidate.initials.isEmpty && candidate.initials.hasPrefix(term) {
                return 720 + (candidate.initials == term ? 30 : 0) - lenPenalty
            }
        }
        if (hasCJK || query.count >= 2 || isTitle), let range = compact.range(of: term) {
            let offset = compact.distance(from: compact.startIndex, to: range.lowerBound)
            if hasCJK {
                return 700 - min(offset * 8, 120) - lenPenalty
            }
            if query.count >= 3 {
                return 640 - min(offset * 12, 120) - lenPenalty
            }
            let shortWordBonus = candidate.compactChars.count <= 4 ? 60 : 0
            return 540 - min(offset * 16, 160) - lenPenalty + shortWordBonus
        }
        guard allowFuzzy else { return nil }
        let qChars = query.chars
        guard qChars.count >= 2 else { return nil }

        if hasCJK {
            let cChars = candidate.compactChars
            var ci = 0
            var firstMatch = -1
            var prevMatch = -1
            var gaps = 0
            var consecutive = 0
            for q in qChars {
                var found = -1
                while ci < cChars.count {
                    if cChars[ci] == q { found = ci; ci += 1; break }
                    ci += 1
                }
                guard found >= 0 else { return nil }
                if firstMatch < 0 { firstMatch = found }
                else {
                    let gap = found - prevMatch - 1
                    if gap == 0 { consecutive += 1 }
                    else { gaps += gap }
                }
                prevMatch = found
            }
            guard gaps <= max(5, qChars.count * 3) else { return nil }
            let score = 580 + consecutive * 15 - gaps * 12 - min(firstMatch * 6, 36) - lenPenalty
            return score >= 380 ? score : nil
        }

        // Direct letter-by-letter ordered subsequence matching (2+ ASCII letters), anchored at string/word start.
        let cChars = candidate.rawChars
        var best: Int?
        let maxGaps = max(4, qChars.count * 2)
        for start in candidate.startPositions where cChars[start] == qChars[0] {
            var ci = start + 1
            var prev = start
            var gaps = 0
            var boundaryHits = 1
            var consecutive = 0
            var ok = true
            for qi in 1..<qChars.count {
                let target = qChars[qi]
                var chosen = -1
                var scan = ci
                while scan < cChars.count {
                    if cChars[scan] == target {
                        if chosen < 0 { chosen = scan }
                        if scan > 0 && cChars[scan - 1] == " " {
                            var boundaryGap = 0
                            if scan > prev + 1 {
                                for k in (prev + 1)..<scan where cChars[k] != " " { boundaryGap += 1 }
                            }
                            if gaps + boundaryGap <= maxGaps {
                                chosen = scan
                            }
                            break
                        }
                    }
                    scan += 1
                }
                guard chosen >= 0 else { ok = false; break }
                var nonSpaceBetween = 0
                if chosen > prev + 1 {
                    for k in (prev + 1)..<chosen where cChars[k] != " " { nonSpaceBetween += 1 }
                }
                if nonSpaceBetween == 0 { consecutive += 1 }
                else { gaps += nonSpaceBetween }
                if chosen > 0 && cChars[chosen - 1] == " " { boundaryHits += 1 }
                prev = chosen
                ci = chosen + 1
            }
            guard ok, gaps <= maxGaps else { continue }
            let startBonus = start == 0 ? 30 : 0
            let score = 540 + startBonus + boundaryHits * 18 + consecutive * 10 - gaps * 18 - lenPenalty
            if score >= 360 {
                best = best.map { max($0, score) } ?? score
            }
        }
        return best
    }

    private static func bestScore(for entry: CommandEntry, extraCandidates: [String],
                                  onlyTitleFromBuiltIn: Bool, query: TermQuery, allowFuzzy: Bool) -> Int? {
        var best: Int?
        for extra in extraCandidates {
            if let score = commandMatchScore(candidate: Candidate(extra), titleCompact: entry.titleCompact,
                                             query: query, isTitle: false, allowFuzzy: allowFuzzy) {
                best = best.map { max($0, score + 10) } ?? (score + 10)
            }
        }
        for (idx, candidate) in entry.candidates.enumerated() {
            if idx > 0 && onlyTitleFromBuiltIn { break }
            if let score = commandMatchScore(candidate: candidate, titleCompact: entry.titleCompact,
                                             query: query, isTitle: idx == 0, allowFuzzy: allowFuzzy) {
                best = best.map { max($0, score) } ?? score
            }
        }
        return best
    }

    private static func matchingCommands(for text: String, scope: Scope, limit: Int) -> [Hit] {
        guard limit > 0 else { return [] }
        let options = commandOptionsSnapshot()
        let term = commandTerm(text)
        if term.isEmpty {
            return scope == .commands ? allCommands.filter { options[$0.path]?.enabled ?? true } : []
        }
        let query = TermQuery(term)
        if scope == .commands || scope == .all {
            if let query = DeveloperTool.query(text) { return [query.tool.hit] }
            if processQuery(text) != nil { return [.processes] }
        } else {
            // In `.apps` scope, keep lightweight app-action commands only (no inline trigger hijacking).
            guard query.count >= 2 else { return [] }
            let appScopeHits: [Hit] = [.translate, .uninstall, .switchApps]
            for target in appScopeHits {
                guard let entry = commands.first(where: { $0.hit == target }) else { continue }
                let opt = options[target.path] ?? .default
                guard opt.enabled else { continue }
                var extras = opt.aliasesCustomized ? opt.aliases.map { $0.lowercased() } : []
                if opt.inlineEnabled && !opt.inlineTrigger.isEmpty { extras.append(opt.inlineTrigger) }
                if bestScore(for: entry, extraCandidates: extras, onlyTitleFromBuiltIn: opt.aliasesCustomized,
                             query: query, allowFuzzy: false) != nil {
                    return [target]
                }
            }
            return []
        }

        // Window-group keyword expands all 9 window commands on Chinese or 3+ letters ("win", "window").
        let allowWindowGroup = query.hasCJK || query.count >= 3
        let windowGroupScore = allowWindowGroup ? windowGroupCandidates.compactMap {
            commandMatchScore(candidate: $0, titleCompact: "窗口管理", query: query, isTitle: false, allowFuzzy: false)
        }.max() : nil

        var scored: [(hit: Hit, score: Int, order: Int)] = []
        var seen = Set<String>()
        var order = 0

        let inline = inlineHit(for: text, options: options)
        for entry in commands {
            let opt = options[entry.hit.path] ?? .default
            guard opt.enabled else { order += 1; continue }
            var extras = opt.aliasesCustomized ? opt.aliases.map { $0.lowercased() } : []
            if opt.inlineEnabled && !opt.inlineTrigger.isEmpty { extras.append(opt.inlineTrigger) }
            var score = bestScore(for: entry, extraCandidates: extras, onlyTitleFromBuiltIn: opt.aliasesCustomized,
                                  query: query, allowFuzzy: true)
            if entry.hit == .brew && !opt.aliasesCustomized && BrewFlow.matches(term) {
                score = max(score ?? 0, 900)
            }
            if inline == entry.hit,
               (!opt.aliasesCustomized || !opt.inlineTrigger.isEmpty || opt.aliases.contains { $0.lowercased() == term }) {
                score = max(score ?? 0, 1020)
            }
            if let score, seen.insert(entry.hit.path).inserted {
                scored.append((entry.hit, score, order))
            }
            order += 1
        }

        for entry in windowEntries {
            let opt = options[entry.hit.path] ?? .default
            guard opt.enabled else { order += 1; continue }
            let extras = opt.aliasesCustomized ? opt.aliases.map { $0.lowercased() } : []
            let direct = bestScore(for: entry, extraCandidates: extras, onlyTitleFromBuiltIn: opt.aliasesCustomized,
                                   query: query, allowFuzzy: true)
            let score = [direct, windowGroupScore].compactMap { $0 }.max()
            if let score, seen.insert(entry.hit.path).inserted {
                scored.append((entry.hit, score, order))
            }
            order += 1
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.order < rhs.order
        }
        return Array(scored.prefix(limit).map(\.hit))
    }

    static func googleURL(_ input: String) -> URL? {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return URL(string: "https://www.google.com/search?q=\(encoded)")
    }

    struct Catalog: Encodable, Equatable {
        var apps: [AppEntry]
        let usage: [String: Int]
        let favorites: [String]
    }

    static func start(_ folders: IndexFolders, in store: Store, rebuild: Bool = false) throws {
        let json = String(decoding: try JSONEncoder().encode(folders), as: UTF8.self)
        guard lumen_start(json, store.directory, rebuild) else {
            LumenLog.index.error("Index request rejected")
            throw LumenError("无法建立文件索引，请检查目录和排除规则。")
        }
    }

    static func update(_ catalog: Catalog, options: [String: AppSearchOptions] = [:]) throws {
        var catalog = catalog
        if !options.isEmpty {
            catalog.apps = catalog.apps.compactMap { app in
                guard let option = options[app.path] else { return app }
                guard option.searchable else { return nil }
                return AppEntry(path: app.path, title: app.title, aliases: app.aliases + option.aliases)
            }
        }
        let json = String(decoding: try JSONEncoder().encode(catalog), as: UTF8.self)
        guard lumen_catalog(json) else { throw LumenError("无法加载应用列表") }
    }

    static func query(_ text: String, scope: Scope, limit: Int, ticket: UInt64) throws -> [Hit] {
        guard !text.utf8.contains(0) else { return [] }
        var detected = scope == .all || scope == .commands ? DeveloperTool.detect(text) : nil
        // Prefer an explicit command match over passive Base64 auto-detection (e.g. "Scan", "Kill").
        if detected?.developerTool == .base64, text.utf8.count <= 64,
           !matchingCommands(for: text, scope: .commands, limit: 1).isEmpty {
            detected = nil
        }
        if let detected, scope == .commands || text.utf8.count > 4096 {
            return limit > 0 ? [detected] : []
        }
        if scope == .commands { return matchingCommands(for: text, scope: .commands, limit: limit) }
        let term = text.hasPrefix("~/") ? (text as NSString).expandingTildeInPath : text
        var rows = [Hit]()
        if let detected, limit > 0 {
            rows.append(detected)
        } else if !text.isEmpty, scope != .files, limit > 0 {
            rows += matchingCommands(for: text, scope: scope, limit: limit)
        }
        guard limit > rows.count, let ptr = lumen_search(term, scope.rawValue, UInt(limit - rows.count), ticket) else { return rows }
        defer { lumen_free(ptr) }
        rows += try JSONDecoder().decode([Hit].self, from: Data(bytes: ptr, count: strlen(ptr)))
        return rows
    }
}
