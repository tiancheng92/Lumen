import Foundation

enum ResourceMetric: String, CaseIterable, Sendable {
    case name, pid, parent, count, threads, uptime
    case cpu, fastCPU, otherCPU, gpu, memory, power, wakeups
    case download, upload, network, received, sent
    case read, write, disk, readBytes, writtenBytes

    var title: String {
        switch self {
        case .name: "名称"
        case .pid: "PID"
        case .parent: "父 PID"
        case .count: "进程数"
        case .threads: "线程数"
        case .uptime: "运行时长"
        case .cpu: "CPU"
        case .fastCPU: ResourceCores.current?.fastName ?? "高性能核"
        case .otherCPU: ResourceCores.current?.otherName ?? "其他核心"
        case .gpu: "GPU 时间"
        case .memory: "内存"
        case .power: "CPU 功率"
        case .wakeups: "唤醒/秒"
        case .download: "下载"
        case .upload: "上传"
        case .network: "收发速率"
        case .received: "累计接收"
        case .sent: "累计发送"
        case .read: "磁盘读取"
        case .write: "磁盘写入"
        case .disk: "磁盘读写"
        case .readBytes: "累计读取"
        case .writtenBytes: "累计写入"
        }
    }

    var supported: Bool { self != .fastCPU && self != .otherCPU || ResourceCores.current != nil }
    var initiallyAscending: Bool { self == .name || self == .pid || self == .parent }

    func value(_ u: LumenUsage) -> Double {
        switch self {
        case .cpu: u.cpu
        case .fastCPU: u.fastCPU
        case .otherCPU: u.otherCPU
        case .gpu: u.gpu
        case .memory: u.memory
        case .power: u.power
        case .download: u.download
        case .upload: u.upload
        case .network: u.download + u.upload
        case .received: u.received
        case .sent: u.sent
        case .read: u.readRate
        case .write: u.writeRate
        case .disk: u.readRate + u.writeRate
        case .readBytes: u.readBytes
        case .writtenBytes: u.writtenBytes
        case .threads: u.threads
        case .wakeups: u.wakeups
        default: .nan
        }
    }

    func value(_ row: ResourceRow) -> Double {
        switch self {
        case .pid: Double(row.pid)
        case .parent: Double(row.parent)
        case .count: Double(row.count)
        case .uptime: -Double(row.id.start)
        default: value(row.usage)
        }
    }

    func sorted(_ rows: [ResourceRow], ascending: Bool) -> [ResourceRow] {
        rows.sorted { left, right in
            if self == .name {
                let order = left.name.localizedStandardCompare(right.name)
                if order != .orderedSame { return ascending ? order == .orderedAscending : order == .orderedDescending }
            } else {
                let a = value(left), b = value(right)
                if a.isFinite != b.isFinite { return a.isFinite }
                if a.isFinite, a != b { return ascending ? a < b : a > b }
            }
            return left.pid < right.pid
        }
    }

    func display(_ row: ResourceRow, at date: Date) -> String {
        switch self {
        case .name: return row.name
        case .uptime:
            let seconds = max(0, Int(date.timeIntervalSince1970 - Double(row.id.start) / 1e6))
            let time = String(format: "%02d:%02d", seconds / 3600 % 24, seconds / 60 % 60)
            return seconds >= 86400 ? "\(seconds / 86400)天 \(time)" : time + String(format: ":%02d", seconds % 60)
        default: return format(value(row))
        }
    }

    func format(_ number: Double, system: Bool = false) -> String {
        guard number.isFinite else { return "—" }
        switch self {
        case .cpu, .fastCPU, .otherCPU: return String(format: "%.1f%%", number)
        case .gpu: return String(format: system ? "%.1f%%" : "%.1f ms/s", number)
        case .power: return number < 1 ? String(format: "%.0f mW", number * 1000) : String(format: "%.2f W", number)
        case .pid, .parent, .count, .threads, .wakeups: return String(format: "%.0f", number)
        default:
            let rate = [.download, .upload, .network, .read, .write, .disk].contains(self)
            let units = ["B", "KB", "MB", "GB", "TB", "PB"]
            var amount = number, index = 0
            while amount >= 1000 && index < units.count - 1 { amount /= 1000; index += 1 }
            let text = String(format: index == 0 || amount >= 100 ? "%.0f" : "%.1f", amount)
            return text + " " + units[index] + (rate ? "/s" : "")
        }
    }
}

struct ResourcePoint {
    let time: TimeInterval
    let cpu, fastCPU, otherCPU, gpu, memory, power, download, upload, disk: Float

    init(_ usage: LumenUsage, at time: TimeInterval) {
        self.time = time
        cpu = Float(usage.cpu)
        fastCPU = Float(usage.fastCPU)
        otherCPU = Float(usage.otherCPU)
        gpu = Float(usage.gpu)
        memory = Float(usage.memory)
        power = Float(usage.power)
        download = Float(usage.download)
        upload = Float(usage.upload)
        disk = Float(usage.readRate + usage.writeRate)
    }

    func value(_ metric: ResourceMetric) -> Double {
        switch metric {
        case .cpu: Double(cpu)
        case .fastCPU: Double(fastCPU)
        case .otherCPU: Double(otherCPU)
        case .gpu: Double(gpu)
        case .memory: Double(memory)
        case .power: Double(power)
        case .download: Double(download)
        case .upload: Double(upload)
        case .disk: Double(disk)
        default: .nan
        }
    }
}

struct ResourceHistory {
    static let seconds = 3600
    static let maxGap: TimeInterval = 7
    private static let capacities = [seconds / 5, seconds / 2, seconds]
    private(set) var points: [ResourcePoint] = []

    mutating func append(_ usage: LumenUsage, at time: TimeInterval) {
        trim(at: time)
        // Opening or resuming the panel can trigger another sample in the same second.
        if let last = points.last, floor(last.time) == floor(time) { points.removeLast() }
        // Grow to one hour at the background, list and detail sampling rates in turn.
        if points.count == points.capacity, let size = Self.capacities.first(where: { $0 > points.count }) {
            points.reserveCapacity(size)
        }
        points.append(ResourcePoint(usage, at: time))
    }

    mutating func trim(at time: TimeInterval) {
        guard let last = points.last else { return }
        let cutoff = floor(time) - Double(Self.seconds)
        if last.time < cutoff || last.time > time { points = []; return }
        let old = points.prefix { floor($0.time) <= cutoff }.count
        if old > 0 { points.removeFirst(old) }
    }

    func average(_ metric: ResourceMetric, since start: TimeInterval) -> Double {
        var duration = 0.0, sum = 0.0
        for index in points.indices.dropFirst().reversed() {
            let point = points[index]
            if point.time <= start { break }
            let previous = points[index - 1]
            let value = point.value(metric)
            let interval = point.time - max(start, previous.time)
            guard value.isFinite, interval > 0, point.time - previous.time < Self.maxGap else { continue }
            sum += value * interval
            duration += interval
        }
        return duration > 0 ? sum / duration : .nan
    }
}

struct ResourceArchive {
    struct Key: Hashable {
        let id: ResourceID
        let group: Bool
    }
    static let capacity = 96
    private(set) var tracks: [Key: ResourceHistory] = [:]
    private(set) var system = ResourceHistory()

    mutating func append(_ frame: ResourceSnapshot, focus: Key?) {
        let time = frame.date.timeIntervalSince1970
        system.append(frame.system, at: time)
        let live = Set(frame.processes.map(\.id))
        for key in tracks.keys where !live.contains(key.id) && key != focus { tracks[key] = nil }
        for row in frame.groups { add(row, group: true, at: time, focus: focus) }
        for row in frame.processes { add(row, group: false, at: time, focus: focus) }
    }

    mutating func add(_ row: ResourceRow, group: Bool, at time: TimeInterval, focus: Key?) {
        let key = Key(id: row.id, group: group)
        guard (group && row.bundle != nil) || key == focus || tracks[key] != nil else { return }
        if tracks[key] == nil, tracks.count >= Self.capacity {
            guard key == focus, let oldest = tracks.min(by: {
                ($0.value.points.last?.time ?? 0) < ($1.value.points.last?.time ?? 0)
            })?.key else { return }
            tracks[oldest] = nil
        }
        tracks[key, default: ResourceHistory()].append(row.usage, at: time)
    }
}
