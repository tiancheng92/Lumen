import CryptoKit
import Foundation
import Security
import SQLite3

struct LumenError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct IndexFolders: Encodable, Equatable {
    var roots: [String]
    var excluded: [String]
    var patterns: [String] = []

    static func parsePatterns(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split { $0.isNewline || $0 == "," || $0 == "，" }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

final class Store {
    private static let defaultRetentionDays = 30
    private var db: OpaquePointer?
    private let path: String
    var directory: String { (path as NSString).deletingLastPathComponent }
    private let legacyKey: (String) throws -> SymmetricKey
    private var verifiedClipKey: SymmetricKey? {
        didSet {
            if verifiedClipKey != oldValue { reader = nil; searchReader = nil }
        }
    }
    private var reader: ClipReader?
    private(set) var searchReader: ClipReader?
    private(set) lazy var clipWriter = ClipWriter(path: path)

    init(directory: URL, legacyKey: @escaping (String) throws -> SymmetricKey = Store.keychainKey) throws {
        self.legacyKey = legacyKey
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        guard try files.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw LumenError("Lumen 数据目录无效。")
        }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let url = directory.appendingPathComponent("Lumen.sqlite3")
        if (try? files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw LumenError("Lumen 数据库不能是符号链接。")
        }
        // SQLite NOFOLLOW also rejects /var, which Foundation keeps as an alias for /private/var.
        guard let parent = realpath(directory.path, nil) else { throw LumenError("Lumen 数据目录无效。") }
        defer { free(parent) }
        path = String(cString: parent) + "/Lumen.sqlite3"
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else { throw error }
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        sqlite3_busy_timeout(db, 5000)
        try run("PRAGMA foreign_keys=ON")
        try run("PRAGMA journal_mode=WAL")
        try run("PRAGMA synchronous=NORMAL")
        try transaction { try initializeSchema() }
        var version: Int32 = 0
        try run("PRAGMA user_version") { version = sqlite3_column_int($0, 0) }
        if version == 0 {
            // Old “never” was also the default. Do not silently delete any history on upgrade.
            let days = Self.defaultRetentionDays
            let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
            if try get("clipboard_retention_days") == "0", (try? hasLegacyClips()) == false,
               let headers = try? loadHeaders(),
               !headers.contains(where: { !$0.pinned && $0.date <= cutoff }) {
                try set("clipboard_retention_days", String(days))
            }
            try run("PRAGMA user_version=1")
        }
    }

    private func initializeSchema() throws {
        try run("CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try run("CREATE TABLE IF NOT EXISTS app_shortcuts(path TEXT PRIMARY KEY NOT NULL, shortcut TEXT NOT NULL UNIQUE)")
        try run("""
            CREATE TABLE IF NOT EXISTS app_search(
                path TEXT PRIMARY KEY NOT NULL, aliases TEXT NOT NULL DEFAULT '',
                searchable INTEGER NOT NULL DEFAULT 1 CHECK(searchable IN (0, 1))
            )
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS command_settings(
                id TEXT PRIMARY KEY NOT NULL,
                aliases TEXT NOT NULL DEFAULT '',
                aliases_custom INTEGER NOT NULL DEFAULT 0 CHECK(aliases_custom IN (0, 1)),
                inline_trigger TEXT NOT NULL DEFAULT '',
                inline_enabled INTEGER NOT NULL DEFAULT 1 CHECK(inline_enabled IN (0, 1)),
                shortcut TEXT NOT NULL DEFAULT '',
                enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0, 1))
            )
            """)
        var hasAliasesCustomColumn = false
        try run("SELECT 1 FROM pragma_table_info('command_settings') WHERE name='aliases_custom'") { _ in hasAliasesCustomColumn = true }
        if !hasAliasesCustomColumn {
            try run("ALTER TABLE command_settings ADD COLUMN aliases_custom INTEGER NOT NULL DEFAULT 0 CHECK(aliases_custom IN (0, 1))")
            try run("UPDATE command_settings SET aliases_custom=1 WHERE aliases != ''")
        }
        try run("""
            CREATE TABLE IF NOT EXISTS usage(
                path TEXT PRIMARY KEY, opens INTEGER NOT NULL, last_open INTEGER NOT NULL
            )
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS favorites(
                id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE
            )
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS local_keys(
                account TEXT PRIMARY KEY NOT NULL, material BLOB NOT NULL CHECK(length(material)=32)
            )
            """)
        try run("CREATE TABLE IF NOT EXISTS clipboard(id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL)")
        var hasLocalColumn = false
        try run("SELECT 1 FROM pragma_table_info('clipboard') WHERE name='local'") { _ in hasLocalColumn = true }
        if !hasLocalColumn {
            try run("ALTER TABLE clipboard ADD COLUMN local INTEGER NOT NULL DEFAULT 0")
        }
        try run("CREATE INDEX IF NOT EXISTS clipboard_local ON clipboard(local, id)")
        for table in ["clipboard_index", "clipboard_summary", "clipboard_search"] {
            try run("""
                CREATE TABLE IF NOT EXISTS \(table)(
                    id TEXT PRIMARY KEY NOT NULL REFERENCES clipboard(id) ON DELETE CASCADE,
                    payload BLOB NOT NULL
                )
                """)
        }
        // Masks follow clipboard_search rowids, including changes from other connections.
        try run("CREATE TABLE IF NOT EXISTS clipboard_search_revision(id INTEGER PRIMARY KEY CHECK(id=1), revision INTEGER NOT NULL, mutations INTEGER NOT NULL DEFAULT 0)")
        var hasMutationsColumn = false
        try run("SELECT 1 FROM pragma_table_info('clipboard_search_revision') WHERE name='mutations'") { _ in hasMutationsColumn = true }
        if !hasMutationsColumn {
            try run("ALTER TABLE clipboard_search_revision ADD COLUMN mutations INTEGER NOT NULL DEFAULT 0")
            try run("DROP TRIGGER IF EXISTS clipboard_search_UPDATE")
            try run("DROP TRIGGER IF EXISTS clipboard_search_DELETE")
        }
        try run("INSERT OR IGNORE INTO clipboard_search_revision(id, revision, mutations) VALUES(1, 0, 0)")
        try run("""
            CREATE TRIGGER IF NOT EXISTS clipboard_search_INSERT AFTER INSERT ON clipboard_search
            BEGIN UPDATE clipboard_search_revision SET revision=revision+1; END
            """)
        for operation in ["UPDATE", "DELETE"] {
            try run("""
                CREATE TRIGGER IF NOT EXISTS clipboard_search_\(operation) AFTER \(operation) ON clipboard_search
                BEGIN UPDATE clipboard_search_revision SET revision=revision+1, mutations=mutations+1; END
                """)
        }
        let translationLanguages = "zh:en"
        var defaults = [
            "launch_at_login": "0",
            "attendance": try AttendanceSchedule().encoded,
            "attendance_calendar": "",
            "scope": "0",
            "pop_to_root_seconds": "90",
            "onepassword_accounts": "",
            "app_switcher_enabled": "1",
            "app_switcher_style": SwitcherStyle.ring.rawValue,
            "panel_appearance": PanelAppearance.standard.rawValue,
            "widget_layout": try WidgetLayout().encoded,
            "wallpapers": try WallpaperSettings().encoded,
            "wallpaper_export": try WallpaperExportSettings().encoded,
            "wallpaper_lock_enabled": "0",
            "wallpaper_lock_recovery": "",
            "wallpaper_playback": try WallpaperPlaybackSettings().encoded,
            "window_gap": "0",
            "screen_gap": "0",
            "window_cycle": WindowCycle.sizes.rawValue,
            "weather_cache": "",
            "exchange_rate_cache": "",
            "codex_usage_cache": "",
            "result_limit": "40",
            "application_roots": "/Applications\n/System/Applications\n~/Applications\n/System/Library/CoreServices/Finder.app",
            "file_roots": "~\n/Applications",
            "file_exclusions": "",
            "file_exclusion_patterns": "",
            "clipboard_enabled": "0",
            "clipboard_style": "list",
            "recording_system_audio": "0",
            "recording_microphone": "0",
            "recording_show_keys": "0",
            "desktop_show_keys": "0",
            "capture_color": "0",
            "capture_width": "3",
            "clipboard_retention_days": String(Self.defaultRetentionDays),
            "clipboard_max_count": "0",
            "clipboard_max_mib": "0",
            "translation_languages": translationLanguages,
            "music_web_session": "",
            "bilibili_session": "",
            "steam_session": "",
            "steam_workshop_home": "",
            "music_lyrics_enabled": "1",
            "music_lyrics_translation": "1",
            "music_lyrics_position": "",
            "music_play_mode": "sequential",
            "music_audio_quality": "highest",
            "model_url": "https://api.openai.com/v1",
            "model_name": "",
            "model_key": "",
            "model_source_ids": "",
            "model_source_name": "",
            "model_models": "",
            "translation_model_source": ModelSource.original,
            "translation_model_name": "",
            "assistant_model_source": "",
            "assistant_enabled": "0",
            "assistant_model_url": AssistantConfig().modelURL,
            "assistant_model_name": "",
            "assistant_model_key": "",
            "assistant_reasoning_effort": "none",
            "assistant_voice_enabled": "1",
            "assistant_speech_locale": "zh_CN",
            "assistant_confirm_policy": "balanced",
            "assistant_max_steps": "8",
            "assistant_custom_vocab": ""
        ]
        for action in LauncherKey.allCases { defaults[action.setting] = action.fallback.rawValue }
        defaults[LauncherKey.assistant.setting] = ""
        for command in WindowCommand.allCases { defaults[command.setting] = command.defaultShortcut?.rawValue ?? "" }
        try run("SELECT key FROM settings") { row in
            defaults.removeValue(forKey: String(cString: sqlite3_column_text(row, 0)))
        }
        for (key, value) in defaults {
            try run("INSERT INTO settings VALUES(?, ?)", [key, value])
        }
        // 0.9.7 stored an empty pair until the user chose two languages.
        try run("UPDATE settings SET value=? WHERE key='translation_languages' AND value=''", [translationLanguages])
        // Remove retired Open Platform ncm-cli credentials/session keys if present.
        try run("DELETE FROM settings WHERE key IN ('music_app_id', 'music_credentials', 'music_session')")
        try run("DELETE FROM local_keys WHERE account='music'")
    }

    private init(clipboardAt path: String, readOnly: Bool, key: SymmetricKey? = nil) throws {
        self.path = path
        verifiedClipKey = key
        legacyKey = { _ in throw LumenError("后台任务不能访问钥匙串。") }
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { throw error }
        sqlite3_busy_timeout(db, 5000)
        if !readOnly {
            try run("PRAGMA foreign_keys=ON")
            try run("PRAGMA synchronous=NORMAL")
        }
    }

    deinit { sqlite3_close(db) }

    private var error: LumenError { LumenError(String(cString: sqlite3_errmsg(db))) }

    private func run(_ sql: String, _ args: [String] = [], blob: Data? = nil,
                     row: (OpaquePointer) throws -> Void = { _ in }) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in args.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(i+1), value, -1, transient) == SQLITE_OK else { throw error }
        }
        if let blob {
            let code = blob.withUnsafeBytes {
                sqlite3_bind_blob64(stmt, Int32(args.count + 1), $0.baseAddress, UInt64($0.count), transient)
            }
            guard code == SQLITE_OK else { throw error }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: try row(stmt)
            case SQLITE_DONE: return
            default: throw error
            }
        }
    }

    private func run(_ sql: String, intArgs: [Int64],
                     row: (OpaquePointer) throws -> Void = { _ in }) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in intArgs.enumerated() {
            guard sqlite3_bind_int64(stmt, Int32(i + 1), value) == SQLITE_OK else { throw error }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: try row(stmt)
            case SQLITE_DONE: return
            default: throw error
            }
        }
    }

    private func transaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            if sqlite3_get_autocommit(db) == 0 { try? run("ROLLBACK") }
            throw error
        }
    }

    func get(_ key: String) throws -> String {
        var value: String?
        try run("SELECT value FROM settings WHERE key=?", [key]) {
            value = String(cString: sqlite3_column_text($0, 0))
        }
        guard let value else { throw LumenError("缺少配置项 \(key)") }
        return value
    }

    func roots(_ key: String) throws -> [String] {
        let paths = try get(key).split(separator: "\n").map { (String($0) as NSString).expandingTildeInPath }
        guard (key != "application_roots" || !paths.isEmpty), paths.allSatisfy({ $0.hasPrefix("/") }) else {
            throw LumenError("请检查 \(key) 中的搜索目录")
        }
        return paths
    }

    func indexFolders() throws -> IndexFolders {
        try IndexFolders(roots: roots("file_roots"), excluded: roots("file_exclusions"),
                         patterns: IndexFolders.parsePatterns(get("file_exclusion_patterns")))
    }

    func save(_ folders: IndexFolders) throws {
        func encode(_ paths: [String]) throws -> String {
            guard paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\n") && !$0.contains("\0") }) else {
                throw LumenError("请选择路径中不含换行符的文件夹。")
            }
            return paths.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n")
        }
        let rules = folders.patterns.joined(separator: "\n")
        guard !rules.contains("\0"), IndexFolders.parsePatterns(rules) == folders.patterns else {
            throw LumenError("请用换行或逗号分隔排除规则。")
        }
        try transaction {
            try set("file_roots", encode(folders.roots))
            try set("file_exclusions", encode(folders.excluded))
            try set("file_exclusion_patterns", rules)
        }
    }

    func set(_ key: String, _ value: String) throws {
        guard !key.contains("\0"), !value.contains("\0") else { throw LumenError("设置包含无效字符。") }
        try run("UPDATE settings SET value=? WHERE key=?", [value, key])
        guard sqlite3_changes(db) == 1 else { throw LumenError("设置项 \(key) 不存在，未保存更改。") }
    }

    func saveWallpapers(_ playback: WallpaperPlaybackSettings, library: WallpaperSettings?) throws {
        let state = try playback.encoded
        guard var library else { return try set("wallpaper_playback", state) }
        library.displays = [:]
        let items = try library.encoded
        try transaction {
            try set("wallpapers", items)
            try set("wallpaper_playback", state)
        }
    }

    func appShortcuts() throws -> [String: AppShortcut] {
        var bindings: [String: AppShortcut] = [:]
        try run("SELECT path, shortcut FROM app_shortcuts") { row in
            let path = String(cString: sqlite3_column_text(row, 0))
            bindings[path] = AppShortcut(rawValue: String(cString: sqlite3_column_text(row, 1)))
        }
        return bindings
    }

    private func validateAppPath(_ path: String) throws {
        guard path.hasPrefix("/"), !path.contains("\0"), path.lowercased().hasSuffix(".app"),
              path != Bundle.main.bundlePath else { throw LumenError("请选择有效的应用。") }
    }

    func appSearchOptions() throws -> [String: AppSearchOptions] {
        var options: [String: AppSearchOptions] = [:]
        try run("SELECT path, aliases, searchable FROM app_search") { row in
            let path = String(cString: sqlite3_column_text(row, 0))
            options[path] = AppSearchOptions(aliases: String(cString: sqlite3_column_text(row, 1)),
                                             searchable: sqlite3_column_int(row, 2) != 0)
        }
        return options
    }

    func setAppSearchOptions(_ path: String, _ options: AppSearchOptions) throws {
        try validateAppPath(path)
        let aliases = options.aliases.joined(separator: "\n")
        guard !aliases.contains("\0") else { throw LumenError("别名中不能包含空字符。") }
        if options == AppSearchOptions() {
            try run("DELETE FROM app_search WHERE path=?", [path])
        } else {
            try run("""
                INSERT INTO app_search(path, aliases, searchable) VALUES(?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET aliases=excluded.aliases, searchable=excluded.searchable
                """, [path, aliases, options.searchable ? "1" : "0"])
        }
    }

    func commandOptions() throws -> [String: CommandOption] {
        var options: [String: CommandOption] = [:]
        try run("SELECT id, aliases, aliases_custom, inline_trigger, inline_enabled, shortcut, enabled FROM command_settings") { row in
            let id = String(cString: sqlite3_column_text(row, 0))
            let rawAliases = String(cString: sqlite3_column_text(row, 1))
            let aliasesCustom = sqlite3_column_int(row, 2) != 0
            let rawTrigger = String(cString: sqlite3_column_text(row, 3))
            let inlineEnabled = sqlite3_column_int(row, 4) != 0
            let rawShortcut = String(cString: sqlite3_column_text(row, 5))
            let enabled = sqlite3_column_int(row, 6) != 0
            let parsedAliases = CommandOption.parseAliases(rawAliases)
            let option = CommandOption(
                aliases: aliasesCustom ? parsedAliases : [],
                aliasesCustomized: aliasesCustom,
                inlineTrigger: rawTrigger,
                inlineEnabled: inlineEnabled,
                shortcut: rawShortcut.isEmpty ? nil : Shortcut(rawValue: rawShortcut),
                enabled: enabled
            )
            if !option.isDefault { options[id] = option }
        }
        return options
    }

    func setCommandOption(_ id: String, _ option: CommandOption) throws {
        guard id.hasPrefix("lumen:"), !id.contains("\0") else { throw LumenError("无效的命令标识。") }
        let aliases = (option.aliasesCustomized ? option.aliases : []).joined(separator: "\n")
        let trigger = try CommandOption.validateInlineTrigger(option.inlineTrigger)
        guard !aliases.contains("\0") else { throw LumenError("别名中不能包含空字符。") }
        let normalized = CommandOption(
            aliases: option.aliasesCustomized ? option.aliases : [],
            aliasesCustomized: option.aliasesCustomized,
            inlineTrigger: trigger,
            inlineEnabled: option.inlineEnabled,
            shortcut: option.shortcut,
            enabled: option.enabled
        )
        if normalized.isDefault {
            try run("DELETE FROM command_settings WHERE id=?", [id])
        } else {
            try run("""
                INSERT INTO command_settings(id, aliases, aliases_custom, inline_trigger, inline_enabled, shortcut, enabled)
                VALUES(?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    aliases=excluded.aliases,
                    aliases_custom=excluded.aliases_custom,
                    inline_trigger=excluded.inline_trigger,
                    inline_enabled=excluded.inline_enabled,
                    shortcut=excluded.shortcut,
                    enabled=excluded.enabled
                """, [
                    id, aliases, normalized.aliasesCustomized ? "1" : "0", trigger,
                    normalized.inlineEnabled ? "1" : "0",
                    normalized.shortcut?.rawValue ?? "",
                    normalized.enabled ? "1" : "0"
                ])
        }
    }

    func setAppShortcut(_ path: String, _ shortcut: AppShortcut?) throws {
        try validateAppPath(path)
        if let shortcut {
            try run("""
                INSERT INTO app_shortcuts(path, shortcut) VALUES(?, ?)
                ON CONFLICT(path) DO UPDATE SET shortcut=excluded.shortcut
                """, [path, shortcut.rawValue])
        } else {
            try run("DELETE FROM app_shortcuts WHERE path=?", [path])
        }
    }

    func favoritePaths() throws -> [String] {
        var paths: [String] = []
        try run("SELECT path FROM favorites ORDER BY id") {
            paths.append(String(cString: sqlite3_column_text($0, 0)))
        }
        return paths
    }

    func setFavorite(_ path: String, enabled: Bool) throws {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw LumenError("收藏路径必须是有效的绝对路径。") }
        if enabled {
            try run("INSERT INTO favorites(path) VALUES(?) ON CONFLICT(path) DO NOTHING", [path])
        } else {
            try run("DELETE FROM favorites WHERE path=?", [path])
        }
    }

    func record(_ path: String) throws {
        try run("""
            INSERT INTO usage VALUES(?, 1, unixepoch()) ON CONFLICT(path) DO UPDATE
            SET opens=opens+1, last_open=unixepoch()
            """, [path])
    }

    func usage() throws -> [String: Int] {
        var result: [String: Int] = [:]
        try run("""
            SELECT path, min(opens, 10)*4 + max(0, 60 - (unixepoch()-last_open)/3600)
            FROM usage ORDER BY last_open DESC LIMIT 256
            """) {
            result[String(cString: sqlite3_column_text($0, 0))] = Int(sqlite3_column_int($0, 1))
        }
        return result
    }

    // Only the two explicit migration actions may ask macOS for a legacy key.
    private static func keychainKey(_ account: String) throws -> SymmetricKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.lumen.launcher",
            kSecAttrAccount as String: account,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            throw LumenError("未能读取旧密钥（\(status)），原数据已保留，可重试。")
        }
        return SymmetricKey(data: data)
    }

    private func localKey(_ account: String) throws -> SymmetricKey? {
        var key: SymmetricKey?
        try run("SELECT material FROM local_keys WHERE account=?", [account]) { stmt in
            guard sqlite3_column_type(stmt, 0) == SQLITE_BLOB, sqlite3_column_bytes(stmt, 0) == 32,
                  let bytes = sqlite3_column_blob(stmt, 0) else { throw LumenError("本地密钥损坏，已保留原数据。") }
            key = SymmetricKey(data: Data(bytes: bytes, count: 32))
        }
        return key
    }

    // Called inside the transaction that writes the first encrypted value.
    private func writingKey(_ account: String) throws -> SymmetricKey {
        if let key = try localKey(account) { return key }
        let key = SymmetricKey(size: .bits256)
        try run("INSERT INTO local_keys(account, material) VALUES(?, ?)", [account],
                blob: key.withUnsafeBytes { Data($0) })
        return key
    }

    private func seal(_ data: Data, key: SymmetricKey, context: String) throws -> Data {
        let box = try AES.GCM.seal(data, using: key, authenticating: Data(context.utf8))
        guard let payload = box.combined else { throw LumenError("无法加密数据。") }
        return payload
    }

    private func open(_ data: some DataProtocol, key: SymmetricKey, context: some DataProtocol) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: data)
        return try AES.GCM.open(box, using: key, authenticating: context)
    }

    func hasLegacyClips() throws -> Bool {
        var found = false
        try run("SELECT 1 FROM clipboard WHERE local=0 LIMIT 1") { _ in found = true }
        return found
    }

    private var invalidClip: LumenError { LumenError("剪贴板记录无法读取或已损坏，已保留原数据。") }

    private func decrypt(_ row: OpaquePointer, key: SymmetricKey, context: String) throws -> Data {
        try decrypt(row, key: key, context: Data(context.utf8))
    }

    private func decrypt(_ row: OpaquePointer, key: SymmetricKey, context: some DataProtocol) throws -> Data {
        guard let bytes = sqlite3_column_blob(row, 1) else { throw invalidClip }
        // SQLite owns the sealed bytes until the next step. Only authenticated plaintext escapes.
        let data = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, 1)))
        guard let plain = try? open(data, key: key, context: context) else { throw invalidClip }
        return plain
    }

    private func original(_ id: String, key: SymmetricKey, legacy: Bool = false) throws -> Clip {
        var item: Clip?
        try run("SELECT id, payload FROM clipboard WHERE id=? AND local=?", [id, legacy ? "0" : "1"]) { row in
            let plain = try self.decrypt(row, key: key, context: id)
            item = try PropertyListDecoder().decode(Clip.self, from: plain)
        }
        guard let item, item.id.uuidString == id else { throw invalidClip }
        return item
    }

    func legacyClipboardKey() throws -> SymmetricKey { try legacyKey("clipboard") }

    func loadHeaders(migrate: Bool = false, migrationKey: SymmetricKey? = nil) throws -> [ClipHeader] {
        var key = try localKey("clipboard")
        if key == nil {
            try run("SELECT 1 FROM clipboard WHERE local=1 LIMIT 1") { _ in throw self.invalidClip }
        }
        var missing: [String] = []
        var legacy: [String] = []
        try run("""
            SELECT c.id FROM clipboard c WHERE c.local=1 AND
              (NOT EXISTS(SELECT 1 FROM clipboard_index WHERE id=c.id)
               OR NOT EXISTS(SELECT 1 FROM clipboard_summary WHERE id=c.id)
               OR NOT EXISTS(SELECT 1 FROM clipboard_search WHERE id=c.id))
            """) { missing.append(String(cString: sqlite3_column_text($0, 0))) }
        if !missing.isEmpty {
            guard let key else { throw invalidClip }
            // Older installs stored only a sealed Clip. Never materialize the whole archive.
            for id in missing {
                try autoreleasepool {
                    var clip = try original(id, key: key)
                    // After an index rebuild the original may predate a pin or OCR completion.
                    try run("SELECT id,payload FROM clipboard_index WHERE id=?", [id]) { row in
                        let data = try self.decrypt(row, key: key, context: "clipboard_index:" + id)
                        let header = try PropertyListDecoder().decode(ClipHeader.self, from: data)
                        guard header.id == clip.id else { throw self.invalidClip }
                        clip.pinned = header.pinned
                        clip.date = header.date
                    }
                    if let saved = try readSummary(clip.id, key: key) {
                        clip.pinned = saved.pinned
                        clip.date = saved.date
                        clip.extractedText = saved.extractedText
                    }
                    try transaction { try writeIndex(clip, header: ClipHeader(clip), key: key) }
                }
            }
        }
        var headers: [ClipHeader] = []
        let decoder = PropertyListDecoder()
        try run("""
            SELECT c.id, i.payload FROM clipboard c JOIN clipboard_index i ON c.id=i.id WHERE c.local=1
            """) { row in
            guard let key else { throw self.invalidClip }
            let id = String(cString: sqlite3_column_text(row, 0))
            let data = try self.decrypt(row, key: key, context: "clipboard_index:" + id)
            let header = try decoder.decode(ClipHeader.self, from: data)
            guard header.id.uuidString == id else { throw self.invalidClip }
            headers.append(header)
        }
        if migrate {
            try run("SELECT id FROM clipboard WHERE local=0") {
                legacy.append(String(cString: sqlite3_column_text($0, 0)))
            }
        }
        if !legacy.isEmpty {
            let old = try migrationKey ?? legacyClipboardKey()
            try transaction {
                let secret = try writingKey("clipboard")
                for id in legacy {
                    try autoreleasepool {
                        let item = try original(id, key: old, legacy: true)
                        let header = ClipHeader(item)
                        try writeClip(item, data: PropertyListEncoder().encode(item), header: header, key: secret, migrating: true)
                        headers.append(header)
                    }
                }
                key = secret
            }
        }
        verifiedClipKey = key
        return headers
    }

    private func writePart(_ table: String, id: String, data: Data, key: SymmetricKey) throws {
        let sealed = try seal(data, key: key, context: table + ":" + id)
        try run("INSERT INTO \(table)(id,payload) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload",
                [id], blob: sealed)
    }

    private func writeMetadata(_ header: ClipHeader, summary: ClipSummary, key: SymmetricKey) throws {
        let encoder = PropertyListEncoder()
        let id = header.id.uuidString
        try writePart("clipboard_index", id: id, data: encoder.encode(header), key: key)
        try writePart("clipboard_summary", id: id, data: encoder.encode(summary), key: key)
    }

    private func writeIndex(_ clip: Clip, header: ClipHeader, key: SymmetricKey) throws {
        try writeMetadata(header, summary: ClipSummary(clip), key: key)
        var search = Clip.normalizedBytes("\(clip.source) \(clip.kind.title) \(clip.title) \(clip.searchDetails) ", lowercase: true)
        search.append(Clip.normalizedBytes(clip.text, lowercase: true))
        try writePart("clipboard_search", id: clip.id.uuidString, data: search, key: key)
    }

    private func readSummary(_ id: UUID, key: SymmetricKey) throws -> ClipSummary? {
        var item: ClipSummary?
        try run("SELECT id,payload FROM clipboard_summary WHERE id=?", [id.uuidString]) { row in
            let data = try self.decrypt(row, key: key, context: "clipboard_summary:" + id.uuidString)
            item = try PropertyListDecoder().decode(ClipSummary.self, from: data)
        }
        if let item, item.id != id { throw invalidClip }
        return item
    }

    func summary(_ id: UUID) throws -> ClipSummary {
        guard let key = verifiedClipKey, let item = try readSummary(id, key: key) else { throw invalidClip }
        return item
    }

    func clip(_ id: UUID) throws -> Clip {
        guard let key = verifiedClipKey else { throw invalidClip }
        let current = try summary(id)
        var clip = try original(id.uuidString, key: key)
        clip.pinned = current.pinned
        clip.date = current.date
        clip.extractedText = current.extractedText
        return clip
    }

    @discardableResult
    func updatePin(_ header: ClipHeader, removing ids: [UUID] = []) throws -> ClipSummary {
        guard let key = verifiedClipKey else { throw invalidClip }
        var current = try summary(header.id)
        current.pinned = header.pinned
        current.date = header.date
        try transaction {
            try writeMetadata(header, summary: current, key: key)
            try deleteRows(ids)
        }
        return current
    }

    func updateExtraction(_ clip: Clip, header: ClipHeader) throws {
        guard let key = verifiedClipKey, clip.id == header.id else { throw invalidClip }
        try transaction { try writeIndex(clip, header: header, key: key) }
    }

    // Never share the UI connection or its transaction state with a clipboard worker.
    actor ClipWriter {
        private let path: String
        private var connection: Store?
        fileprivate init(path: String) { self.path = path }

        func perform<T: Sendable>(_ work: @Sendable (Store) throws -> T) throws -> T {
            if let connection { return try work(connection) }
            let store = try Store(clipboardAt: path, readOnly: false)
            connection = store
            return try work(store)
        }
    }

    func refreshClipboardKey() throws {
        if verifiedClipKey == nil { verifiedClipKey = try localKey("clipboard") }
    }

    actor ClipReader {
        private static let maxMasks = 100_000 // <= 4 MiB with 8-byte rowid + 32-byte mask
        fileprivate let path: String
        fileprivate let key: SymmetricKey
        private var connection: Store?
        private var version: Int64?
        private var mutations: Int64?
        private var complete = false
        private var rowids: [Int64] = []
        private var masks: [LumenClipMask] = []

        fileprivate init(path: String, key: SymmetricKey) {
            self.path = path
            self.key = key
        }

        private func database() throws -> Store {
            try Task.checkCancellation()
            if let connection { return connection }
            let store = try Store(clipboardAt: path, readOnly: true, key: key)
            connection = store
            return store
        }

        func original(_ id: UUID) throws -> Clip {
            try database().original(id.uuidString, key: key)
        }

        func previewText(_ id: UUID) throws -> String {
            try autoreleasepool { try database().clip(id).text }
        }

        func matches(_ term: String, within candidates: [UUID]?) throws -> Set<UUID> {
            try Self.scan(database(), term: term, candidates: candidates, key: key,
                          version: &version, mutations: &mutations, complete: &complete,
                          rowids: &rowids, masks: &masks)
        }

        @discardableResult
        private static func matchRow(_ store: Store, row: OpaquePointer, idColumn: Int32, payloadColumn: Int32,
                                     key: SymmetricKey, context: inout [UInt8], prefixLength: Int,
                                     query: OpaquePointer, matches: inout Set<UUID>,
                                     computeMask: Bool = false) throws -> LumenClipMask? {
            try autoreleasepool {
                guard let id = sqlite3_column_text(row, idColumn), sqlite3_column_bytes(row, idColumn) == 36 else {
                    throw store.invalidClip
                }
                context.withUnsafeMutableBytes { buffer in
                    buffer.baseAddress!.advanced(by: prefixLength).copyMemory(from: id, byteCount: 36)
                }
                guard let bytes = sqlite3_column_blob(row, payloadColumn) else { throw store.invalidClip }
                let sealed = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, payloadColumn)))
                guard let data = try? store.open(sealed, key: key, context: context) else { throw store.invalidClip }
                var computed: LumenClipMask?
                let found = data.withUnsafeBytes { raw in
                    let text = raw.bindMemory(to: UInt8.self).baseAddress
                    if computeMask { computed = lumen_clip_mask(text, UInt(raw.count)) }
                    return lumen_clip_matches(text, UInt(raw.count), query)
                }
                if found, let uuid = UUID(uuidString: String(cString: id)) { matches.insert(uuid) }
                return computed
            }
        }

        private static func scan(_ store: Store, term: String, candidates: [UUID]?, key: SymmetricKey,
                                 version: inout Int64?, mutations: inout Int64?, complete: inout Bool,
                                 rowids: inout [Int64], masks: inout [LumenClipMask]) throws -> Set<UUID> {
            try Task.checkCancellation()
            guard candidates?.isEmpty != true, !term.utf8.contains(0), let query = lumen_clip_query(term) else { return [] }
            defer { lumen_clip_query_free(query) }
            var matches = Set<UUID>()
            var context = Array("clipboard_search:".utf8)
            let prefixLength = context.count
            context += [UInt8](repeating: 0, count: 36)

            if let candidates {
                let slots = Array(repeating: "?", count: candidates.count).joined(separator: ",")
                try store.run("SELECT id,payload FROM clipboard_search WHERE id IN (\(slots))", candidates.map(\.uuidString)) { row in
                    try Task.checkCancellation()
                    try matchRow(store, row: row, idColumn: 0, payloadColumn: 1, key: key,
                                 context: &context, prefixLength: prefixLength, query: query, matches: &matches)
                }
                return matches
            }

            // Read the revision and scan rows in one WAL snapshot.
            try store.run("BEGIN")
            defer { try? store.run("ROLLBACK") }
            var currentRev: Int64?
            var currentMut: Int64?
            try store.run("SELECT revision, mutations FROM clipboard_search_revision WHERE id=1") { row in
                currentRev = sqlite3_column_int64(row, 0)
                currentMut = sqlite3_column_int64(row, 1)
            }
            guard let currentRev, let currentMut else { throw store.invalidClip }

            if mutations != currentMut {
                rowids.removeAll(keepingCapacity: true)
                masks.removeAll(keepingCapacity: true)
                complete = false
                mutations = currentMut
                version = currentRev
            } else if version != currentRev {
                // Only INSERTs occurred since last scan; existing rowids and masks remain valid.
                complete = false
                version = currentRev
            }

            // Check cached masks in memory and fetch only candidate rowids from SQLite.
            var candidateRowids: [Int64] = []
            for i in 0..<masks.count {
                if (i & 1023) == 0 { try Task.checkCancellation() }
                if lumen_clip_candidate(masks[i], query) {
                    candidateRowids.append(rowids[i])
                }
            }
            for start in stride(from: 0, to: candidateRowids.count, by: 256) {
                try Task.checkCancellation()
                let batch = candidateRowids[start..<min(start + 256, candidateRowids.count)]
                let slots = Array(repeating: "?", count: batch.count).joined(separator: ",")
                try store.run("SELECT id,payload FROM clipboard_search WHERE rowid IN (\(slots))", intArgs: Array(batch)) { row in
                    try Task.checkCancellation()
                    try matchRow(store, row: row, idColumn: 0, payloadColumn: 1, key: key,
                                 context: &context, prefixLength: prefixLength, query: query, matches: &matches)
                }
            }

            guard !complete else { return matches }

            var overflowed = false
            let tailSQL = rowids.isEmpty
                ? "SELECT rowid,id,payload FROM clipboard_search ORDER BY rowid"
                : "SELECT rowid,id,payload FROM clipboard_search WHERE rowid > ? ORDER BY rowid"
            let tailArgs = rowids.last.map { [$0] } ?? []
            try store.run(tailSQL, intArgs: tailArgs) { row in
                try Task.checkCancellation()
                let rowid = sqlite3_column_int64(row, 0)
                let canCache = masks.count < Self.maxMasks
                if !canCache { overflowed = true }
                if let mask = try matchRow(store, row: row, idColumn: 1, payloadColumn: 2, key: key,
                                           context: &context, prefixLength: prefixLength, query: query,
                                           matches: &matches, computeMask: canCache) {
                    rowids.append(rowid)
                    masks.append(mask)
                }
            }
            complete = !overflowed
            return matches
        }
    }

    // Keep previews and extraction independent of a long search.
    func clipReader(search: Bool = false) throws -> ClipReader {
        guard let key = verifiedClipKey else { throw invalidClip }
        if let cached = search ? searchReader : reader { return cached }
        let next = ClipReader(path: path, key: key)
        if search { searchReader = next } else { reader = next }
        return next
    }

    func endClipSearch() { searchReader = nil }

    private func writeClip(_ clip: Clip, data: Data, header: ClipHeader, key: SymmetricKey, migrating: Bool = false) throws {
        guard header.id == clip.id else { throw invalidClip }
        let id = clip.id.uuidString
        let payload = try seal(data, key: key, context: id)
        let sql = migrating
            ? "UPDATE clipboard SET payload=?2, local=1 WHERE id=?1 AND local=0"
            : """
              INSERT INTO clipboard(id, payload, local) VALUES(?, ?, 1)
              ON CONFLICT(id) DO UPDATE SET payload=excluded.payload WHERE clipboard.local=1
              """
        try run(sql, [id], blob: payload)
        guard sqlite3_changes(db) == 1 else { throw LumenError("剪贴板记录已变更，请重新打开。") }
        try writeIndex(clip, header: header, key: key)
    }

    func saveClip(_ clip: Clip, header: ClipHeader? = nil, removing ids: [UUID] = []) throws {
        guard !ids.contains(clip.id) else { throw LumenError("无法同时保存和删除同一条记录。") }
        if verifiedClipKey == nil { _ = try loadHeaders() }
        var key = verifiedClipKey
        // Large property lists should not hold SQLite's writer lock against the UI.
        let data = try PropertyListEncoder().encode(clip)
        let header = header ?? ClipHeader(clip)
        try transaction {
            let secret = try key ?? writingKey("clipboard")
            try writeClip(clip, data: data, header: header, key: secret)
            try deleteRows(ids)
            key = secret
        }
        verifiedClipKey = key
    }

    var databaseBytes: Int64 {
        [path, path + "-wal"].reduce(0) { size, file in
            let info = try? FileManager.default.attributesOfItem(atPath: file)
            return size + ((info?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    func removeClips(_ ids: [UUID], retentionDays: Int? = nil, limits: ClipboardLimits? = nil) throws {
        guard !ids.isEmpty || retentionDays != nil || limits != nil else { return }
        if !ids.isEmpty && verifiedClipKey == nil { _ = try loadHeaders() }
        if retentionDays != nil || limits != nil {
            try transaction {
                if let retentionDays { try set("clipboard_retention_days", String(retentionDays)) }
                if let limits {
                    try set("clipboard_max_count", String(limits.count))
                    try set("clipboard_max_mib", String(limits.mebibytes))
                }
                try deleteRows(ids)
            }
            return
        }
        // Release the WAL writer lock between chunks so UI writes are never starved during bulk clears.
        for start in stride(from: 0, to: ids.count, by: 1024) {
            let chunk = ids[start..<min(start + 1024, ids.count)]
            try transaction { try deleteRows(chunk) }
        }
    }

    private func deleteRows(_ ids: some RandomAccessCollection<UUID>) throws {
        var cursor = ids.startIndex
        while cursor < ids.endIndex {
            let next = ids.index(cursor, offsetBy: 256, limitedBy: ids.endIndex) ?? ids.endIndex
            let batch = ids[cursor..<next]
            let slots = Array(repeating: "?", count: batch.count).joined(separator: ",")
            try run("DELETE FROM clipboard WHERE local=1 AND id IN (\(slots))", batch.map(\.uuidString))
            cursor = next
        }
    }

    private func webSession<T: Decodable>(_ account: String, name: String) throws -> T? {
        let setting = account + "_session"
        let stored = try get(setting)
        guard !stored.isEmpty else { return nil }
        guard let key = try localKey(account), let payload = Data(base64Encoded: stored),
              let bytes = try? open(payload, key: key, context: Data(setting.utf8)),
              let session = try? JSONDecoder().decode(T.self, from: bytes) else {
            throw LumenError("无法读取\(name)登录状态，请重新扫码登录。")
        }
        return session
    }

    private func saveWebSession<T: Encodable>(_ session: T?, account: String) throws {
        let setting = account + "_session"
        try transaction {
            guard let session else {
                try set(setting, "")
                try run("DELETE FROM local_keys WHERE account=?", [account])
                return
            }
            let data = try JSONEncoder().encode(session)
            let stored = try seal(data, key: writingKey(account), context: setting).base64EncodedString()
            try set(setting, stored)
        }
    }

    func musicWebSession() throws -> CloudMusicWeb.Session? {
        let session: CloudMusicWeb.Session? = try webSession("music_web", name: "网易云音乐")
        if session?.musicU.isEmpty == true { throw LumenError("无法读取网易云音乐登录状态，请重新扫码登录。") }
        return session
    }

    func saveMusicWebSession(_ session: CloudMusicWeb.Session?) throws {
        try saveWebSession(session?.musicU.isEmpty == true ? nil : session, account: "music_web")
    }

    func bilibiliSession() throws -> String? {
        try webSession("bilibili", name: "B 站")
    }

    func saveBilibiliSession(_ session: String?) throws {
        try saveWebSession(session, account: "bilibili")
    }

    func steamSession() throws -> WallpaperSteamSession? {
        let session: WallpaperSteamSession? = try webSession("steam", name: "Steam")
        guard session?.valid != false else { throw LumenError("Steam 登录状态无效，请重新扫码。") }
        return session
    }

    func saveSteamSession(_ session: WallpaperSteamSession?) throws {
        guard session?.valid != false else { throw LumenError("Steam 登录状态无效，未保存。") }
        try saveWebSession(session, account: "steam")
    }

    private func sourceIDs() throws -> [String] {
        let ids = try get("model_source_ids").split(separator: ",").map(String.init)
        guard ids.allSatisfy({ UUID(uuidString: $0) != nil }), Set(ids).count == ids.count else {
            throw LumenError("模型来源列表无效。")
        }
        return ids
    }

    func modelSources() throws -> [ModelSource] {
        try ([ModelSource.original] + sourceIDs()).compactMap { id in
            let model = try get(id + "_name")
            let url = try get(id + "_url")
            let label = try get(id + "_source_name")
            let hasKey = try !get(id + "_key").isEmpty
            if id == ModelSource.original && model.isEmpty && !hasKey && label.isEmpty { return nil }
            let models = try get(id + "_models").split(separator: "\n").map(String.init)
            return ModelSource(id: id, title: label.isEmpty ? ModelSource.suggestedName(url) : label,
                               url: url, model: model, models: models, hasKey: hasKey)
        }
    }

    func sourceKey(_ source: ModelSource) throws -> String {
        guard try modelSources().contains(where: { $0.id == source.id && $0.url == source.url }) else {
            throw LumenError("来源配置已更改，请重新选择。")
        }
        if source.id == ModelSource.original { return try modelKey() }
        let stored = try get(source.id + "_key")
        if stored.isEmpty { return "" }
        guard let secret = try localKey(source.id), let payload = Data(base64Encoded: stored),
              let plain = try? open(payload, key: secret, context: Data(source.url.utf8)),
              let value = String(data: plain, encoding: .utf8) else { throw LumenError("无法解密此来源的密钥。") }
        return value
    }

    func selectedModel(_ usage: ModelUsage) throws -> ModelChoice? {
        let type = usage == .assistant ? "assistant" : "translation"
        let id = try get(type + "_model_source")
        guard !id.isEmpty, let source = try modelSources().first(where: { $0.id == id }) else { return nil }
        let saved = try get(type + "_model_name")
        let model = saved.isEmpty && usage == .translation ? source.model : saved
        return model.isEmpty ? nil : ModelChoice(source: source.id, title: source.title, model: model)
    }

    func translationClient() throws -> ModelClient {
        guard let choice = try selectedModel(.translation),
              let source = try modelSources().first(where: { $0.id == choice.source }) else {
            throw LumenError("请在「设置 → 翻译」选择翻译模型。")
        }
        return try ModelClient(url: source.url, name: choice.model, key: sourceKey(source))
    }

    func selectModel(_ choice: ModelChoice?, for usage: ModelUsage) throws {
        try transaction {
            let source = try modelSources().first { $0.id == choice?.source }
            if let choice, source?.choices.contains(choice) != true { throw LumenError("请选择有效的来源和模型。") }
            if usage == .assistant {
                let key = try source.map(sourceKey) ?? ""
                try set("assistant_model_source", choice?.source ?? "")
                try writeAssistantModel(url: source?.url ?? AssistantConfig().modelURL, name: choice?.model ?? "", key: key)
            } else {
                try set("translation_model_source", choice?.source ?? "")
                try set("translation_model_name", choice?.model ?? "")
            }
        }
    }

    @discardableResult
    func saveSource(id: String?, title: String, url: String, model: String, models: [String], key: String,
                    replacingLegacy: Bool = false) throws -> String {
        let label = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= 64, !label.contains("/"), label.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw LumenError("来源名称应为 1 至 64 个字符，不能包含斜杠或控制字符。") }
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try ModelClient(url: url, name: model, key: key)
        let key = try ModelClient.validatedKey(key)
        let existing = try modelSources()
        if let id, !existing.contains(where: { $0.id == id }) { throw LumenError("该来源已被删除。") }
        guard !existing.contains(where: { $0.id != id && $0.title.caseInsensitiveCompare(label) == .orderedSame }) else {
            throw LumenError("来源名称已存在，请使用其他名称。")
        }
        let source = id ?? (existing.contains { $0.id == ModelSource.original } ? UUID().uuidString : ModelSource.original)
        try transaction {
            if source == ModelSource.original {
                if replacingLegacy {
                    guard try hasLegacyModelKey() else { throw LumenError("配置已更改，请重新打开大模型设置。") }
                } else { _ = try modelKey() }
            } else if id == nil {
                try set("model_source_ids", (try sourceIDs() + [source]).joined(separator: ","))
                for suffix in ["_url", "_key", "_name", "_source_name", "_models"] {
                    try run("INSERT INTO settings(key, value) VALUES(?, '')", [source + suffix])
                }
            }
            let previousURL = try get(source + "_url")
            let stored = key.isEmpty ? "" : try seal(Data(key.utf8), key: writingKey(source), context: url).base64EncodedString()
            try set(source + "_source_name", label)
            try set(source + "_url", url)
            try set(source + "_key", stored)
            try set(source + "_name", model)
            try set(source + "_models", models.filter { $0.rangeOfCharacter(from: .controlCharacters) == nil }.joined(separator: "\n"))
            if try get("assistant_model_source") == source {
                // A new destination needs an explicit assistant selection before it can receive desktop data.
                if previousURL != url { try clearAssistantSource() }
                else { try writeAssistantModel(url: url, name: get("assistant_model_name"), key: key) }
            }
            if try get("translation_model_source") == source, previousURL != url {
                try set("translation_model_name", "")
            }
        }
        return source
    }

    private func clearAssistantSource() throws {
        try set("assistant_model_source", "")
        try writeAssistantModel(url: AssistantConfig().modelURL, name: "", key: "")
    }

    func removeSource(id: String) throws {
        guard try modelSources().contains(where: { $0.id == id }) else { throw LumenError("该来源不存在。") }
        try transaction {
            if try get("assistant_model_source") == id { try clearAssistantSource() }
            if try get("translation_model_source") == id {
                try set("translation_model_source", "")
                try set("translation_model_name", "")
            }
            if id == ModelSource.original {
                try set("model_url", "https://api.openai.com/v1")
                for suffix in ["_key", "_name", "_source_name", "_models"] { try set(id + suffix, "") }
            } else {
                try set("model_source_ids", try sourceIDs().filter { $0 != id }.joined(separator: ","))
                for suffix in ["_url", "_key", "_name", "_source_name", "_models"] {
                    try run("DELETE FROM settings WHERE key=?", [id + suffix])
                }
                try run("DELETE FROM local_keys WHERE account=?", [id])
            }
        }
    }
    func assistantModelKey() throws -> String {
        let stored = try get("assistant_model_key")
        guard !stored.isEmpty else { return "" }
        let url = try get("assistant_model_url")
        guard let secret = try localKey("assistant_model"), let payload = Data(base64Encoded: stored),
              let plain = try? open(payload, key: secret, context: Data(url.utf8)),
              let value = String(data: plain, encoding: .utf8) else {
            throw LumenError("无法解密桌面助手密钥，请重新输入。")
        }
        return value
    }

    private func writeAssistantModel(url: String, name: String, key: String) throws {
        let stored = key.isEmpty ? "" : try seal(Data(key.utf8), key: writingKey("assistant_model"),
                                                   context: url).base64EncodedString()
        try set("assistant_model_url", url)
        try set("assistant_model_name", name)
        try set("assistant_model_key", stored)
    }

    func assistantConfig() throws -> AssistantConfig {
        guard let steps = try Int(get("assistant_max_steps")),
              let effort = try AssistantReasoningEffort(rawValue: get("assistant_reasoning_effort")),
              let policy = try AssistantConfirmPolicy(rawValue: get("assistant_confirm_policy")) else {
            throw LumenError("桌面助手设置无效。")
        }
        let config = try AssistantConfig(enabled: get("assistant_enabled") == "1", modelURL: get("assistant_model_url"),
            modelName: get("assistant_model_name"), sourceName: selectedModel(.assistant)?.title ?? "",
            reasoningEffort: effort, voiceEnabled: get("assistant_voice_enabled") == "1",
            speechLocale: get("assistant_speech_locale"), confirmPolicy: policy, maxSteps: steps,
            customVocab: AssistantConfig.parseVocab(get("assistant_custom_vocab")))
        try config.validate()
        return config
    }

    func saveAssistantConfig(_ config: AssistantConfig) throws {
        try config.validate()
        try transaction {
            // Only explicit model selection can change a key's destination.
            guard try config.modelURL == get("assistant_model_url"), try config.modelName == get("assistant_model_name") else {
                throw LumenError("请单独保存桌面助手模型配置。")
            }
            try set("assistant_enabled", config.enabled ? "1" : "0")
            try set("assistant_reasoning_effort", config.reasoningEffort.rawValue)
            try set("assistant_voice_enabled", config.voiceEnabled ? "1" : "0")
            try set("assistant_speech_locale", config.speechLocale)
            try set("assistant_confirm_policy", config.confirmPolicy.rawValue)
            try set("assistant_max_steps", String(config.maxSteps))
            try set("assistant_custom_vocab", config.customVocab.joined(separator: "\n"))
        }
    }

    func hasLegacyModelKey() throws -> Bool {
        try !get("model_key").isEmpty && localKey("model") == nil
    }

    func modelKey(migrate: Bool = false) throws -> String {
        let stored = try get("model_key")
        guard !stored.isEmpty else { return "" }
        let local = try localKey("model")
        guard local != nil || migrate else { throw LumenError("请先在大模型设置中迁移旧密钥。") }
        let secret = try local ?? legacyKey("model")
        let url = try get("model_url")
        guard let payload = Data(base64Encoded: stored),
              let plain = try? open(payload, key: secret, context: Data(url.utf8)),
              let value = String(data: plain, encoding: .utf8) else {
            throw LumenError("无法解密模型密钥，已保留原设置。")
        }
        if local == nil {
            try transaction {
                guard try get("model_key") == stored, try get("model_url") == url else {
                    throw LumenError("配置已更改，请重新打开大模型设置。")
                }
                try writeModelKey(value, url: url)
            }
        }
        return value
    }

    private func writeModelKey(_ key: String, url: String) throws {
        let stored = key.isEmpty ? "" : try seal(Data(key.utf8), key: writingKey("model"), context: url).base64EncodedString()
        try set("model_key", stored)
    }

    func saveModel(url: String, name: String, key: String, replacingLegacy: Bool = false) throws {
        guard !url.contains("\0"), !name.contains("\0") else { throw LumenError("模型设置含有无效字符。") }
        try transaction {
            if replacingLegacy {
                guard try hasLegacyModelKey() else { throw LumenError("配置已更改，请重新打开大模型设置。") }
            } else {
                _ = try modelKey()
            }
            try set("model_url", url)
            try set("model_name", name)
            try writeModelKey(key, url: url)
        }
    }
}
