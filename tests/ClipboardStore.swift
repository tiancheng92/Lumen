import AppKit
import CryptoKit
import SQLite3

@MainActor func testClipboardStore(directory: URL, clip: Clip) async throws {
    let root = directory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var legacy: [String: SymmetricKey] = [:]
    var requests: [String] = []
    func reopen() throws -> Store {
        try Store(directory: root) { account in
            requests.append(account)
            guard let key = legacy[account] else { throw LumenError("Access denied") }
            return key
        }
    }
    func mustFail(_ action: () throws -> Void) {
        do { try action() } catch { return }
        preconditionFailure("Unexpected storage success")
    }

    var store = try reopen()
    let enabled = try store.get("clipboard_enabled")
    let history = try store.loadClips(migrate: true)
    let initial = try store.modelKey(migrate: true)
    precondition(enabled == "0" && history.isEmpty && initial.isEmpty && requests.isEmpty)
    try store.saveClip(clip)
    var updated = clip
    updated.pinned.toggle()
    try store.saveClip(updated, removing: [UUID()])
    let saved = try reopen().loadClips()
    precondition(saved.count == 1 && saved[0].id == clip.id && saved[0].pinned == updated.pinned)
    precondition(saved[0].sameContent(as: clip) && saved[0].source == clip.source && requests.isEmpty)

    let url = "https://offline.invalid/v1"
    let token = UUID().uuidString
    try store.saveSource(id: nil, title: "local", url: url, key: token)
    let modelKey = try reopen().modelKey()
    precondition(modelKey == token && requests.isEmpty)
    let path = root.appendingPathComponent("Lumen.sqlite3")
    for (file, mode) in [(root, 0o700), (path, 0o600)] {
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        precondition(permissions?.intValue == mode)
    }
    let bytes = try Data(contentsOf: path)
    for value in [token, clip.source, clip.bundleID ?? "", clip.text] where value.utf8.count >= 8 {
        precondition(bytes.range(of: Data(value.utf8)) == nil)
    }

    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    precondition(sqlite3_open(path.path, &db) == SQLITE_OK)
    for (old, expected) in [("31", "31"), ("0", "30")] {
        try store.set("clipboard_retention_days", old)
        precondition(sqlite3_exec(db, "PRAGMA user_version=0", nil, nil, nil) == SQLITE_OK)
        let migratedDays = try reopen().get("clipboard_retention_days")
        precondition(migratedDays == expected)
    }
    var old = clip
    old.date = Date(timeIntervalSince1970: 1000)
    old.pinned = false
    try store.saveClip(old)
    try store.set("clipboard_retention_days", "0")
    precondition(sqlite3_exec(db, "PRAGMA user_version=0", nil, nil, nil) == SQLITE_OK)
    let preserved = try reopen()
    let preservedDays = try preserved.get("clipboard_retention_days")
    let preservedClips = try preserved.loadHeaders()
    precondition(preservedDays == "0" && preservedClips.first?.id == old.id)
    func localKeys() -> [String: SymmetricKey] {
        var statement: OpaquePointer?
        precondition(sqlite3_prepare_v2(db, "SELECT account, material FROM local_keys", -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var keys: [String: SymmetricKey] = [:]
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            let account = String(cString: sqlite3_column_text(statement, 0))
            precondition(sqlite3_column_bytes(statement, 1) == 32)
            keys[account] = SymmetricKey(data: Data(bytes: sqlite3_column_blob(statement, 1)!, count: 32))
            status = sqlite3_step(statement)
        }
        precondition(status == SQLITE_DONE)
        return keys
    }

    // Simulate an older database with ciphertext but no local keys.
    let fixture = localKeys()
    precondition(Set(fixture.keys) == ["clipboard", "model"] && fixture["clipboard"] != fixture["model"])
    let simulateLegacy = """
        PRAGMA user_version=0;
        DROP TABLE clipboard_search;
        DROP TABLE clipboard_summary;
        DROP TABLE clipboard_index;
        DROP TABLE local_keys;
        DROP INDEX IF EXISTS clipboard_local;
        ALTER TABLE clipboard DROP COLUMN local;
        """
    precondition(sqlite3_exec(db, simulateLegacy, nil, nil, nil) == SQLITE_OK)
    store = try reopen()
    expectEqual(try store.get("clipboard_retention_days"), "0")
    let pending = try store.loadClips()
    let legacyFound = try store.hasLegacyClips()
    let legacyModel = try store.hasLegacyModelKey()
    precondition(pending.isEmpty && legacyFound && legacyModel)
    mustFail { _ = try store.modelKey() }
    mustFail { try store.saveSource(id: ModelSource.original, title: "bad", url: url, key: "") }
    precondition(requests.isEmpty && localKeys().isEmpty)

    var attributes = try JSONSerialization.jsonObject(with: JSONEncoder().encode(clip)) as! [String: Any]
    attributes["id"] = UUID().uuidString
    let other = try JSONDecoder().decode(Clip.self, from: JSONSerialization.data(withJSONObject: attributes))
    try store.saveClip(other, removing: [clip.id])
    try store.removeClips([clip.id])
    store = try reopen()
    let visible = try store.loadClips()
    let stillPending = try store.hasLegacyClips()
    let fresh = localKeys()
    precondition(visible.map(\.id) == [other.id] && stillPending && requests.isEmpty)
    precondition(Set(fresh.keys) == ["clipboard"] && fresh["clipboard"] != fixture["clipboard"])

    let wrong = fixture.mapValues { _ in SymmetricKey(size: .bits256) }
    for source in [[:], wrong] {
        legacy = source
        requests.removeAll()
        mustFail { _ = try store.loadClips(migrate: true) }
        mustFail { _ = try store.modelKey(migrate: true) }
        let available = try store.clip(other.id)
        precondition(available.sameContent(as: other))
        let current = try store.loadClips()
        precondition(requests == ["clipboard", "model"] && localKeys() == fresh && current.map(\.id) == [other.id])
    }
    legacy = fixture
    let corrupt = "INSERT INTO clipboard(id, payload, local) SELECT 'bad', payload, 0 FROM clipboard WHERE local=0 LIMIT 1"
    precondition(sqlite3_exec(db, corrupt, nil, nil, nil) == SQLITE_OK)
    mustFail { _ = try store.loadClips(migrate: true) }
    precondition(localKeys() == fresh)
    precondition(sqlite3_exec(db, "DELETE FROM clipboard WHERE id='bad'", nil, nil, nil) == SQLITE_OK)

    let failMigration = """
        CREATE TRIGGER refuse_clip BEFORE UPDATE OF local ON clipboard
        BEGIN SELECT RAISE(ABORT, 'rollback'); END;
        CREATE TRIGGER refuse_model BEFORE UPDATE ON settings WHEN OLD.key='model_key'
        BEGIN SELECT RAISE(ABORT, 'rollback'); END;
        """
    precondition(sqlite3_exec(db, failMigration, nil, nil, nil) == SQLITE_OK)
    mustFail { _ = try store.loadClips(migrate: true) }
    mustFail { _ = try store.modelKey(migrate: true) }
    let unchanged = try store.hasLegacyClips() && store.hasLegacyModelKey()
    precondition(unchanged && localKeys() == fresh)
    precondition(sqlite3_exec(db, "DROP TRIGGER refuse_clip; DROP TRIGGER refuse_model", nil, nil, nil) == SQLITE_OK)

    requests.removeAll()
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let panel = try ClipboardHistory(store: store, board: board)
    panel.load()
    await panel.finishWrites()
    precondition(panel.hasLegacyClips && panel.clips.map(\.id) == [other.id] && requests.isEmpty)
    let unlimited = (panel.retentionDays, panel.limits)
    panel.record(other)
    try panel.setRetentionDays(30, now: other.date)
    panel.load(migratingWith: unlimited)
    await panel.finishWrites()
    precondition(panel.retentionDays == 30 && panel.error != nil && requests.isEmpty)
    expectEqual(try store.hasLegacyClips(), true)
    try panel.setRetentionDays(0)
    try panel.setLimits(ClipboardLimits(count: 100))
    panel.load(migratingWith: unlimited)
    await panel.finishWrites()
    precondition(panel.error != nil && requests.isEmpty)
    expectEqual(try store.hasLegacyClips(), true)
    try panel.setLimits(ClipboardLimits())
    panel.load(migratingWith: unlimited)
    await panel.finishWrites()
    let intact = panel.clips
    let remaining = try store.hasLegacyClips()
    precondition(!remaining && !panel.hasLegacyClips && panel.error == nil && Set(intact.map(\.id)) == [clip.id, other.id])
    precondition(intact.first(where: { $0.id == clip.id })?.date == old.date)
    precondition(requests == ["clipboard"] && Set(localKeys().keys) == ["clipboard"])
    let migrated = try store.modelKey(migrate: true)
    precondition(migrated == token && requests == ["clipboard", "model"] && Set(localKeys().keys) == ["clipboard", "model"])
    legacy.removeAll()
    requests.removeAll()
    store = try reopen()
    let restored = try store.loadClips(migrate: true)
    let restoredKey = try store.modelKey(migrate: true)
    precondition(Set(restored.map(\.id)) == [clip.id, other.id] && restoredKey == token && requests.isEmpty)
    precondition(restored.allSatisfy { $0.sameContent(as: clip) })
    expectEqual(try store.get("clipboard_retention_days"), "0")
    try store.set("clipboard_retention_days", "30")
    try store.removeClips([other.id])

    var header = try store.loadHeaders()[0]
    header.pinned = false
    header.date = Date(timeIntervalSince1970: 1_800_000_000)
    try store.updatePin(header)
    precondition(sqlite3_exec(db, "DELETE FROM clipboard_summary", nil, nil, nil) == SQLITE_OK)
    let repaired = try reopen().loadClips()
    precondition(repaired.first?.date == header.date && repaired.first?.pinned == false)

    let trigger = """
        CREATE TRIGGER fail_model BEFORE UPDATE ON settings WHEN OLD.key='model_key'
        BEGIN SELECT RAISE(ABORT, 'rollback'); END;
        CREATE TRIGGER fail_clip BEFORE DELETE ON clipboard
        BEGIN SELECT RAISE(ABORT, 'rollback'); END;
        """
    precondition(sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK)
    mustFail { try store.removeClips([clip.id], retentionDays: 1) }
    mustFail { try store.removeClips([clip.id], limits: ClipboardLimits(count: 100, mebibytes: 64)) }
    expectEqual(try store.get("clipboard_max_count"), "0")
    expectEqual(try store.get("clipboard_max_mib"), "0")
    mustFail { try store.set("clipboard_missing_setting", "1") }
    mustFail { try store.set("scope\0extra", "1") }
    let oldFolders = try store.indexFolders()
    precondition(sqlite3_exec(db, "DELETE FROM settings WHERE key='file_exclusions'", nil, nil, nil) == SQLITE_OK)
    mustFail { try store.save(IndexFolders(roots: ["/different"], excluded: [])) }
    expectEqual(try reopen().indexFolders(), oldFolders)
    let retention = try reopen().get("clipboard_retention_days")
    precondition(retention == "30")
    mustFail { try store.saveClip(other, removing: [clip.id]) }
    let kept = try reopen().loadClips()
    precondition(kept.count == 1 && kept[0].id == clip.id)
    mustFail { try store.saveSource(id: ModelSource.original, title: "other", url: "https://other.invalid", key: "") }
    let oldURL = try store.get("model_url")
    let oldName = try store.get("model_source_name")
    let oldKey = try store.modelKey()
    precondition(oldURL == url && oldName == "local" && oldKey == token)
    precondition(sqlite3_exec(db, "DROP TRIGGER fail_model; DROP TRIGGER fail_clip", nil, nil, nil) == SQLITE_OK)
    try store.saveSource(id: ModelSource.original, title: "local", url: url, key: "")
    try store.removeClips([UUID(), clip.id])
    let empty = try reopen().loadClips()
    let cleared = try store.modelKey()
    precondition(empty.isEmpty && cleared.isEmpty && requests.isEmpty)

    try store.saveSource(id: ModelSource.original, title: "local", url: url, key: token)
    precondition(sqlite3_exec(db, "DELETE FROM local_keys WHERE account='model'", nil, nil, nil) == SQLITE_OK)
    let replacement = UUID().uuidString
    try store.saveSource(id: ModelSource.original, title: "local", url: url, key: replacement, replacingLegacy: true)
    let replaced = try reopen().modelKey()
    precondition(replaced == replacement && requests.isEmpty)
    mustFail { try store.saveSource(id: ModelSource.original, title: "stale", url: url, key: "", replacingLegacy: true) }
}
