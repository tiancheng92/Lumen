import AppKit
import os

extension ClipboardHistory {
    func recordAndWait(_ clip: Clip) async throws {
        record(clip)
        await finishWrites()
        if let error { throw LumenError(error) }
    }
}

@MainActor func waitForSearch(_ history: ClipboardHistory) async throws {
    await history.finishWrites()
    let deadline = Date().addingTimeInterval(30)
    while history.searching && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!history.searching && history.error == nil)
}

@MainActor func testClipboardHistory(directory: URL) async throws {
    try await testPendingClipboardWrites(directory: directory)
    for text in ["A\0B", "é", "e\u{301}", "ガイド", "한글", "İ ΣΟΣ", String(repeating: "接e\u{301}", count: 1024)] {
        expectEqual(Clip.normalizedBytes(text, lowercase: false), Data(text.precomposedStringWithCanonicalMapping.utf8))
        expectEqual(Clip.normalizedBytes(text, lowercase: true), Data(text.lowercased().precomposedStringWithCanonicalMapping.utf8))
    }
    let root = directory.appendingPathComponent(UUID().uuidString)
    let board = NSPasteboard.withUniqueName()
    defer {
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: root)
    }
    func openStore() throws -> Store { try Store(directory: root) { _ in preconditionFailure("Unexpected Keychain request") } }
    var timestamp = Date().addingTimeInterval(-3600)
    func fixture(_ text: String, from source: String = "Lumen Tests") -> Clip {
        board.clearContents()
        precondition(board.setString(text, forType: .string))
        var clip = Clip.read(from: board, source: source, bundleID: "local.lumen.tests")!
        timestamp.addTimeInterval(1)
        clip.date = timestamp
        return clip
    }

    let store = try openStore()
    let history = try ClipboardHistory(store: store, board: board)
    await history.finishWrites()
    precondition(!history.enabled && history.style == .list)
    precondition(history.retentionDays == 30 && history.pollInterval == nil)
    _ = fixture("before enabling")
    try history.setEnabled(true)
    precondition(history.pollInterval == 0.3)
    history.poll()
    precondition(history.clips.isEmpty && history.error == nil)
    var session = SessionActivity()
    history.sessionActive = session.update(SessionActivity.locked)
    precondition(!session.update(NSWorkspace.screensDidSleepNotification))
    precondition(!session.update(NSWorkspace.willSleepNotification))
    precondition(!session.update(NSWorkspace.didWakeNotification))
    history.sessionActive = session.update(NSWorkspace.screensDidWakeNotification)
    precondition(history.pollInterval == nil)
    _ = fixture("inactive session")
    history.poll()
    precondition(!session.update(NSWorkspace.sessionDidResignActiveNotification))
    precondition(!session.update(SessionActivity.unlocked))
    history.sessionActive = session.update(NSWorkspace.sessionDidBecomeActiveNotification)
    history.poll()
    precondition(history.pollInterval == 0.3 && history.clips.isEmpty)
    for text in ["café", "ガイド", "한글"] {
        let nfd = text.decomposedStringWithCanonicalMapping
        let item = fixture(nfd)
        try await history.recordAndWait(item)
        history.query = "missing"
        try await waitForSearch(history)
        history.query = text
        try await waitForSearch(history)
        expectEqual(history.resultIDs, [item.id])
        history.query = nfd + " Lumen"
        try await waitForSearch(history)
        expectEqual(history.resultIDs, [item.id])
        history.query = ""
        expectEqual(try history.fullClip(item.id).text.utf8.elementsEqual(nfd.utf8), true)
        try await history.recordAndWait(fixture(text))
        expectEqual(history.clips.count, 1)
        history.query = nfd
        try await waitForSearch(history)
        expectEqual(history.resultCount, 1)
        history.query = ""
        try history.clear()
        await history.finishWrites()
    }
    let sample = " 模拟字段\n"
    try history.copySensitive(sample)
    let firstVersion = board.changeCount
    precondition(board.string(forType: .string) == sample)
    precondition(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
    precondition(board.types?.contains(.init("org.nspasteboard.TransientType")) == true)
    precondition(Clip.read(from: board, source: "Lumen Tests", bundleID: nil) == nil)
    do {
        _ = try history.redactionInput()
        preconditionFailure("Protected text reached the redaction editor")
    } catch is LumenError {}
    precondition(board.changeCount == firstVersion)
    history.poll()
    precondition(history.clips.isEmpty)
    do {
        try history.copySensitive("")
        preconditionFailure("Empty fields must not replace the clipboard")
    } catch is LumenError {}
    precondition(board.changeCount == firstVersion)
    try history.copySensitive("second")
    history.clearSensitive(ifCurrent: firstVersion)
    precondition(board.string(forType: .string) == "second")
    try history.copyRedacted("second")
    precondition(Clip.read(from: board, source: "Lumen Tests", bundleID: nil) == nil)
    history.clearSensitive(ifCurrent: board.changeCount)
    precondition(board.string(forType: .string) == nil)
    try history.copySensitive(sample)
    _ = fixture("ordinary")
    history.clearSensitive()
    precondition(board.string(forType: .string) == "ordinary")
    expectEqual(try history.redactionInput(), "ordinary")
    board.setString("com.bitwarden.desktop", forType: .init("org.nspasteboard.source"))
    do {
        _ = try history.redactionInput()
        preconditionFailure("Password manager origin was ignored")
    } catch is LumenError {}
    let large = fixture(String(repeating: "x", count: 1_048_577))
    let largeVersion = board.changeCount
    do {
        _ = try history.redactionInput()
        preconditionFailure("Oversized clipboard loaded into redaction editor")
    } catch is LumenError {}
    do {
        _ = try await PrivacyRedactor.process(large.text)
        preconditionFailure("Oversized text redacted")
    } catch is LumenError {}
    precondition(board.changeCount == largeVersion)
    let redacted = try await PrivacyRedactor.process("hello@example.org")
    try history.copyRedacted(redacted.output)
    expectEqual(board.string(forType: .string), "[EMAIL]")
    try history.setStyle(.cards)
    let first = fixture("流光一闪")
    try await history.recordAndWait(first)
    try history.pin(ClipSummary(first))
    let earlier = fixture("保留早期记录")
    try await history.recordAndWait(earlier)
    let duplicate = fixture(first.text, from: "Updated Source")
    try await history.recordAndWait(duplicate)
    precondition(history.clips.count == 2 && history.clips[0].pinned && history.clips[0].id == duplicate.id)
    let email = fixture("hello@example.org")
    let color = fixture("#FFAABB")
    try await history.recordAndWait(email)
    try await history.recordAndWait(color)
    let expected = [duplicate.id, color.id, email.id, earlier.id]
    precondition(history.clips.map(\.id) == expected)

    try history.setEnabled(false)
    _ = fixture("while paused")
    history.poll()
    try history.setEnabled(true)
    history.poll()
    precondition(history.clips.map(\.id) == expected && history.error == nil)

    let restored = try ClipboardHistory(store: openStore(), board: board)
    restored.load()
    await restored.finishWrites()
    precondition(restored.enabled && restored.style == .cards && restored.clips.map(\.id) == expected)
    restored.pinnedOnly = true
    restored.query = "Lumen"
    try await waitForSearch(restored)
    precondition(restored.results.isEmpty)
    restored.query += " Tests"
    precondition(!restored.searching && restored.results.isEmpty)
    restored.pinnedOnly = false
    try await waitForSearch(restored)
    precondition(restored.resultIDs == [color.id, email.id, earlier.id])
    restored.pinnedOnly = true
    restored.query = "  UPDATED 流光 "
    try await waitForSearch(restored)
    precondition(restored.results.map(\.id) == [duplicate.id])
    restored.kind = .email
    try await waitForSearch(restored)
    precondition(restored.results.isEmpty && restored.selected == nil)
    restored.pinnedOnly = false
    restored.query = "EXAMPLE"
    try await waitForSearch(restored)
    precondition(restored.results.map(\.id) == [email.id])
    restored.query = " example "
    precondition(!restored.searching && restored.selected?.id == email.id)
    restored.query = String(repeating: "EXAMPLE　hello ", count: 1024)
    try await waitForSearch(restored)
    precondition(restored.resultIDs == [email.id])
    restored.query = String(repeating: "z", count: 1_048_576)
    try await waitForSearch(restored)
    precondition(restored.resultIDs.isEmpty)
    restored.query = "unrelated"
    restored.query = "upd"
    restored.query = "UPDATED "
    restored.pinnedOnly = true
    try await waitForSearch(restored)
    precondition(restored.resultIDs.isEmpty)
    restored.kind = nil
    try await waitForSearch(restored)
    precondition(restored.resultIDs == [duplicate.id])
    restored.pinnedOnly = false
    restored.query = ""
    try await waitForSearch(restored)
    let visible = restored.selectedID
    restored.query = "example"
    precondition(restored.searching && restored.resultIDs == expected && restored.displayedSelection?.id == visible)
    restored.move(1)
    precondition(restored.selectedID == visible && restored.selected == nil && restored.result(at: 0) == nil)
    restored.query = "not in the clipboard"
    try await waitForSearch(restored)
    restored.query += " either"
    precondition(!restored.searching && restored.results.isEmpty && restored.selected == nil)
    for (term, ids) in [("Lumen", [color.id, email.id, earlier.id]),
                        ("Lumen 测试", []), ("lumen", [color.id, email.id, earlier.id]),
                        ("LUMEN 早期", [earlier.id]), ("流光", [duplicate.id]),
                        ("流光\0末尾", []), ("\0流光", [])] {
        restored.query = term
        try await waitForSearch(restored)
        precondition(restored.resultIDs == ids)
    }
    restored.query = ""
    restored.move(-1)
    precondition(restored.selectedID == earlier.id)
    restored.move(-1)
    precondition(restored.selectedID == email.id)
    precondition(restored.copy(ClipSummary(email), plain: true) && board.string(forType: .string) == email.text)
    restored.poll()
    precondition(restored.clips.map(\.id) == expected)

    try restored.delete(ClipSummary(earlier))
    precondition(restored.selectedID == email.id)
    try restored.delete(ClipSummary(email))
    precondition(restored.selectedID == color.id)
    try restored.clear()
    precondition(restored.cleaning && restored.pending != nil && !restored.clips.isEmpty)
    await restored.finishWrites()
    precondition(!restored.cleaning && restored.error == nil && restored.store.searchReader == nil)
    precondition(restored.clips.isEmpty && restored.results.isEmpty && restored.selected == nil)
    try restored.setEnabled(false)
    let reopened = try ClipboardHistory(store: openStore(), board: board)
    reopened.load()
    await reopened.finishWrites()
    precondition(!reopened.enabled && reopened.clips.isEmpty && reopened.error == nil)

    precondition(ClipboardHistory.retentionOptions == [0, 1, 7, 14, 30, 31, 90, 365] && reopened.retentionDays == 30)
    timestamp = Date(timeIntervalSince1970: 1000)
    let pinned = fixture("保留置顶")
    try await reopened.recordAndWait(pinned)
    try reopened.pin(ClipSummary(pinned))
    for days in ClipboardHistory.retentionOptions.dropFirst() {
        try reopened.setRetentionDays(0)
        let due = fixture("到期"), later = fixture("晚一秒到期")
        try await reopened.recordAndWait(due)
        try await reopened.recordAndWait(later)
        let boundary = due.date.addingTimeInterval(Double(days) * 86_400)
        reopened.removeExpired(now: boundary.addingTimeInterval(1))
        precondition(reopened.pending == nil && reopened.clips.count == 3)
        let expired = reopened.expiredIDs(after: days, now: boundary)
        expectEqual(expired, [due.id])
        do {
            try reopened.setRetentionDays(days, confirming: expired, now: boundary.addingTimeInterval(1))
            preconditionFailure("Expired history changed during confirmation")
        } catch is LumenError {}
        expectEqual(reopened.clips.count, 3)
        expectEqual(try reopened.store.get("clipboard_retention_days"), "0")
        try reopened.setRetentionDays(days, confirming: expired, now: boundary)
        precondition(reopened.cleaning && reopened.retentionDays == 0)
        await reopened.finishWrites()
        precondition(reopened.clips.map(\.id) == [pinned.id, later.id])
        reopened.removeExpired(now: boundary.addingTimeInterval(1))
        precondition(reopened.cleaning)
        await reopened.finishWrites()
        precondition(reopened.clips.map(\.id) == [pinned.id] && reopened.results.map(\.id) == [pinned.id])
    }
    do {
        try reopened.setRetentionDays(2)
        preconditionFailure("Unsupported retention interval")
    } catch {}
    let persisted = try openStore().get("clipboard_retention_days")
    precondition(reopened.retentionDays == 365 && persisted == "365")

    // The app may restart while recording is paused and the panel is never opened.
    try openStore().saveClip(fixture("退出期间过期"))
    let paused = try ClipboardHistory(store: openStore(), board: board)
    await paused.finishWrites()
    let retained = try openStore().loadClips()
    precondition(!paused.enabled && paused.retentionDays == 365 && paused.error == nil)
    precondition(paused.pollInterval == nil)
    precondition(retained.map(\.id) == [pinned.id])

    try paused.setRetentionDays(30)
    let unpinned = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
    var recent = fixture("置顶之后复制")
    recent.date = unpinned.addingTimeInterval(-1)
    try await paused.recordAndWait(recent)
    try paused.pin(ClipSummary(retained[0]), now: unpinned)
    precondition(paused.pollInterval == 60 && paused.selected?.date == unpinned)
    precondition(paused.resultIDs == [pinned.id, recent.id])
    let afterRestart = try ClipboardHistory(store: openStore(), board: board)
    await afterRestart.finishWrites()
    let original = try afterRestart.fullClip(pinned.id)
    precondition(original.date == unpinned && !original.pinned && original.text == pinned.text)
    precondition(afterRestart.selected?.date == unpinned && afterRestart.clips.first?.date == unpinned)
    let version = board.changeCount
    let deadline = unpinned.addingTimeInterval(30 * 86_400)
    paused.removeExpired(now: deadline.addingTimeInterval(-1))
    await paused.finishWrites()
    precondition(paused.clips.count == 1)
    paused.poll(now: deadline)
    await paused.finishWrites()
    precondition(paused.clips.isEmpty && board.changeCount == version)
    try paused.setRetentionDays(0)
    await paused.finishWrites()
    precondition(paused.pollInterval == nil)
    let old = fixture("永不清理")
    try await paused.recordAndWait(old)
    let unlimited = try ClipboardHistory(store: openStore(), board: board)
    unlimited.load()
    await unlimited.finishWrites()
    unlimited.poll(now: .distantFuture)
    precondition(unlimited.retentionDays == 0 && unlimited.selected?.id == old.id)

    let count = 103
    let tail = "尾部唯一检索词"
    do {
        let batch = try ClipboardHistory(store: openStore(), board: board)
        batch.load()
        let body = String(repeating: "x", count: 640 * 1024)
        for index in 0..<count {
            try await batch.recordAndWait(autoreleasepool { fixture("\(index)-\(body)\(index == 0 ? tail : "")") })
        }
        precondition(batch.clips.count == count + 1 && batch.clips.last?.id == old.id)
        precondition(batch.clips.reduce(0) { $0 + $1.byteCount } > 64 * 1024 * 1024)
    }
    let reloaded = try ClipboardHistory(store: openStore(), board: board)
    reloaded.load()
    await reloaded.finishWrites()
    precondition(reloaded.clips.count == count + 1 && reloaded.clips.last?.id == old.id)
    let firstPage = reloaded.results.count
    precondition((1...70).contains(firstPage) && reloaded.resultCount == count + 1)
    reloaded.loadMore(ifNear: reloaded.results.last!.id)
    precondition(reloaded.results.count > firstPage && reloaded.result(at: firstPage)?.id == reloaded.clips[firstPage].id)

    reloaded.query = old.text
    try await waitForSearch(reloaded)
    precondition(reloaded.resultCount == 1 && reloaded.selected?.id == old.id)
    reloaded.query = tail
    try await waitForSearch(reloaded)
    precondition(reloaded.resultCount == 1 && reloaded.selected?.id == reloaded.clips[count - 1].id)
    let summary = reloaded.selected!
    precondition(summary.text.count <= 260 && !summary.text.contains(tail))
    let full = try reloaded.fullClip(summary.id)
    let preview = try await reloaded.store.clipReader().previewText(summary.id)
    precondition(preview == full.text)
    precondition(full.text.hasPrefix("0-") && full.text.hasSuffix(tail) && full.text.utf8.count == 640 * 1024 + 2 + tail.utf8.count)
    precondition(reloaded.copy(summary, plain: true) && board.string(forType: .string) == full.text)

    let limited = ClipboardLimits(count: 100, mebibytes: 64)
    let pinnedID = reloaded.clips.last!.id
    try reloaded.pin(reloaded.store.summary(pinnedID))
    let overflow = limited.excess(in: reloaded.clips)
    expectEqual(overflow.count, 3)
    expectEqual(ClipboardLimits(mebibytes: 64).excess(in: reloaded.clips).count, 1)
    do {
        try reloaded.setLimits(limited)
        preconditionFailure("Trimming without confirming failed to throw")
    } catch is LumenError {}
    precondition(!reloaded.limits.active && reloaded.clips.count == count + 1)
    try reloaded.setLimits(limited, confirming: overflow)
    precondition(reloaded.cleaning && !reloaded.limits.active)
    await reloaded.finishWrites()
    precondition(!reloaded.cleaning && reloaded.limits == limited)
    precondition(reloaded.clips.count == 101 && reloaded.clips.first?.id == pinnedID)
    let newest = fixture("newest item")
    try await reloaded.recordAndWait(newest)
    expectEqual(reloaded.clips.count, 101)
    let newCopy = fixture("newest item")
    try await reloaded.recordAndWait(newCopy)
    expectEqual(reloaded.clips.count, 101)
    try reloaded.pin(reloaded.store.summary(pinnedID))
    expectEqual(reloaded.clips.count, 100)
    precondition(reloaded.clips.contains { $0.id == pinnedID && !$0.pinned })
    let capped = try ClipboardHistory(store: openStore(), board: board, browsing: false)
    await capped.finishWrites()
    expectEqual(capped.limits, limited)
    expectEqual(capped.clips.count, 100)
    precondition(capped.store.databaseBytes > 0)
    try capped.setLimits(ClipboardLimits())
    await capped.finishWrites()
    let reader = try capped.store.clipReader(search: true)
    let same = try capped.store.clipReader(search: true)
    let previewReader = try capped.store.clipReader()
    precondition(reader === same && reader !== previewReader)
    let known = try await reader.matches("newest", within: nil)
    expectEqual(known, [newCopy.id])
    let next = fixture("another newest result")
    try await capped.recordAndWait(next)
    expectEqual(try await reader.matches("newest", within: nil), [next.id, newCopy.id])
    try capped.delete(ClipSummary(newCopy))
    expectEqual(try await reader.matches("newest", within: nil), [next.id])
    let writer = try openStore()
    let added = fixture("distinctive external record")
    try writer.saveClip(added)
    expectEqual(try await reader.matches("distinctive", within: nil), [added.id])
    try writer.set("scope", "2")
    expectEqual(try await reader.matches("distinctive", within: nil), [added.id])
    try writer.removeClips([added.id])
    expectEqual(try await reader.matches("distinctive", within: nil), [])
    // Deleting the newest row and inserting a new clip can reuse SQLite's max rowid.
    let reused = fixture("reused rowid payload")
    try writer.saveClip(reused)
    expectEqual(try await reader.matches("distinctive", within: nil), [])
    expectEqual(try await reader.matches("reused", within: nil), [reused.id])
    try writer.removeClips([reused.id])
    capped.openPanel()
    capped.query = "newest"
    try await waitForSearch(capped)
    expectEqual(capped.resultIDs, [next.id])
    capped.closePanel()
    precondition(capped.results.isEmpty && capped.query.isEmpty && capped.store.searchReader === reader)
    try await capped.recordAndWait(added)
    capped.openPanel()
    capped.query = "distinctive"
    try await waitForSearch(capped)
    expectEqual(capped.resultIDs, [added.id])
    precondition(capped.store.searchReader === reader)
    capped.sessionActive = false
    precondition(capped.store.searchReader == nil && capped.results.isEmpty && !capped.searching)
    capped.sessionActive = true
    try await waitForSearch(capped)
    expectEqual(capped.resultIDs, [added.id])
    precondition(capped.store.searchReader !== reader)
    print("Clipboard quotas, pins, confirmation, independent readers and cache invalidation OK")
}

@MainActor private func testPendingClipboardWrites(directory: URL) async throws {
    let root = directory.appendingPathComponent(UUID().uuidString)
    let board = NSPasteboard.withUniqueName()
    defer {
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: root)
    }
    func copy(_ text: String) {
        board.clearContents()
        precondition(board.setString(text, forType: .string))
    }
    let store = try Store(directory: root)
    try store.set("clipboard_enabled", "1")
    copy("before launch")
    let first = Clip.read(from: board, source: "Fixture", bundleID: nil)!
    try store.saveClip(first)
    let history = try ClipboardHistory(store: store, board: board, browsing: false)
    precondition(history.loading)
    history.openPanel()
    history.query = "before"
    copy("during startup")
    history.poll()
    try await waitForSearch(history)
    expectEqual(history.resultIDs, [first.id])
    expectEqual(history.clips.count, 2)
    history.query = ""

    // No suspension between these operations: each action must use the previous write's result.
    let large = String(repeating: "a", count: 2 * 1024 * 1024)
    copy(large)
    history.poll()
    try history.pin(ClipSummary(first))
    copy(first.text)
    history.poll()
    await history.finishWrites()
    precondition(history.error == nil && history.clips.count == 3)
    precondition(history.clips[0].pinned && history.clips[0].id != first.id)
    expectEqual(try history.fullClip(history.clips[0].id).text, first.text)
    expectEqual(try history.fullClip(history.clips[1].id).text.utf8.count, large.utf8.count)

    copy(large + "x")
    history.poll()
    copy("before clear")
    history.poll()
    try history.clear()
    copy("after clear")
    history.poll()
    history.sessionActive = false
    copy("locked")
    history.poll()
    history.sessionActive = true
    history.poll()
    try history.setEnabled(false)
    copy("paused")
    history.poll()
    try history.setEnabled(true)
    history.poll()
    await history.finishWrites()
    let persisted = try Store(directory: root).loadClips()
    expectEqual(persisted.map(\.text), ["after clear"])
    expectEqual(history.clips.map(\.id), persisted.map(\.id))
    precondition(history.error == nil && !history.loading)

    let confirmed = history.expiredIDs(after: 1, now: .distantFuture)
    copy("arrived before confirmation")
    history.poll()
    try history.setRetentionDays(1, confirming: confirmed, now: .distantFuture)
    await history.finishWrites()
    precondition(history.error != nil && !history.cleaning && history.retentionDays == 30)
    expectEqual(try store.get("clipboard_retention_days"), "30")
    expectEqual(try store.loadClips().count, 2)

    // Automatic expiration must neither clear unrelated errors nor flicker cleaning while idle writes run.
    let preservedError = history.error
    history.removeExpired(now: Date(timeIntervalSince1970: 0))
    precondition(!history.cleaning)
    history.removeExpired(now: .distantFuture)
    await history.finishWrites()
    precondition(history.clips.isEmpty && history.error == preservedError)

    // Idle polling backs off after inactivity and snaps back on input or new copies.
    let simulatedIdle = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
    let idleBoard = NSPasteboard.withUniqueName()
    defer { idleBoard.releaseGlobally() }
    let idleHistory = try ClipboardHistory(store: store, board: idleBoard, browsing: false,
                                           idleSeconds: { simulatedIdle.withLock { $0 } })
    await idleHistory.finishWrites()
    precondition(idleHistory.pollInterval == 0.3)
    simulatedIdle.withLock { $0 = 20 }
    idleHistory.poll(monotonic: .now + .seconds(20))
    precondition(idleHistory.pollInterval == 1.5)
    simulatedIdle.withLock { $0 = 0 }
    idleHistory.poll(monotonic: .now + .seconds(21))
    precondition(idleHistory.pollInterval == 0.3)
}
