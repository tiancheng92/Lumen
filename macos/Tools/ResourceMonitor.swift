import AppKit

private actor ResourceReader {
    private var sampler = ResourceSampler()

    func read(_ batch: ResourceTraffic.Batch?, reset: Bool, visible: Bool) throws -> ResourceSnapshot {
        // Thread counts need a second syscall per PID and aren't part of history.
        try autoreleasepool { try sampler.sample(traffic: batch, reset: reset, includeThreads: visible) }
    }

    func read(_ focus: ResourceArchive.Key) throws -> [LumenResource] {
        try sampler.focused(focus.id, group: focus.group)
    }
}

@MainActor @Observable
final class ResourceMonitor {
    enum Scope: String, CaseIterable {
        case groups = "应用分组", processes = "全部进程"
    }

    static let overview: [ResourceMetric] = [.cpu, .gpu, .memory, .power, .download, .upload, .disk]
    static let tiers: [ResourceMetric] = [.fastCPU, .otherCPU].filter(\.supported)
    private let store: Store
    private var active: Bool
    private var visible = false
    private(set) var paused = false
    var background = false
    private(set) var error: String?
    private(set) var frame = ResourceSnapshot()
    private(set) var rows: [ResourceRow] = []
    private(set) var detail: ResourceRow?
    private(set) var mainProcess: ResourceRow?
    private(set) var related: Set<ResourceID> = []
    private(set) var exited = false
    private(set) var metric: ResourceMetric
    private(set) var ascending: Bool
    var selection: ResourceID?
    var query = "" {
        didSet {
            if !query.isEmpty, selection == mainProcess?.id { selection = nil }
            refreshRows()
        }
    }
    var scope = Scope.groups { didSet { selection = nil; refreshRows() } }
    var processors = false
    private(set) var history = ResourceHistory()
    private(set) var baseline: [ResourceMetric: Double] = [:]
    private(set) var markedAt: TimeInterval?
    @ObservationIgnored private var archive = ResourceArchive()
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var listSelection: ResourceID?
    @ObservationIgnored private var listQuery = ""
    @ObservationIgnored private var reader = ResourceReader()
    @ObservationIgnored private var traffic: ResourceTraffic?
    @ObservationIgnored private(set) var task: Task<Void, Never>?

    init(store: Store, active: Bool) throws {
        self.store = store
        self.active = active
        let order = try store.get("resource_sort").split(separator: ".")
        let saved = order.first.flatMap { ResourceMetric(rawValue: String($0)) } ?? .cpu
        metric = saved.supported ? saved : .cpu
        ascending = order.last == "asc"
    }

    var selected: ResourceRow? {
        if let mainProcess, mainProcess.id == selection { return mainProcess }
        return rows.first { $0.id == selection }
    }
    var grouped: Bool { scope == .groups && detail == nil }
    var showingProcessors: Bool { processors && active && visible && !paused && !exited }
    var sort: ResourceMetric { !grouped && metric == .count ? .cpu : metric }
    private var interval: Int { visible ? 2 : 5 }
    private var focus: ResourceArchive.Key? {
        detail.map { ResourceArchive.Key(id: $0.id, group: scope == .groups) }
    }

    func sort(by field: ResourceMetric, ascending direction: Bool? = nil) {
        ascending = direction ?? (field == sort ? !ascending : field.initiallyAscending)
        metric = field
        do { try store.set("resource_sort", field.rawValue + (ascending ? ".asc" : ".desc")) }
        catch { self.error = "未能保存排序方式" }
        refreshRows()
    }

    func show() {
        visible = true
        refreshRows()
        update()
    }

    func leave() {
        visible = false
        if background && !paused { update(); return }
        background = false
        paused = false
        update()
        reader = ResourceReader()
        frame = ResourceSnapshot()
        closeDetail()
        query = ""
        selection = nil
        error = nil
    }

    func setActive(_ active: Bool) {
        self.active = active
        update()
    }

    func togglePause() {
        paused.toggle()
        update()
    }

    func stop() {
        background = false
        leave()
        expiry?.cancel()
        expiry = nil
        clearHistory()
    }

    private func clearHistory() {
        archive = ResourceArchive()
        history = ResourceHistory()
        baseline = [:]
        markedAt = nil
    }

    private func update() {
        task?.cancel()
        task = nil
        traffic?.stop()
        traffic = nil
        guard active, (visible || background), !paused else {
            if expiry == nil, !archive.system.points.isEmpty {
                expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(ResourceHistory.seconds)) } catch { return }
                    self?.clearHistory()
                    self?.expiry = nil
                }
            }
            return
        }
        expiry?.cancel()
        expiry = nil
        traffic = try? ResourceTraffic(interval: interval)
        task = Task { [weak self, reader, interval] in
            var reset = true
            while !Task.isCancelled {
                do {
                    let result = try await reader.read(self?.traffic?.take(), reset: reset, visible: self?.visible == true)
                    guard !Task.isCancelled, let self else { return }
                    reset = false
                    accept(result)
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled else { return }
                    self?.error = "采样失败，正在重试"
                    reset = true
                }
                do {
                    let target = self?.visible == true && self?.exited == false ? self?.focus : nil
                    let deadline = ContinuousClock.now.advanced(by: .seconds(interval))
                    if let target {
                        try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(50))
                        if self?.focus == target {
                            let updates = try await reader.read(target)
                            if !Task.isCancelled && self?.focus == target { self?.acceptFocused(updates) }
                        }
                    }
                    try await Task.sleep(until: deadline, tolerance: .milliseconds(100))
                } catch is CancellationError { return }
                catch { reset = true }
            }
        }
    }

    private func acceptFocused(_ updates: [LumenResource]) {
        guard var item = detail, let focus,
              let main = updates.first(where: { $0.pid == item.pid && $0.start == item.id.start }) else { return }
        func refresh(_ row: inout ResourceRow, _ usage: LumenUsage) {
            let previous = row.usage
            row.usage = usage
            row.usage.received = previous.received
            row.usage.sent = previous.sent
        }
        refresh(&item, scope == .groups ? main.total : main.usage)
        detail = item
        if var process = mainProcess {
            refresh(&process, main.usage)
            mainProcess = process
        }
        archive.add(item, group: focus.group, at: Date().timeIntervalSince1970, focus: focus)
        history = archive.tracks[focus] ?? ResourceHistory()
        let metrics = Dictionary(uniqueKeysWithValues: updates.map { (ResourceID(pid: $0.pid, start: $0.start), $0.usage) })
        var visibleRows = rows
        for index in visibleRows.indices {
            if let usage = metrics[visibleRows[index].id] { refresh(&visibleRows[index], usage) }
        }
        rows = sort.sorted(visibleRows, ascending: ascending)
    }

    func accept(_ sample: ResourceSnapshot) {
        error = nil
        frame = sample
        archive.append(sample, focus: focus)
        if let focus {
            let candidates = scope == .groups ? frame.groups : frame.processes
            if let item = candidates.first(where: { $0.id == focus.id }) {
                detail = item
                history = archive.tracks[focus] ?? ResourceHistory()
            } else {
                exited = true
                history.trim(at: sample.date.timeIntervalSince1970)
                mainProcess = nil
                related = []
                rows = []
                selection = nil
                return
            }
        } else { history = archive.system }
        if visible { refreshRows() }
    }

    private func refreshRows() {
        var candidates: [ResourceRow]
        if let detail {
            guard !exited else { rows = []; return }
            mainProcess = frame.processes.first { $0.id == detail.id }
            candidates = frame.processes.filter {
                $0.id != detail.id && (scope == .groups ? $0.owner == detail.pid : $0.parent == detail.pid)
            }
            // A resource coalition can also contain services launched by launchd.
            let children = Dictionary(grouping: candidates, by: \.parent)
            var services = Set(candidates.map(\.id))
            var pending = [detail.id]
            while let parent = pending.popLast() {
                for child in children[parent.pid] ?? [] where child.id.start >= parent.start {
                    if services.remove(child.id) != nil { pending.append(child.id) }
                }
            }
            related = services
        } else {
            candidates = scope == .groups ? frame.groups : frame.processes
        }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty {
            let pid = pid_t(term)
            func matches(_ row: ResourceRow) -> Bool {
                row.pid == pid || row.name.localizedCaseInsensitiveContains(term)
            }
            if grouped {
                let owners = Set(frame.processes.filter { matches($0) }.map(\.owner))
                candidates.removeAll { !owners.contains($0.pid) }
            } else { candidates.removeAll { !matches($0) } }
        }
        rows = sort.sorted(candidates, ascending: ascending)
        if selected == nil {
            selection = rows.first.flatMap { sort == .name || sort.value($0).isFinite ? $0.id : nil } ?? mainProcess?.id
        }
    }

    func move(_ direction: Int) {
        let items = mainProcess.map { [$0] + rows } ?? rows
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.id == selection } ?? (direction > 0 ? -1 : 0)
        selection = items[(index + direction + items.count) % items.count].id
    }

    func open(_ item: ResourceRow) {
        listQuery = query
        listSelection = item.id
        detail = item
        selection = item.id
        if let focus {
            if archive.tracks[focus] == nil {
                archive.add(item, group: focus.group, at: frame.date.timeIntervalSince1970, focus: focus)
            }
            history = archive.tracks[focus] ?? ResourceHistory()
        }
        query = ""
    }

    func closeDetail() {
        detail = nil
        mainProcess = nil
        related = []
        exited = false
        history = archive.system
        baseline = [:]
        markedAt = nil
        selection = listSelection
        query = listQuery
        listQuery = ""
        listSelection = nil
    }

    func compare() {
        if markedAt != nil { baseline = [:]; markedAt = nil; return }
        guard let end = history.points.last?.time, history.points.count > 1 else { return }
        markedAt = end
        for metric in Self.overview + Self.tiers { baseline[metric] = history.average(metric, since: end - 60) }
    }
}
