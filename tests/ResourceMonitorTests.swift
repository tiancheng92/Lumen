import SwiftUI

@MainActor func testResourceMonitor(_ directory: URL) throws {
    var stream = ResourceTraffic.Stream()
    func push(_ text: String, _ now: Double) { stream.accept(Data(text.utf8), now: now) }
    push("time,,bytes_in,bytes_out,\r\n", 1)
    push("12:37:12,Example.42,50000,60000,", 1)
    precondition(stream.take(now: 1) == nil)
    push("time,,bytes_in,bytes_out,", 3)
    push("12:37:14,Test,inc.service.42,200,50,", 3)
    push("12:37:14,Other.43,-1,10,", 3)
    push("time,,bytes_out,bytes_in,", 4)
    push("12:37:15,Test,inc.service.42,120,75,", 4)
    let batch = stream.take(now: 4)!
    precondition(batch.pending.count == 1 && batch.pending[42]?.down == 275 && batch.pending[42]?.up == 170)
    precondition(batch.rates[42]?.down == 75 && batch.rates[42]?.up == 120)
    precondition(stream.take(now: 4.5)?.pending.isEmpty == true && stream.take(now: 8) == nil)
    var sampler = ResourceSampler()
    let first = try sampler.sample(traffic: nil)
    let own = first.processes.first { $0.pid == getpid() }!
    precondition(own.usage.memory > 0 && own.usage.cpu.isNaN && own.usage.download.isNaN)
    precondition(own.usage.fastCPU.isNaN && own.usage.otherCPU.isNaN && own.usage.gpu.isNaN)
    let focused = try sampler.focused(own.id, group: false)
    precondition(focused.first { $0.pid == getpid() }?.usage.cpu.isFinite == true)
    let reused = ResourceID(pid: own.pid, start: own.id.start + 1)
    let stale = try sampler.focused(reused, group: false)
    precondition(stale.isEmpty)
    let next = try sampler.sample(traffic: nil)
    precondition(next.groups.reduce(0) { $0 + $1.count } == next.processes.count)
    let background = try sampler.sample(traffic: nil, includeThreads: false)
    precondition(background.processes.allSatisfy { $0.usage.threads.isNaN })
    precondition(background.processes.first { $0.id == own.id }?.usage.cpu.isFinite == true)
    let reset = try sampler.sample(traffic: nil, reset: true)
    precondition((reset.processes.first { $0.id == own.id }?.usage.threads ?? 0) > 0)
    precondition(reset.system.cpu.isNaN && reset.processes.allSatisfy { $0.usage.gpu.isNaN && $0.usage.fastCPU.isNaN })

    let cores = ResourceCores([2: "P", 0: "M", 1: "M"])!
    precondition(cores.fast == [false, false, true] && cores.fastName == "超级核" && cores.otherName == "性能核")
    precondition(ResourceCores([1: "P", 0: "E"])?.otherName == "能效核")
    precondition(ResourceCores([1: "P", 3: "E"]) == nil && ResourceCores([0: "P"]) == nil)
    precondition(ResourceCores([0: "P", 1: "M", 2: "E"]) == nil)
    var cpu = ResourceCPU(), system = LumenUsage()
    cpu.measure([.max,0,0,0, 0,0,0,0, 0,0,0,0], cores: cores, into: &system)
    cpu.measure([0,0,9,0, 3,0,7,0, 6,1,2,1], cores: cores, into: &system)
    precondition(system.cpu == 40 && system.fastCPU == 80 && system.otherCPU == 20)

    var gpu = ResourceGPU()
    func client(_ ns: UInt64, pid: pid_t = 7, queues: Int = 1) -> ResourceGPU.Client {
        .init(pid: pid, queues: queues, nanos: ns)
    }
    let clients: [UInt64: ResourceGPU.Client] = [1: client(100), 2: client(30), 3: client(12, pid: 8)]
    precondition(gpu.rates(clients, at: 1).isEmpty)
    let nextGPU = [1: client(80_000_100), 2: client(120_000_030), 3: client(12, pid: 8)] as [UInt64: ResourceGPU.Client]
    let rates = gpu.rates(nextGPU, at: 2_000_000_001)
    precondition(rates[7] == 100 && rates[8] == 0)
    precondition(gpu.rates([1: client(0), 2: client(150_000_000, pid: 9), 3: client(100, pid: 8, queues: 2),
                            4: client(44)], at: 3_000_000_001).isEmpty)
    precondition(gpu.rates([4: client(10_000_000)], at: 11_000_000_001).isEmpty)
    precondition(ResourceMetric.gpu.format(50, system: true) == "50.0%" && ResourceMetric.gpu.format(50) == "50.0 ms/s")
    precondition(ResourceMetric.gpu.format(.nan) == "—")
    precondition(ResourceMonitor.tiers.count == (ResourceCores.current == nil ? 0 : 2))

    func row(_ pid: pid_t, _ name: String, _ n: Double) -> ResourceRow {
        let usage = LumenUsage(cpu: n, memory: n, power: n, download: n, upload: n, readRate: n, writeRate: n,
                               wakeups: n, threads: n, received: n, sent: n, readBytes: n, writtenBytes: n,
                               fastCPU: n * 0.75, otherCPU: n * 0.25, gpu: n)
        return ResourceRow(id: .init(pid: pid, start: UInt64(pid)), parent: pid - 1, owner: pid,
                           name: name, bundle: "Fixture.app", usage: usage, count: Int(pid))
    }
    let a = row(2, "进程 2", 1), b = row(10, "进程 10", 2), unknown = row(3, "不可读", .nan)
    for metric in ResourceMetric.allCases {
        let ascending = metric.sorted([b, a], ascending: true)
        let descending = metric.sorted([a, b], ascending: false)
        precondition(ascending.first?.id == (metric == .uptime ? b.id : a.id), metric.title)
        precondition(descending.first?.id == ascending.last?.id, metric.title)
        if metric.value(a.usage).isFinite {
            for direction in [true, false] {
                let sorted = metric.sorted([unknown, b, a], ascending: direction)
                precondition(sorted.last?.id == unknown.id, metric.title)
            }
        }
    }
    let single = ResourceDigits("9.9%"), double = ResourceDigits("10.1%")
    precondition(single[-1] == "9" && double[-1] == "0" && double[-2] == "1")
    precondition(single[0] == "." && double[0] == "." && double[1] == "1" && single.unit == double.unit)
    precondition(ResourceDigits("999 mW").unit != ResourceDigits("1.00 W").unit)
    precondition(ResourceDigits("—").places.isEmpty)
    precondition(double.shift(from: single, at: -1, rising: true, height: 24) == 24)
    precondition(single.shift(from: double, at: 1, rising: false, height: 24) == -24)
    precondition(double.shift(from: single, at: 0, rising: true, height: 24) == 0)
    precondition(double.shift(from: single, at: -2, rising: true, height: 24) == 24)
    precondition(single.shift(from: double, at: -2, rising: false, height: 24) == -24)
    var history = ResourceHistory()
    for tick in 0...7400 { history.append(a.usage, at: Double(tick) / 2) }
    precondition(history.points.count == 3600 && history.points.first?.time == 101.5)
    precondition(history.average(.cpu, since: 3640) == 1)
    precondition(history.average(.fastCPU, since: 3640) == 0.75 && history.average(.otherCPU, since: 3640) == 0.25)
    precondition(history.average(.gpu, since: 3640) == 1)
    history.append(b.usage, at: 3701)
    history.append(a.usage, at: 3702)
    history.append(unknown.usage, at: 3703)
    history.append(a.usage, at: 3704)
    history.append(a.usage, at: 3774)
    let bounds = CGRect(x: 0, y: 0, width: 140, height: 26)
    let line = ResourceLine(points: history.points, metric: .cpu, peak: 2, width: bounds.width)
    precondition(!line.connected)
    let paths = line.paths(in: bounds)
    let path = paths.stroke
    var segments = 0, starts = 0, spike = false, previous = CGPoint.zero
    path.forEach {
        switch $0 {
        case .curve(let point, let c1, let c2):
            guard point.x > previous.x else { return }
            segments += 1
            spike = spike || point.y == 2
            let range = min(previous.y, point.y)...max(previous.y, point.y)
            precondition(range.contains(c1.y) && range.contains(c2.y))
            previous = point
        case .move(let point): starts += 1; previous = point
        default: break
        }
    }
    precondition(segments < 300 && starts >= 3 && spike)
    var closed = 0
    paths.area.forEach { if case .closeSubpath = $0 { closed += 1 } }
    precondition(closed == 1 && paths.tip == CGPoint(x: 138, y: 13))
    let segment = ResourceLine(points: [ResourcePoint(a.usage, at: 10), ResourcePoint(b.usage, at: 12)],
                               metric: .cpu, peak: 2, width: bounds.width)
    precondition(segment.connected && segment.previous == 10)
    func endpoints(_ path: Path) -> [CGPoint] {
        var points: [CGPoint] = []
        path.forEach { if case .curve(let point, _, _) = $0 { points.append(point) } }
        return points
    }
    let oldPlot = segment.paths(in: bounds, from: 2), newPlot = segment.paths(in: bounds)
    let before = endpoints(oldPlot.stroke), after = endpoints(newPlot.stroke)
    precondition(before.count == after.count && before.first == CGPoint(x: 138, y: 13) && after.first == CGPoint(x: 138, y: 2))
    precondition(oldPlot.tip == before.last && newPlot.tip == after.last)
    precondition(endpoints(oldPlot.area) == before && endpoints(newPlot.area) == after)
    precondition(endpoints(line.paths(in: bounds, from: 1).stroke).count == endpoints(path).count)
    let ramp = [1.0, 2, 4, 1].enumerated().map { ResourcePoint(row(1, "", $0.element).usage, at: Double($0.offset)) }
    let curve = ResourceLine(points: ramp, metric: .cpu, peak: 4, width: bounds.width).paths(in: bounds).stroke
    var controls: [(CGPoint, CGPoint)] = []
    curve.forEach { if case .curve(_, let a, let b) = $0 { controls.append((a, b)) } }
    precondition(controls.count >= 3 && controls[0].1.y > 13 && controls[1].0.y < 13)
    precondition(controls[1].1.y == 2 && controls[2].0.y == 2)
    let missing = ramp + [ResourcePoint(unknown.usage, at: 4)]
    let broken = ResourceLine(points: missing, metric: .cpu, peak: 4, width: bounds.width)
    precondition(!broken.connected && broken.paths(in: bounds).tip == nil)
    let resumed = missing + [ResourcePoint(a.usage, at: 5)]
    precondition(!ResourceLine(points: resumed, metric: .cpu, peak: 4, width: bounds.width).connected)
    let split = ResourceLine(points: resumed + [ResourcePoint(b.usage, at: 6)], metric: .cpu, peak: 4, width: bounds.width)
    let fill = split.paths(in: bounds).area
    precondition(!fill.contains(CGPoint(x: 111, y: 25)) && fill.contains(CGPoint(x: 130, y: 25)))
    precondition(history.average(.cpu, since: 3700) == 4.0 / 3 && history.average(.cpu, since: 3704).isNaN)
    history.append(b.usage, at: 7375)
    precondition(history.points.count == 1)
    var archive = ResourceArchive()
    let pin = ResourceArchive.Key(id: b.id, group: false)
    for pid in 1...pid_t(ResourceArchive.capacity) {
        archive.add(row(pid, "App", 1), group: true, at: Double(pid), focus: pin)
    }
    archive.add(b, group: false, at: 100, focus: pin)
    precondition(archive.tracks.count == ResourceArchive.capacity && archive.tracks[pin] != nil)
    let store = try Store(directory: directory)
    let flow = try ResourceMonitor(store: store, active: false)
    defer { flow.stop() }
    flow.show()
    let child = ResourceRow(id: .init(pid: 4, start: 4), parent: 2, owner: 2, name: "Worker", bundle: nil, usage: a.usage)
    let twin = ResourceRow(id: .init(pid: 5, start: 5), parent: 2, owner: 2, name: a.name, bundle: nil, usage: b.usage)
    let nested = ResourceRow(id: .init(pid: 6, start: 6), parent: 4, owner: 2, name: a.name, bundle: nil, usage: a.usage)
    let service = ResourceRow(id: .init(pid: 7, start: 7), parent: 1, owner: 2, name: "Service", bundle: nil, usage: b.usage)
    var main = a
    main.usage.cpu = 0.25
    var frame = ResourceSnapshot(groups: [a, b], processes: [nested, service, b, child, main, twin],
                                 system: a.usage, date: Date())
    flow.accept(frame)
    precondition(flow.selected?.pid == 10 && flow.sort == .cpu && !flow.ascending)
    flow.processors = true
    flow.sort(by: .gpu)
    precondition(flow.rows.first?.pid == 10 && flow.selected?.pid == 10)
    let gpuOrder = try ResourceMonitor(store: store, active: false)
    gpuOrder.show()
    var missingGPU = frame
    for index in missingGPU.groups.indices { missingGPU.groups[index].usage.gpu = .nan }
    gpuOrder.accept(missingGPU)
    precondition(gpuOrder.sort == .gpu && gpuOrder.selected == nil)
    gpuOrder.move(1)
    precondition(gpuOrder.selected?.id == gpuOrder.rows.first?.id)
    gpuOrder.stop()
    flow.sort(by: .cpu)
    flow.sort(by: .cpu)
    precondition(flow.rows[0].pid == 2 && flow.selected?.pid == 10 && flow.ascending)
    flow.sort(by: .power)
    let restored = try ResourceMonitor(store: store, active: false)
    precondition(restored.metric == .power && !restored.ascending)
    flow.query = "worker"
    precondition(flow.rows.count == 1 && flow.rows.first?.id == a.id)
    flow.open(a)
    precondition(flow.mainProcess?.id == a.id && flow.selected?.usage.cpu == 0.25 && flow.detail?.usage.cpu == 1)
    precondition(flow.rows.count == 4 && flow.query.isEmpty && flow.related == [service.id])
    precondition(flow.rows.allSatisfy { $0.id != a.id })
    flow.sort(by: .cpu, ascending: false)
    precondition(flow.mainProcess?.id == a.id && flow.rows.first?.id == twin.id)
    flow.move(1)
    precondition(flow.selected?.id == twin.id)
    flow.move(-1)
    precondition(flow.selected?.id == main.id)
    flow.query = a.name
    precondition(flow.rows.map(\.id) == [twin.id, nested.id] && flow.mainProcess?.id == main.id)
    flow.sort(by: .cpu, ascending: true)
    precondition(flow.rows.map(\.id) == [nested.id, twin.id] && flow.selected?.id == twin.id)
    flow.query = "6"
    precondition(flow.rows.map(\.id) == [nested.id] && !flow.related.contains(nested.id))
    flow.query = ""
    frame.date.addTimeInterval(1)
    frame.processes.reverse()
    flow.accept(frame)
    precondition(flow.mainProcess?.id == a.id && flow.selected?.id == nested.id)
    flow.compare()
    precondition(flow.baseline[.cpu] == 1 && flow.baseline[.gpu] == 1 && flow.markedAt != nil)
    if ResourceCores.current != nil { precondition(flow.baseline[.fastCPU] == 0.75 && flow.baseline[.otherCPU] == 0.25) }
    flow.closeDetail()
    precondition(flow.query == "worker" && flow.selected?.pid == 2 && flow.baseline.isEmpty && flow.mainProcess == nil)
    flow.scope = .processes
    flow.open(main)
    precondition(flow.mainProcess?.id == a.id && Set(flow.rows.map(\.id)) == [child.id, twin.id])
    flow.closeDetail()
    flow.scope = .groups
    flow.leave()
    precondition(flow.task == nil && flow.history.points.count == 2 && flow.frame.processes.isEmpty)
    flow.show()
    flow.accept(frame)
    flow.open(a)
    precondition(flow.history.points.count == 2)
    let replacement = ResourceRow(id: .init(pid: a.pid, start: 999), parent: 1, owner: a.pid,
                                  name: a.name, bundle: a.bundle, usage: b.usage)
    frame.groups = [b, replacement]
    frame.processes = frame.groups
    flow.accept(frame)
    precondition(flow.exited && flow.rows.isEmpty && flow.mainProcess == nil && flow.related.isEmpty)
    flow.closeDetail()
    flow.scope = .processes
    flow.query = "10"
    precondition(flow.rows.count == 1 && flow.selected?.id == b.id)
    flow.setActive(true)
    flow.background = true
    flow.leave()
    precondition(flow.task != nil)
    flow.setActive(false)
    precondition(flow.task == nil)
    flow.setActive(true)
    flow.show()
    flow.togglePause()
    precondition(flow.task == nil)
    flow.leave()
    precondition(!flow.background && flow.task == nil)
    print("Resource monitoring, CPU tiers, GPU time, process roles, PID reuse, sorting, rolling digits, curves, comparison and one-hour history OK")
}
