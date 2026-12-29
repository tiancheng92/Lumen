import AppKit
import SQLite3

@MainActor func testLazyClipboard(directory: URL, png: Data) async throws {
    let root = directory.appendingPathComponent(UUID().uuidString)
    let board = NSPasteboard.withUniqueName()
    var db: OpaquePointer?
    defer {
        sqlite3_close(db)
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: root)
    }
    func open() throws -> Store {
        try Store(directory: root) { _ in preconditionFailure("Unexpected Keychain request") }
    }
    func exec(_ sql: String) {
        precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }
    func searchRevision() -> Int64 {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        precondition(sqlite3_prepare_v2(db, "SELECT revision FROM clipboard_search_revision", -1, &statement, nil) == SQLITE_OK)
        precondition(sqlite3_step(statement) == SQLITE_ROW)
        return sqlite3_column_int64(statement, 0)
    }

    let store = try open()
    board.setData(png, forType: .png)
    var image = Clip.read(from: board, source: "Lazy test", bundleID: nil)!
    image.date = Date(timeIntervalSince1970: 100)
    try store.saveClip(image)
    precondition(sqlite3_open(root.appendingPathComponent("Lumen.sqlite3").path, &db) == SQLITE_OK)
    // Recreate the pre-index format, then complete OCR and pin without rewriting the original.
    exec("DROP TABLE clipboard_index; DROP TABLE clipboard_search; DROP TABLE clipboard_summary")
    let migrated = try open()
    var header = try migrated.loadHeaders()[0]
    let reader = try migrated.clipReader(search: true)
    let before = searchRevision()
    expectEqual(try await reader.matches("识别文字", within: nil), [])
    header.extraction = nil
    image.extractedText = "已保存的识别文字"
    try migrated.updateExtraction(image, header: header)
    expectEqual(try await reader.matches("识别文字", within: nil), [image.id])
    let after = searchRevision()
    precondition(after > before)
    header.pinned = true
    try migrated.updatePin(header)
    try store.set("scope", "2")
    expectEqual(searchRevision(), after)
    exec("DELETE FROM clipboard_search")
    precondition(searchRevision() > after)
    let rebuilt = try ClipboardHistory(store: open(), board: board)
    rebuilt.load()
    await rebuilt.finishWrites()
    precondition(rebuilt.selected?.pinned == true && rebuilt.selected?.searchDetails == image.extractedText)
    let thumbnail = await rebuilt.thumbnail(for: image.id, maxPixelSize: 96)
    precondition(thumbnail?.width == 96)
    // Cached thumbnails survive without re-reading the DB until cleared on session lock.
    let cachedThumbnail = await rebuilt.thumbnail(for: image.id, maxPixelSize: 96)
    precondition(cachedThumbnail === thumbnail)
    rebuilt.sessionActive = false
    rebuilt.sessionActive = true
    let reloadedThumbnail = await rebuilt.thumbnail(for: image.id, maxPixelSize: 96)
    precondition(reloadedThumbnail?.width == 96 && reloadedThumbnail !== thumbnail)
    let renewed = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
    try rebuilt.pin(rebuilt.selected!, now: renewed)
    exec("DELETE FROM clipboard_index")
    let repaired = try open().loadClips()
    precondition(repaired.first?.date == renewed && repaired.first?.pinned == false)
    try rebuilt.pin(rebuilt.selected!)

    // A deliberately unreadable original must not block metadata, search or removal.
    exec("UPDATE clipboard SET payload=zeroblob(length(payload))")
    let history = try ClipboardHistory(store: open(), board: board, browsing: false)
    history.load()
    await history.finishWrites()
    precondition(history.clips.count == 1 && history.results.isEmpty)
    history.openPanel()
    history.query = "missing"
    history.query = "lazy 识别文字"
    try await waitForSearch(history)
    precondition(history.selected?.id == image.id && history.indexingIDs.isEmpty)
    try history.pin(history.selected!, now: renewed)
    try await waitForSearch(history)
    let version = board.changeCount
    precondition(!history.copy(history.selected!, plain: false) && board.changeCount == version)
    history.closePanel()
    precondition(history.query.isEmpty && history.results.isEmpty && history.selected == nil)
    let deadline = renewed.addingTimeInterval(86_400)
    exec("CREATE TRIGGER refuse_delete BEFORE DELETE ON clipboard BEGIN SELECT RAISE(ABORT, 'rollback'); END")
    try history.setRetentionDays(1, confirming: [image.id], now: deadline)
    await history.finishWrites()
    precondition(history.error != nil && history.retentionDays == 30 && history.clips.count == 1)
    expectEqual(try store.get("clipboard_retention_days"), "30")
    exec("DROP TRIGGER refuse_delete")
    try history.setRetentionDays(1)
    await history.finishWrites()
    precondition(history.error == nil && history.retentionDays == 1)
    precondition(history.clips.count == 1 && history.clips[0].date == renewed)
    history.removeExpired(now: deadline)
    await history.finishWrites()
    precondition(history.clips.isEmpty && history.results.isEmpty)
    for table in ["clipboard", "clipboard_index", "clipboard_summary", "clipboard_search"] {
        var statement: OpaquePointer?
        precondition(sqlite3_prepare_v2(db, "SELECT 1 FROM \(table) LIMIT 1", -1, &statement, nil) == SQLITE_OK)
        precondition(sqlite3_step(statement) == SQLITE_DONE)
        sqlite3_finalize(statement)
    }

    // A type-scoped search must not decrypt unrelated records.
    try await history.recordAndWait(image)
    board.clearContents()
    precondition(board.setString("person@example.org", forType: .string))
    let email = Clip.read(from: board, source: "Lazy test", bundleID: nil)!
    try await history.recordAndWait(email)
    exec("UPDATE clipboard_search SET payload=zeroblob(length(payload)) WHERE id='\(image.id.uuidString)'")
    history.openPanel()
    history.query = "lazy"
    history.kind = .email
    try await waitForSearch(history)
    precondition(history.resultIDs == [email.id])
    history.query += " example"
    try await waitForSearch(history)
    precondition(history.resultIDs == [email.id])
}
