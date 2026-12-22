import Foundation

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

    func next(backwards: Bool) -> Self {
        let tabs = Self.allCases
        let index = tabs.firstIndex(of: self)!
        return tabs[(index + (backwards ? tabs.count - 1 : 1)) % tabs.count]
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
    static let imageTranslation = Hit(title: "画框翻译", path: "lumen:image-translation", kind: .command)
    static let calculation = Hit(title: "计算器", path: "lumen:calculation", kind: .command)
    static let brew = Hit(title: "管理 Homebrew 服务", path: "lumen:brew-services", kind: .command)
    static let processes = Hit(title: "进程与端口", path: "lumen:processes", kind: .command)
    static let passwords = Hit(title: "搜索 1Password", path: "lumen:1password", kind: .command)
    static let google = Hit(title: "Google 搜索", path: "lumen:google", kind: .command)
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
    static let switchAliases = ["切换应用", "应用切换", "切换窗口", "switchapps", "switchwindows", "qiehuanyingyong"]
    static let captureAliases = ["截图", "截屏", "jietu", "jieping", "screenshot", "capture"]
    static let recordingAliases = ["录屏", "屏幕录制", "录制屏幕", "luping", "record", "screenrecording"]
    static let keyDisplayAliases = [Hit.keyDisplay.title, "显示按键", "键盘显示", "keycast", "anjianxianshi"]
    static let ocrAliases = ["ocr", "框选ocr", "屏幕取词", "文字识别", "识别文字", "提取文字", "截图识字"]
    static let documentAliases = [Hit.document.title, "文档校正", "透视矫正", "透视校正", "文档扫描", "扫描文档",
                                  "扫描", "scan", "docscan", "documentscan", "saomiao", "wendangjiaozheng"]
    static let lockScreenAliases = ["锁屏", "锁定屏幕", "锁定mac", "suoping", "lock", "lockscreen"]
    static let imageTranslationAliases = ["画框翻译", "截图翻译", "图片翻译"]
    static let uninstallAliases = ["卸载应用", "卸载app", "卸载软件", "uninstallapplications", "xiezai"]
    private static let processAliases = [Hit.processes.title, "进程", "进程管理", "ps", "process", "processes", "kill", "jincheng"]
    static let portAliases = ["端口", "端口号", "port", "ports", "duankou"]

    // Every alias, including "kill", only supplies a filter to the process browser.
    static func processQuery(_ text: String) -> String? {
        let parts = text.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let command = parts.first?.lowercased() else { return nil }
        let port = portAliases.contains(command)
        guard port || processAliases.contains(command) else { return nil }
        guard parts.count == 2 else { return "" }
        let query = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.allSatisfy({ (48...57).contains($0) }) else { return query }
        return (port ? ":" : "pid:") + query
    }

    private static let commands: [(Hit, [String])] = [
        (.screenshot, captureAliases), (.recording, recordingAliases), (.keyDisplay, keyDisplayAliases),
        (.translate, translationAliases),
        (.ocr, ocrAliases), (.document, documentAliases),
        (.imageTranslation, imageTranslationAliases + ["huakuangfanyi", "imagetranslation"]),
        (.google, ["gs", "google"]), (.switchApps, switchAliases),
        (.brew, ["brew", "homebrew", "services", "fuwu"]), (.processes, processAliases + portAliases),
        (.uninstall, uninstallAliases),
        (.passwords, passwordAliases), (.lockScreen, lockScreenAliases)
    ] + DeveloperTool.allCases.map { ($0.hit, $0.aliases) }

    private static func commandResults(_ text: String, limit: Int) -> [Hit] {
        let term = text.lowercased().filter { !$0.isWhitespace }
        if term.isEmpty { return commands.map(\.0) + WindowCommand.allCases.map(\.hit) }
        if let query = DeveloperTool.query(text) { return limit > 0 ? [query.tool.hit] : [] }
        if processQuery(text) != nil { return limit > 0 ? [.processes] : [] }
        var results = commands.compactMap { hit, aliases -> Hit? in
            if hit.title.lowercased().filter({ !$0.isWhitespace }).contains(term)
                || aliases.contains(where: { $0.hasPrefix(term) })
                || (hit == .brew && BrewFlow.matches(term)) { return hit }
            return nil
        }
        results += WindowCommand.matching(term).map(\.hit)
        return Array(results.prefix(limit))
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
        guard lumen_start(json, store.directory, rebuild) else { throw LumenError("无法建立文件索引，请检查目录和排除规则。") }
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
        var detected = scope == .all || scope == .commands ? DeveloperTool.detect(text) : nil
        // "Scan" and "SCAN" also decode as Base64. Prefer an explicit document command.
        if detected != nil, text.utf8.count <= 64, documentAliases.contains(text.lowercased().filter { !$0.isWhitespace }) {
            detected = nil
        }
        if let detected, scope == .commands || text.utf8.count > 4096 {
            return limit > 0 ? [detected] : []
        }
        if scope == .commands { return commandResults(text, limit: limit) }
        let term = text.hasPrefix("~/") ? (text as NSString).expandingTildeInPath : text
        var rows = [Hit]()
        if let detected, limit > 0 { rows.append(detected) }
        guard limit > rows.count, let ptr = lumen_search(term, scope.rawValue, UInt(limit - rows.count), ticket) else { return rows }
        defer { lumen_free(ptr) }
        return try rows + JSONDecoder().decode([Hit].self, from: Data(bytes: ptr, count: strlen(ptr)))
    }
}
