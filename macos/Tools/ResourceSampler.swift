import AppKit

struct ResourceID: Hashable, Sendable {
    let pid: pid_t
    let start: UInt64 // Unix microseconds
}

struct ResourceRow: Identifiable, Sendable {
    let id: ResourceID
    let parent: pid_t
    let owner: pid_t
    let name: String
    let bundle: String?
    var usage: LumenUsage
    var count = 1
    var pid: pid_t { id.pid }
}

struct ResourceSnapshot: Sendable {
    var groups: [ResourceRow] = []
    var processes: [ResourceRow] = []
    var system = LumenUsage()
    var date = Date()
    var network = false
    var restricted = 0
}

struct ResourceSampler {
    private struct Metadata {
        var command: String
        var name: String
        var bundle: String?
        var coalition: UInt64

        init(pid: pid_t, command: String, readable: Bool) {
            self.command = command
            guard readable else { name = command; coalition = 0; return }
            let path = ProcessInspector.executablePath(pid)
            name = path.isEmpty ? command : (path as NSString).lastPathComponent
            if let end = path.range(of: ".app/Contents/")?.lowerBound {
                bundle = String(path[..<end]) + ".app"
            }
            // XNU PROC_PIDCOALITIONINFO. Only the first (resource) ID is stable across sizes.
            var ids = SIMD8<UInt64>()
            let length = proc_pidinfo(pid, 20, 0, &ids, Int32(MemoryLayout.size(ofValue: ids)))
            coalition = length >= 16 && length.isMultiple(of: 8) ? ids[0] : 0
        }
    }

    private var metadata: [ResourceID: Metadata] = [:]
    private var last: [LumenResource] = []
    private var cpu = ResourceCPU()
    private var gpu = ResourceGPU()
    private var networkTotals: [ResourceID: ResourceTraffic.Bytes] = [:]
    private var groupTotals: [ResourceID: ResourceTraffic.Bytes] = [:]

    private static func processes() throws -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<3 {
            var length = 0
            guard sysctl(&mib, 3, nil, &length, nil, 0) == 0, length > 0, length / stride <= 131072 else { break }
            var rows = [kinfo_proc](repeating: kinfo_proc(), count: length / stride + 128)
            length = rows.count * stride
            let result = rows.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &length, nil, 0) }
            if result == 0, length % stride == 0, length / stride <= rows.count {
                rows.removeLast(rows.count - length / stride)
                return rows
            }
            if errno != ENOMEM { break }
        }
        throw LumenError("无法读取进程列表")
    }

    private static func counters(_ row: inout LumenResource, readable: Bool, includeThreads: Bool = true) {
        var raw = rusage_info_v6()
        var v6 = false
        let ok = readable && withUnsafeMutablePointer(to: &raw) { buffer in
            buffer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                v6 = proc_pid_rusage(row.pid, RUSAGE_INFO_V6, $0) == 0
                if v6 { return true }
                return errno == EINVAL && proc_pid_rusage(row.pid, RUSAGE_INFO_V4, $0) == 0
            }
        }
        row.usage.memory = ok ? Double(raw.ri_phys_footprint) : .nan
        row.ticks = ok ? raw.ri_user_time &+ raw.ri_system_time : .max
        row.fastTicks = v6 && ResourceCores.current != nil ? raw.ri_user_ptime &+ raw.ri_system_ptime : .max
        row.energy = ok && raw.ri_energy_nj > 0 ? raw.ri_energy_nj : .max
        row.reads = ok ? raw.ri_diskio_bytesread : .max
        row.writes = ok ? raw.ri_diskio_byteswritten : .max
        row.interrupts = ok ? raw.ri_interrupt_wkups : .max
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout.size(ofValue: task))
        row.usage.threads = includeThreads && readable && proc_pidinfo(row.pid, PROC_PIDTASKINFO, 0, &task, size) == size
            ? Double(task.pti_threadnum) : .nan
    }

    private mutating func system(_ rows: [LumenResource], gpu: Double) -> LumenUsage {
        var summary = LumenUsage()
        summary.cpu = .nan
        summary.fastCPU = .nan
        summary.otherCPU = .nan
        summary.gpu = gpu
        summary.memory = .nan
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        cpu.sample(host, into: &summary)
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / 4)
        let status = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        if status == KERN_SUCCESS {
            let used = Int64(vm.internal_page_count) + Int64(vm.wire_count) + Int64(vm.compressor_page_count)
                - Int64(vm.purgeable_count)
            summary.memory = Double(max(0, used)) * Double(getpagesize())
        }
        func sum(_ key: KeyPath<LumenUsage, Double>) -> Double {
            var result = Double.nan
            for row in rows {
                let value = row.usage[keyPath: key]
                if value.isFinite { result = result.isFinite ? result + value : value }
            }
            return result
        }
        summary.power = sum(\.power)
        summary.download = sum(\.download)
        summary.upload = sum(\.upload)
        summary.readRate = sum(\.readRate)
        summary.writeRate = sum(\.writeRate)
        return summary
    }

    private func measure(_ rows: inout [LumenResource], previous: [LumenResource], now: UInt64) throws {
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        let nanosecondsPerTick = Double(scale.numer) / Double(scale.denom)
        let count = UInt(rows.count)
        guard lumen_resources(&rows, count, previous, UInt(previous.count), now, nanosecondsPerTick) else {
            throw LumenError("无法计算进程用量")
        }
    }

    mutating func focused(_ id: ResourceID, group: Bool) throws -> [LumenResource] {
        let indices = last.indices.filter { group ? last[$0].owner == id.pid : last[$0].pid == id.pid || last[$0].parent == id.pid }
        let previous = indices.map { last[$0] }
        guard previous.contains(where: { $0.pid == id.pid && $0.start == id.start }) else { return [] }
        let now = mach_absolute_time()
        var rows = previous
        for index in rows.indices {
            try Task.checkCancellation()
            guard rows[index].ticks != .max else { continue }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(rows[index].pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec == rows[index].start else { return [] }
            Self.counters(&rows[index], readable: true)
        }
        try measure(&rows, previous: previous, now: now)
        for (index, row) in zip(indices, rows) { last[index] = row }
        return rows
    }

    mutating func sample(traffic: ResourceTraffic.Batch?, reset: Bool = false, includeThreads: Bool = true) throws -> ResourceSnapshot {
        if reset {
            cpu = ResourceCPU()
            gpu = ResourceGPU()
            last.removeAll()
        }
        let now = mach_absolute_time()
        let user = getuid()
        let processes = try Self.processes()
        let graphics = gpu.sample()
        var apps: [pid_t: (name: String, path: String)] = [:]
        var bundles: [String: pid_t] = [:]
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            guard app.processIdentifier > 0, let url = app.bundleURL, url.pathExtension == "app",
                  !url.path.contains(".app/Contents/"), let name = app.localizedName else { continue }
            apps[app.processIdentifier] = (name, url.path)
            bundles[url.path] = bundles[url.path] == nil ? app.processIdentifier : 0
        }
        var current: [ResourceID: Metadata] = [:]
        current.reserveCapacity(processes.count)
        var rows: [LumenResource] = []
        rows.reserveCapacity(processes.count)
        for item in processes {
            try Task.checkCancellation()
            let pid = item.kp_proc.p_pid
            let start = item.kp_proc.p_un.__p_starttime
            guard pid > 0, start.tv_sec > 0, start.tv_usec >= 0, item.kp_proc.p_stat != SZOMB else { continue }
            let id = ResourceID(pid: pid, start: UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec))
            let command = withUnsafeBytes(of: item.kp_proc.p_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            let readable = user == 0 || user == item.kp_eproc.e_ucred.cr_uid
            let info = metadata[id].flatMap { $0.command == command ? $0 : nil }
                ?? Metadata(pid: pid, command: command, readable: readable)
            current[id] = info
            var row = LumenResource()
            row.pid = pid
            row.start = id.start
            row.uid = item.kp_eproc.e_ucred.cr_uid
            row.parent = item.kp_eproc.e_ppid
            row.coalition = info.coalition
            row.owner = apps[pid] != nil ? pid : info.bundle.flatMap { bundles[$0] } ?? 0
            Self.counters(&row, readable: readable, includeThreads: includeThreads)
            row.usage.gpu = graphics.processes[pid] ?? .nan
            let rate = traffic?.rates[pid] ?? .init()
            let bytes = traffic?.pending[pid] ?? .init()
            let known = traffic != nil && metadata[id] != nil
            row.usage.download = known ? rate.down : .nan
            row.usage.upload = known ? rate.up : .nan
            row.usage.received = known ? bytes.down : .nan
            row.usage.sent = known ? bytes.up : .nan
            rows.append(row)
        }
        try measure(&rows, previous: last, now: now)

        var result = ResourceSnapshot(system: system(rows, gpu: graphics.device), network: traffic != nil)
        var counts: [pid_t: Int] = [:]
        for row in rows where row.owner != row.pid { counts[row.owner, default: 0] += 1 }
        result.processes.reserveCapacity(rows.count)
        result.groups.reserveCapacity(rows.count)
        var nextNetwork: [ResourceID: ResourceTraffic.Bytes] = [:]
        var nextGroups: [ResourceID: ResourceTraffic.Bytes] = [:]
        func accumulate(_ usage: inout LumenUsage, _ previous: ResourceTraffic.Bytes?) -> ResourceTraffic.Bytes {
            var bytes = previous ?? .init()
            if usage.received.isFinite {
                bytes.down += usage.received
                bytes.up += usage.sent
                usage.received = bytes.down
                usage.sent = bytes.up
            }
            return bytes
        }
        for row in rows {
            let id = ResourceID(pid: row.pid, start: row.start)
            guard let info = current[id] else { continue }
            let app = apps[row.pid]
            var item = ResourceRow(id: id, parent: row.parent, owner: row.owner, name: app?.name ?? info.name,
                                   bundle: app?.path, usage: row.usage)
            nextNetwork[id] = accumulate(&item.usage, networkTotals[id])
            result.processes.append(item)
            if !row.usage.memory.isFinite { result.restricted += 1 }
            if row.owner == row.pid {
                item.count += counts[row.pid] ?? 0
                item.usage = row.total
                nextGroups[id] = accumulate(&item.usage, groupTotals[id])
                result.groups.append(item)
            }
        }
        networkTotals = nextNetwork
        groupTotals = nextGroups
        metadata = current
        last = rows
        return result
    }
}
