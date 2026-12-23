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
    private var verifiedClipKey: SymmetricKey?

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
        path = url.path
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw error }
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        sqlite3_busy_timeout(db, 1000)
        try run("PRAGMA foreign_keys=ON")
        try run("PRAGMA journal_mode=WAL")
        try transaction { try initializeSchema() }
        var version: Int32 = 0
        try run("PRAGMA user_version") { version = sqlite3_column_int($0, 0) }
        if version == 0 {
            // Old “never” was also the default. Do not silently delete any history on upgrade.
            let days = Self.defaultRetentionDays
            let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
            if try get("clipboard_retention_days") == "0", let headers = try? loadHeaders(),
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
        let translationLanguages = "zh:en"
        var defaults = [
            "hotkey": "controlOption",
            "launch_at_login": "0",
            "scope": "0",
            "pop_to_root_seconds": "90",
            "onepassword_accounts": "",
            "app_switcher_enabled": "1",
            "app_switcher_style": SwitcherStyle.ring.rawValue,
            "panel_appearance": PanelAppearance.standard.rawValue,
            "widget_layout": try WidgetLayout().encoded,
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
            "clipboard_hotkey": "9:6144",
            LauncherKey.capture.setting: LauncherKey.capture.fallback.rawValue,
            LauncherKey.recording.setting: LauncherKey.recording.fallback.rawValue,
            "recording_system_audio": "0",
            "recording_microphone": "0",
            "recording_show_keys": "0",
            "desktop_show_keys": "0",
            LauncherKey.imageTranslation.setting: LauncherKey.imageTranslation.fallback.rawValue,
            LauncherKey.ocr.setting: LauncherKey.ocr.fallback.rawValue,
            LauncherKey.document.setting: LauncherKey.document.fallback.rawValue,
            LauncherKey.lockScreen.setting: LauncherKey.lockScreen.fallback.rawValue,
            "capture_color": "0",
            "capture_width": "3",
            "clipboard_retention_days": String(Self.defaultRetentionDays),
            "translation_languages": translationLanguages,
            "model_url": "https://api.openai.com/v1",
            "model_name": "",
            "model_key": ""
        ]
        for command in WindowCommand.allCases { defaults[command.setting] = command.defaultShortcut?.rawValue ?? "" }
        try run("SELECT key FROM settings") { row in
            defaults.removeValue(forKey: String(cString: sqlite3_column_text(row, 0)))
        }
        for (key, value) in defaults {
            try run("INSERT INTO settings VALUES(?, ?)", [key, value])
        }
        // 0.9.7 stored an empty pair until the user chose two languages.
        try run("UPDATE settings SET value=? WHERE key='translation_languages' AND value=''", [translationLanguages])
    }

    private init(reading reader: ClipReader) throws {
        path = reader.path
        verifiedClipKey = reader.key
        legacyKey = { _ in throw LumenError("后台读取无法迁移旧密钥。") }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw error }
        sqlite3_busy_timeout(db, 1000)
    }

    deinit { sqlite3_close(db) }

    private var error: LumenError { LumenError(String(cString: sqlite3_errmsg(db))) }

    private func run(_ sql: String, _ args: [String] = [], blob: Data? = nil,
                     row: ((OpaquePointer) throws -> Void)? = nil) throws {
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
            case SQLITE_ROW: try row?(stmt)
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
            try run("ROLLBACK")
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
        try run("""
            UPDATE settings SET value = CASE key WHEN 'file_roots' THEN ? WHEN 'file_exclusions' THEN ? ELSE ? END
            WHERE key IN ('file_roots', 'file_exclusions', 'file_exclusion_patterns')
            """, [encode(folders.roots), encode(folders.excluded), rules])
    }

    func set(_ key: String, _ value: String) throws {
        try run("UPDATE settings SET value=? WHERE key=?", [value, key])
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

    private func open(_ data: Data, key: SymmetricKey, context: String) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: data)
        return try AES.GCM.open(box, using: key, authenticating: Data(context.utf8))
    }

    func hasLegacyClips() throws -> Bool {
        var found = false
        try run("SELECT 1 FROM clipboard WHERE local=0 LIMIT 1") { _ in found = true }
        return found
    }

    private var invalidClip: LumenError { LumenError("剪贴板记录无法读取或已损坏，已保留原数据。") }

    private func decrypt(_ row: OpaquePointer, key: SymmetricKey, context: String) throws -> Data {
        guard let bytes = sqlite3_column_blob(row, 1) else { throw invalidClip }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1)))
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

    func loadHeaders(migrate: Bool = false) throws -> [ClipHeader] {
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
        try run("""
            SELECT c.id, i.payload FROM clipboard c JOIN clipboard_index i ON c.id=i.id WHERE c.local=1
            """) { row in
            guard let key else { throw self.invalidClip }
            let id = String(cString: sqlite3_column_text(row, 0))
            let data = try self.decrypt(row, key: key, context: "clipboard_index:" + id)
            let header = try PropertyListDecoder().decode(ClipHeader.self, from: data)
            guard header.id.uuidString == id else { throw self.invalidClip }
            headers.append(header)
        }
        if migrate {
            try run("SELECT id FROM clipboard WHERE local=0") {
                legacy.append(String(cString: sqlite3_column_text($0, 0)))
            }
        }
        if !legacy.isEmpty {
            let old = try legacyKey("clipboard")
            try transaction {
                let secret = try writingKey("clipboard")
                for id in legacy {
                    try autoreleasepool {
                        let item = try original(id, key: old, legacy: true)
                        let header = ClipHeader(item)
                        try writeClip(item, header: header, key: secret, migrating: true)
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
        let search = "\(clip.source) \(clip.kind.title) \(clip.title) \(clip.searchDetails) \(clip.text)"
        try writePart("clipboard_search", id: clip.id.uuidString, data: Data(search.lowercased().utf8), key: key)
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
    func updatePin(_ header: ClipHeader) throws -> ClipSummary {
        guard let key = verifiedClipKey else { throw invalidClip }
        var current = try summary(header.id)
        current.pinned = header.pinned
        current.date = header.date
        try transaction { try writeMetadata(header, summary: current, key: key) }
        return current
    }

    func updateExtraction(_ clip: Clip, header: ClipHeader) throws {
        guard let key = verifiedClipKey, clip.id == header.id else { throw invalidClip }
        try transaction { try writeIndex(clip, header: header, key: key) }
    }

    struct ClipReader: Sendable {
        fileprivate let path: String
        fileprivate let key: SymmetricKey

        func original(_ id: UUID) throws -> Clip {
            try Store(reading: self).original(id.uuidString, key: key)
        }

        func previewText(_ id: UUID) async throws -> String {
            try Task.checkCancellation()
            return try autoreleasepool { try Store(reading: self).clip(id).text }
        }

        func matches(_ term: String, within candidates: [UUID]?) async throws -> Set<UUID> {
            try Task.checkCancellation()
            guard candidates?.isEmpty != true, !term.utf8.contains(0), let query = lumen_clip_query(term) else { return [] }
            defer { lumen_clip_query_free(query) }
            let store = try Store(reading: self)
            var matches = Set<UUID>()
            var sql = "SELECT id,payload FROM clipboard_search"
            if let candidates {
                let slots = Array(repeating: "?", count: candidates.count).joined(separator: ",")
                sql += " WHERE id IN (\(slots))"
            }
            try store.run(sql, candidates?.map(\.uuidString) ?? []) { row in
                try Task.checkCancellation()
                try autoreleasepool {
                    let id = String(cString: sqlite3_column_text(row, 0))
                    let data = try store.decrypt(row, key: key, context: "clipboard_search:" + id)
                    let found = data.withUnsafeBytes { bytes in
                        lumen_clip_matches(bytes.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count), query)
                    }
                    if found, let uuid = UUID(uuidString: id) { matches.insert(uuid) }
                }
            }
            return matches
        }
    }

    func clipReader() throws -> ClipReader {
        guard let key = verifiedClipKey else { throw invalidClip }
        return ClipReader(path: path, key: key)
    }

    private func writeClip(_ clip: Clip, header: ClipHeader, key: SymmetricKey, migrating: Bool = false) throws {
        guard header.id == clip.id else { throw invalidClip }
        let id = clip.id.uuidString
        let data = try PropertyListEncoder().encode(clip)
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
        try transaction {
            let secret = try key ?? writingKey("clipboard")
            try writeClip(clip, header: header ?? ClipHeader(clip), key: secret)
            try deleteRows(ids)
            key = secret
        }
        verifiedClipKey = key
    }

    func removeClips(_ ids: [UUID], retentionDays: Int? = nil) throws {
        guard !ids.isEmpty || retentionDays != nil else { return }
        if !ids.isEmpty && verifiedClipKey == nil { _ = try loadHeaders() }
        try transaction {
            if let retentionDays { try set("clipboard_retention_days", String(retentionDays)) }
            try deleteRows(ids)
        }
    }

    private func deleteRows(_ ids: [UUID]) throws {
        for id in ids { try run("DELETE FROM clipboard WHERE id=? AND local=1", [id.uuidString]) }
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
              let plain = try? open(payload, key: secret, context: url),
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
