import AppKit
import ImageIO
import Observation
import os

enum ClipboardStyle: String, CaseIterable { case list, cards }

struct ClipboardLimits: Equatable {
    static let counts = [0, 100, 500, 1000, 5000, 10000, 50000, 100000]
    static let sizes = [0, 64, 256, 512, 1024, 2048, 5120]
    var count = 0
    var mebibytes = 0

    var active: Bool { count > 0 || mebibytes > 0 }

    // The new copy or newly unpinned entry is kept first. The rest are newest first.
    func excess(in clips: [ClipHeader], keeping latest: ClipHeader? = nil, replacing duplicates: Set<UUID> = []) -> [UUID] {
        guard active else { return [] }
        var remaining = count > 0 ? count : Int.max
        var bytes = mebibytes > 0 ? mebibytes * 1024 * 1024 : Int.max
        if let latest, !latest.pinned {
            remaining -= 1
            bytes -= latest.byteCount
        }
        var removed = [UUID]()
        for clip in clips where !clip.pinned && !duplicates.contains(clip.id) {
            if remaining == 0 || clip.byteCount > bytes {
                remaining = 0
                removed.append(clip.id)
            } else {
                remaining -= 1
                bytes -= clip.byteCount
            }
        }
        return removed
    }
}

private extension ClipHeader {
    func precedes(_ other: Self) -> Bool {
        pinned != other.pinned ? pinned : date > other.date
    }
}

@MainActor @Observable
final class ClipboardHistory {
    static let retentionOptions = [0, 1, 7, 14, 30, 31, 90, 365]
    private(set) var retentionDays: Int
    private(set) var limits: ClipboardLimits
    @ObservationIgnored private var nextCleanup = Date.distantPast
    let store: Store
    private let board: NSPasteboard
    private var change: Int?
    @ObservationIgnored private var sensitiveChange: Int?
    private var loaded = false
    private(set) var loading = false
    private var cleanups = 0
    var cleaning: Bool { cleanups > 0 }
    @ObservationIgnored private(set) var pending: Task<Void, Never>?
    @ObservationIgnored private var queued = 0
    @ObservationIgnored private var queuedBytes = 0
    private(set) var hasLegacyClips = false
    private var workers: [Clip.Extraction: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var failed = Set<UUID>()
    var indexingIDs: [UUID] { workers.values.map(\.id) }
    private(set) var enabled: Bool
    private(set) var style: ClipboardStyle
    private(set) var clips: [ClipHeader] = []
    private(set) var results: [ClipSummary] = []
    private(set) var resultOffset = 0
    private(set) var resultIDs: [UUID] = []
    var resultCount: Int { resultIDs.count }
    private let pageSize = 32
    var initialPageIDs: [UUID] { clips.prefix(pageSize).map(\.id) }
    private let candidateLimit = 256
    private(set) var browsing: Bool
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private let searchExpiry = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private let memoryPressure: DispatchSourceMemoryPressure
    @ObservationIgnored var redactionTask: Task<Void, Never>?
    private(set) var searching = false
    private var idlePolling = false
    @ObservationIgnored private var lastActivity = ContinuousClock.now
    @ObservationIgnored private let idleSeconds: @MainActor () -> TimeInterval
    private let images = ClipboardThumbnails()
    var sessionActive: Bool {
        didSet {
            guard sessionActive != oldValue else { return }
            if sessionActive {
                markActive()
                filter()
            } else {
                redactionTask?.cancel()
                stopSearch()
                store.endClipSearch()
                images.clear()
            }
            guard enabled else { return }
            if sessionActive { change = board.changeCount }
            indexNext()
        }
    }
    var error: String?
    var query = "" { didSet { if query != oldValue { filter(previousQuery: oldValue) } } }
    var kind: ClipKind? { didSet { if kind != oldValue { filter() } } }
    var pinnedOnly = false { didSet { if pinnedOnly != oldValue { filter() } } }
    var selectedID: UUID?
    var selected: ClipSummary? { searching ? nil : displayedSelection }
    var displayedSelection: ClipSummary? {
        guard let selectedID else { return nil }
        return results.first { $0.id == selectedID } ?? (try? store.summary(selectedID))
    }

    private static func systemIdleSeconds() -> TimeInterval {
        guard let any = CGEventType(rawValue: UInt32.max) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    init(store: Store, board: NSPasteboard = .general, browsing: Bool = true, sessionActive: Bool = true,
         idleSeconds: @escaping @MainActor () -> TimeInterval = ClipboardHistory.systemIdleSeconds) throws {
        self.store = store
        self.board = board
        self.browsing = browsing
        self.sessionActive = sessionActive
        self.idleSeconds = idleSeconds
        enabled = try store.get("clipboard_enabled") == "1"
        style = try ClipboardStyle(rawValue: store.get("clipboard_style")) ?? .list
        let days = try Int(store.get("clipboard_retention_days")) ?? 0
        retentionDays = Self.retentionOptions.contains(days) ? days : 0
        let count = try Int(store.get("clipboard_max_count")) ?? 0
        let size = try Int(store.get("clipboard_max_mib")) ?? 0
        limits = ClipboardLimits(count: ClipboardLimits.counts.contains(count) ? count : 0,
                                 mebibytes: ClipboardLimits.sizes.contains(size) ? size : 0)
        memoryPressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        memoryPressure.setEventHandler { [weak self] in
            self?.cancelSearchExpiry()
            self?.store.endClipSearch()
            self?.images.clear()
        }
        memoryPressure.activate()
        if enabled && sessionActive { change = board.changeCount }
        if enabled || retentionDays > 0 || limits.active { load() }
    }

    deinit {
        memoryPressure.cancel()
        searchExpiry.withLock { $0?.cancel(); $0 = nil }
    }

    private func cancelSearchExpiry() {
        searchExpiry.withLock { $0?.cancel(); $0 = nil }
    }

    private func markActive() {
        lastActivity = .now
        if idlePolling { idlePolling = false }
    }

    // Enqueue before yielding so a second poll, pin or clear cannot overtake an earlier write.
    private func enqueue(_ work: @escaping @MainActor () async throws -> Void) {
        let previous = pending
        queued += 1
        pending = Task {
            await previous?.value
            do { try await work() }
            catch { self.error = error.localizedDescription }
            queued -= 1
            if queued == 0 { pending = nil }
        }
    }

    private func afterWrites(_ work: @escaping @MainActor () throws -> Void) rethrows {
        if pending == nil { try work() }
        else { enqueue(work) }
    }

    func finishWrites() async {
        while let pending { await pending.value }
    }

    func load(migratingWith confirmed: (days: Int, limits: ClipboardLimits)? = nil) {
        let migrate = confirmed != nil
        guard !loading, !loaded || migrate else { return }
        loading = true
        enqueue { [self] in
            defer { loading = false }
            guard !migrate || sessionActive else { throw LumenError("请在解锁后重新迁移剪贴板历史。") }
            if let confirmed, confirmed.days != retentionDays || confirmed.limits != limits {
                throw LumenError("清理设置已更改，旧记录尚未迁移。请重新确认后再迁移。")
            }
            let key = try migrate && store.hasLegacyClips() ? store.legacyClipboardKey() : nil
            let (headers, legacy) = try await store.clipWriter.perform { db in
                let rows = try db.loadHeaders(migrate: migrate, migrationKey: key)
                return (rows.sorted { $0.precedes($1) }, try db.hasLegacyClips())
            }
            try store.refreshClipboardKey()
            clips = headers
            hasLegacyClips = legacy
            loaded = true
            error = nil
            defer {
                filter()
                indexNext()
            }
            let expired = expiredIDs(after: retentionDays)
            let removed = expired + limits.excess(in: clips, replacing: Set(expired))
            if !removed.isEmpty {
                try await store.clipWriter.perform { try $0.removeClips(removed) }
                discard(removed)
            }
        }
    }

    func setEnabled(_ on: Bool) throws {
        try store.set("clipboard_enabled", on ? "1" : "0")
        enabled = on
        // Never import the previous clipboard, including anything copied while paused.
        change = on ? board.changeCount : nil
        error = nil
        if on {
            markActive()
            failed.removeAll()
            load()
        } else if idlePolling {
            idlePolling = false
        }
        indexNext()
    }

    func setStyle(_ style: ClipboardStyle) throws {
        try store.set("clipboard_style", style.rawValue)
        self.style = style
    }

    func expiredIDs(after days: Int, now: Date = .now) -> [UUID] {
        guard days > 0, let oldest = clips.last, !oldest.pinned else { return [] }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        guard oldest.date <= cutoff else { return [] }
        return clips.compactMap { !$0.pinned && $0.date <= cutoff ? $0.id : nil }
    }

    func setRetentionDays(_ days: Int, confirming ids: [UUID] = [], now: Date = .now) throws {
        guard Self.retentionOptions.contains(days) else { throw LumenError("不支持此清理周期。") }
        if days > 0 { load() }
        try removeBatch(retentionDays: days) { [self] in
            guard days == 0 || loaded else { throw LumenError("无法加载剪贴板历史，清理设置未更改。") }
            guard expiredIDs(after: days, now: now) == ids else {
                throw LumenError("剪贴板历史已变化，请重新确认保留时间。")
            }
            return ids
        }
    }

    func setLimits(_ next: ClipboardLimits, confirming ids: [UUID] = []) throws {
        guard ClipboardLimits.counts.contains(next.count), ClipboardLimits.sizes.contains(next.mebibytes) else {
            throw LumenError("不支持此剪贴板上限。")
        }
        load()
        try removeBatch(limits: next) { [self] in
            guard loaded, next.excess(in: clips) == ids else {
                throw LumenError("剪贴板历史已变化或无法读取，请重新确认上限。")
            }
            return ids
        }
    }

    private func removeBatch(retentionDays days: Int? = nil, limits next: ClipboardLimits? = nil,
                             clearError: Bool = true, automatic: Bool = false,
                             selecting select: @escaping @MainActor () throws -> [UUID]) rethrows {
        // Report stale confirmations immediately when idle, otherwise check after earlier writes.
        let ready = pending == nil ? try select() : nil
        if ready?.isEmpty == true, days == nil, next == nil { return }
        let deferIndicator = automatic && ready == nil
        if !deferIndicator { cleanups += 1 }
        enqueue { [self] in
            var counted = !deferIndicator
            defer { if counted { cleanups -= 1 } }
            let ids = try ready ?? select()
            guard !ids.isEmpty || days != nil || next != nil else { return }
            if !counted {
                cleanups += 1
                counted = true
            }
            try await store.clipWriter.perform {
                try $0.removeClips(ids, retentionDays: days, limits: next)
            }
            if let days { retentionDays = days }
            if let next { limits = next }
            didRemove(ids)
            if clearError { error = nil }
        }
    }

    private func didRemove(_ ids: [UUID]) {
        discard(ids)
        if clips.isEmpty || ids.count > 64 { images.clear() }
        else { images.evict(ids) }
        if !ids.isEmpty { filter(preserveSelection: true) }
        if clips.isEmpty { store.endClipSearch() }
    }

    private func discard(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        cancelIndexing(ids)
        if ids.count == clips.count, clips.elementsEqual(ids, by: { $0.id == $1 }) {
            clips.removeAll()
            return
        }
        let removed = Set(ids)
        clips.removeAll { removed.contains($0.id) }
    }

    func removeExpired(now: Date = .now) {
        guard retentionDays > 0 else { return }
        removeBatch(clearError: false, automatic: true) { [self] in expiredIDs(after: retentionDays, now: now) }
    }

    var pollInterval: TimeInterval? {
        if enabled && sessionActive { return idlePolling ? 1.5 : 0.3 }
        return retentionDays > 0 && clips.last?.pinned == false ? 60 : nil
    }

    func poll(now: Date = .now, monotonic: ContinuousClock.Instant = .now) {
        if retentionDays > 0 && now >= nextCleanup {
            nextCleanup = now.addingTimeInterval(60)
            removeExpired(now: now)
        }
        // Leave the version unconsumed under back pressure, so the next poll retries it.
        guard enabled && sessionActive, queuedBytes <= Clip.byteLimit else { return }
        let version = board.changeCount
        guard change != version else {
            let idle = lastActivity.duration(to: monotonic) >= .seconds(15) && idleSeconds() >= 15
            if idle != idlePolling { idlePolling = idle }
            return
        }
        markActive()
        change = version
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny {
            error = "请在系统设置中允许 Lumen 读取剪贴板"
            return
        }
        let app = NSWorkspace.shared.frontmostApplication
        guard let item = Clip.read(from: board, source: app?.localizedName ?? "未知应用", bundleID: app?.bundleIdentifier),
              board.changeCount == version else { return }
        record(item)
    }

    func record(_ item: Clip) {
        load()
        let bytes = item.byteCount
        queuedBytes += bytes
        enqueue { [self] in
            defer { queuedBytes -= bytes }
            guard loaded else { return }
            let (next, header, removed) = try await store.clipWriter.perform { [clips, limits] db in
                try Self.save(item, in: db, clips: clips, limits: limits)
            }
            try store.refreshClipboardKey()
            discard(removed)
            let index = clips.firstIndex { !$0.precedes(header) } ?? clips.endIndex
            clips.insert(header, at: index)
            error = nil
            if header.extraction != nil { indexNext(fresh: next) }
            filter()
        }
    }

    private nonisolated static func save(_ item: Clip, in store: Store, clips: [ClipHeader],
                                         limits: ClipboardLimits) throws -> (Clip, ClipHeader, [UUID]) {
        var next = item
        var header = ClipHeader(item)
        let duplicates = clips.filter { $0.fingerprint == header.fingerprint }
        let removed = duplicates.map(\.id)
        if !duplicates.isEmpty {
            next.pinned = duplicates.contains(where: \.pinned)
            header.pinned = next.pinned
            if next.kind != .files, header.extraction != nil,
               let cachedID = duplicates.first(where: { $0.extraction == nil })?.id,
               let cached = try store.summary(cachedID).extractedText {
                next.extractedText = cached
                header.extraction = nil
            }
        }
        let excess = limits.excess(in: clips, keeping: header, replacing: Set(removed))
        try store.saveClip(next, header: header, removing: removed.filter { $0 != next.id } + excess)
        return (next, header, removed + excess)
    }

    private func cancelIndexing(_ ids: [UUID]) {
        failed.subtract(ids)
        for worker in workers.values where ids.contains(worker.id) { worker.task.cancel() }
    }

    private func indexNext(fresh: Clip? = nil) {
        guard enabled && sessionActive else {
            for worker in workers.values { worker.task.cancel() }
            return
        }
        // A long PDF must not hold up a new screenshot. Pinning only affects display order.
        for kind in Clip.Extraction.allCases where workers[kind] == nil {
            let pending = clips.lazy.filter { $0.extraction == kind && !self.failed.contains($0.id) }
            guard let header = pending.max(by: { $0.date < $1.date }) else { continue }
            let reader: Store.ClipReader
            do { reader = try store.clipReader() }
            catch { self.error = error.localizedDescription; return }
            let captured = fresh?.id == header.id ? fresh : nil
            let task = Task.detached(priority: .utility) { [weak self] in
                var item: Clip?
                var source = captured
                if source == nil { source = try? await reader.original(header.id) }
                if !Task.isCancelled, var clip = source, let text = try? await clip.extract() {
                    clip.extractedText = text
                    item = clip
                }
                await self?.completeIndexing(kind, item: item)
            }
            workers[kind] = (header.id, task)
        }
    }

    private func completeIndexing(_ kind: Clip.Extraction, item: Clip?) {
        enqueue { [self] in await finishIndexing(kind, item: item) }
    }

    private func finishIndexing(_ kind: Clip.Extraction, item: Clip?) async {
        guard let worker = workers[kind] else { return }
        let id = worker.id
        defer {
            workers[kind] = nil
            indexNext()
        }
        guard enabled, sessionActive, !worker.task.isCancelled, let index = clips.firstIndex(where: { $0.id == id }) else { return }
        do {
            guard var item else { throw LumenError("内容提取失败，恢复记录或重启时将重试。") }
            var header = clips[index]
            item.pinned = header.pinned
            item.date = header.date
            header.extraction = nil
            try await store.clipWriter.perform { [item, header] db in
                try db.updateExtraction(item, header: header)
            }
            clips[index] = header
            if let row = results.firstIndex(where: { $0.id == id }) { results[row] = ClipSummary(item) }
            // Extraction only changes text matches. Keep the current scroll window intact otherwise.
            if browsing, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               self.kind == nil || self.kind == header.kind, !pinnedOnly || header.pinned {
                filter(preserveSelection: true)
            }
        } catch {
            failed.insert(id)
            self.error = error.localizedDescription
        }
    }

    func pin(_ item: ClipSummary, now: Date = .now) throws {
        try afterWrites { [self] in try togglePin(item, now: now) }
    }

    private func togglePin(_ item: ClipSummary, now: Date) throws {
        guard let index = clips.firstIndex(where: { $0.id == item.id }) else { return }
        var header = clips[index]
        header.pinned.toggle()
        if !header.pinned { header.date = now }
        let excess = header.pinned ? [] : limits.excess(in: clips, keeping: header)
        let updated = try store.updatePin(header, removing: excess)
        clips[index] = header
        discard(excess)
        if let row = results.firstIndex(where: { $0.id == item.id }) { results[row] = updated }
        selectedID = item.id
        sortAndFilter(preserveSelection: true)
    }

    func delete(_ item: ClipSummary) throws {
        try afterWrites { [self] in
            let index = resultIDs.firstIndex(of: item.id) ?? 0
            try store.removeClips([item.id])
            didRemove([item.id])
            if !resultIDs.isEmpty { select(min(index, resultIDs.count - 1)) }
        }
    }

    func clear() throws {
        try removeBatch { [self] in
            guard loaded else { throw LumenError("无法加载剪贴板历史，未执行清空操作。") }
            return clips.map(\.id)
        }
    }

    func fullClip(_ id: UUID) throws -> Clip { try store.clip(id) }

    func thumbnail(for id: UUID, maxPixelSize: Int) async -> CGImage? {
        guard let reader = try? store.clipReader() else { return nil }
        return await images.thumbnail(reader, id: id, size: maxPixelSize)
    }

    func copy(_ item: ClipSummary, plain: Bool) -> Bool {
        do {
            guard try fullClip(item.id).write(to: board, plain: plain) else { return false }
            change = board.changeCount
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    var pasteboardVersion: Int { board.changeCount }

    func redactionInput(source: NSRunningApplication? = nil) throws -> String? {
        guard sessionActive else { return nil }
        let version = board.changeCount
        guard board.types?.contains(.string) == true else { return nil }
        guard Clip.readableTypes(from: board, source: source?.localizedName ?? "",
                                 bundleID: source?.bundleIdentifier) != nil else {
            throw LumenError("已跳过受保护的剪贴板内容")
        }
        guard let data = board.data(forType: .string), !data.isEmpty, board.changeCount == version else { return nil }
        try PrivacyRedactor.validateSize(data.count)
        return String(data: data, encoding: .utf8)
    }

    func copyRedacted(_ value: String) throws {
        guard sessionActive, !value.isEmpty else { throw LumenError("无法复制脱敏结果") }
        // A manual paste into the editor may have come from a protected clipboard.
        if board.types?.isEmpty == false, Clip.readableTypes(from: board) == nil {
            try copySensitive(value)
            return
        }
        board.clearContents()
        guard board.setString(value, forType: .string) else { throw LumenError("无法写入脱敏结果") }
    }

    func copySensitive(_ value: String) throws {
        guard !value.isEmpty else { throw LumenError("该字段为空。") }
        let item = NSPasteboardItem()
        let failure = LumenError("无法复制到剪贴板。")
        guard item.setString(value, forType: .string),
              item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) else { throw failure }
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else { throw failure }
        let version = board.changeCount
        change = version
        sensitiveChange = version
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(90))
            self?.clearSensitive(ifCurrent: version)
        }
    }

    func clearSensitive(ifCurrent version: Int? = nil) {
        guard let sensitiveChange, version == nil || version == sensitiveChange else { return }
        self.sensitiveChange = nil
        if board.changeCount == sensitiveChange { board.clearContents() }
    }

    func openPanel() {
        cancelSearchExpiry()
        markActive()
        browsing = false
        load()
        query = ""
        kind = nil
        pinnedOnly = false
        browsing = true
        filter()
    }

    func closePanel() {
        browsing = false
        query = ""
        kind = nil
        pinnedOnly = false
        stopSearch()
        guard sessionActive, store.searchReader != nil || images.hasCachedThumbnails else { return }
        // Reuse only the revision-checked masks and decoded thumbnails across brief panel visits.
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            self?.store.endClipSearch()
            self?.images.clear()
        }
        searchExpiry.withLock { $0?.cancel(); $0 = task }
    }

    private func stopSearch() {
        cancelSearchExpiry()
        searchTask?.cancel()
        searchTask = nil
        searching = false
        clearResults()
    }

    private func sortAndFilter(preserveSelection: Bool = false) {
        clips.sort { $0.precedes($1) }
        filter(preserveSelection: preserveSelection)
    }

    private func filter(preserveSelection: Bool = false, previousQuery: String? = nil) {
        guard browsing, sessionActive else { return }
        let previous = preserveSelection ? selectedID : nil
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // A filter change rebuilds the list. Only typing can reuse a completed result.
        var candidates: [UUID]?
        if let previousQuery, error == nil {
            let prefix = Clip.normalizedBytes(previousQuery.trimmingCharacters(in: .whitespacesAndNewlines), lowercase: true)
            let normalized = Clip.normalizedBytes(term, lowercase: true)
            if normalized == prefix { return }
            if !searching, resultCount < clips.count, resultCount <= candidateLimit, normalized.starts(with: prefix) {
                guard resultCount > 0 else { return }
                candidates = resultIDs
            }
        }
        searchTask?.cancel()
        searchTask = nil
        searching = !term.isEmpty && !clips.isEmpty
        guard searching else { return display(filteredIDs(), previous: previous) }
        if candidates == nil, pinnedOnly || kind != nil {
            let subset = filteredIDs(limit: candidateLimit + 1)
            if subset.count <= candidateLimit { candidates = subset }
        }
        // Keep the last page inert while typing, never after a deletion or a filter change.
        if previousQuery == nil { clearResults() }
        searchTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard let reader = try self?.store.clipReader(search: true) else { return }
                let matches = try await reader.matches(term, within: candidates)
                try Task.checkCancellation()
                guard let self else { return }
                display(candidates?.filter(matches.contains) ?? filteredIDs(matching: matches), previous: previous)
            } catch {
                guard !Task.isCancelled else { return }
                self?.clearResults()
                self?.error = error.localizedDescription
            }
            self?.searching = false
        }
    }

    private func clearResults() {
        resultIDs = []
        results = []
        selectedID = nil
    }

    private func filteredIDs(matching matches: Set<UUID>? = nil, limit: Int = .max) -> [UUID] {
        let kind = kind
        let pinnedOnly = pinnedOnly
        var ids: [UUID] = []
        for clip in clips {
            if pinnedOnly && !clip.pinned { break }
            if let kind, kind != clip.kind { continue }
            if let matches, !matches.contains(clip.id) { continue }
            ids.append(clip.id)
            if ids.count == limit { break }
        }
        return ids
    }

    private func display(_ ids: [UUID], previous: UUID?) {
        resultIDs = ids
        let index = previous.flatMap { resultIDs.firstIndex(of: $0) } ?? 0
        let start = max(0, index - pageSize / 2)
        show(start..<min(start + pageSize, resultCount))
        selectedID = previous.flatMap { id in results.contains { $0.id == id } ? id : nil } ?? results.first?.id
    }

    private func show(_ range: Range<Int>) {
        let existing = Dictionary(uniqueKeysWithValues: results.map { ($0.id, $0) })
        do {
            results = try resultIDs[range].map { try existing[$0] ?? store.summary($0) }
            resultOffset = range.lowerBound
        } catch {
            results = []
            selectedID = nil
            self.error = error.localizedDescription
        }
    }

    // Keep at most three pages, including the overlap needed when scrolling backwards.
    func loadMore(ifNear id: UUID) {
        guard let row = results.firstIndex(where: { $0.id == id }) else {
            guard let index = resultIDs.firstIndex(of: id) else { return }
            let start = max(0, index - pageSize)
            show(start..<min(resultCount, start + 3 * pageSize))
            return
        }
        let end = resultOffset + results.count
        if row >= results.count - 4 && end < resultCount {
            let next = min(end + pageSize, resultCount)
            show(max(0, next - 3 * pageSize)..<next)
        } else if row < 4 && resultOffset > 0 {
            let start = max(0, resultOffset - pageSize)
            show(start..<min(end, start + 3 * pageSize))
        }
    }

    func result(at index: Int) -> ClipSummary? {
        guard !searching, resultIDs.indices.contains(index) else { return nil }
        if results.indices.contains(index - resultOffset) { return results[index - resultOffset] }
        return try? store.summary(resultIDs[index])
    }

    private func select(_ index: Int) {
        guard resultIDs.indices.contains(index) else { return }
        if !results.indices.contains(index - resultOffset) {
            let start = max(0, index - pageSize / 2)
            show(start..<min(start + pageSize, resultCount))
        }
        selectedID = resultIDs[index]
    }

    func move(_ offset: Int) {
        guard !searching, resultCount > 0 else { return }
        let index = selectedID.flatMap { resultIDs.firstIndex(of: $0) } ?? 0
        select((index + offset + resultCount) % resultCount)
    }
}

private final class ClipboardThumbnails: @unchecked Sendable {
    private let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()
    private let keys = OSAllocatedUnfairLock(initialState: [UUID: [String]]())

    var hasCachedThumbnails: Bool { keys.withLock { !$0.isEmpty } }

    func clear() {
        cache.removeAllObjects()
        keys.withLock { $0.removeAll() }
    }

    func evict(_ ids: [UUID]) {
        let stale = keys.withLock { map -> [String] in
            var removed: [String] = []
            for id in ids {
                if let entries = map.removeValue(forKey: id) { removed.append(contentsOf: entries) }
            }
            return removed
        }
        for key in stale { cache.removeObject(forKey: key as NSString) }
    }

    func thumbnail(_ reader: Store.ClipReader, id: UUID, size: Int) async -> CGImage? {
        let rawKey = "\(id.uuidString):\(size)"
        let key = rawKey as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let data = try? await reader.original(id).imageData else { return nil }
        let image: CGImage? = autoreleasepool {
            guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                           kCGImageSourceThumbnailMaxPixelSize: size,
                                           kCGImageSourceCreateThumbnailWithTransform: true]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        guard let image else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        keys.withLock { map in
            if map[id]?.contains(rawKey) != true { map[id, default: []].append(rawKey) }
        }
        return image
    }
}
