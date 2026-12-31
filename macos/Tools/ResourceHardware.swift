import Foundation
import IOKit

struct ResourceCores {
    static let current = detect()
    let fast: [Bool]
    let fastName: String
    let otherName: String

    init?(_ types: [Int: String]) {
        let kinds = Set(types.values)
        // XNU accounts the P cluster separately, including on Super + Performance Macs.
        guard kinds == ["P", "E"] || kinds == ["P", "M"], types.keys.allSatisfy((0..<types.count).contains) else { return nil }
        fast = (0..<types.count).map { types[$0] == "P" }
        fastName = kinds.contains("M") ? "超级核" : "性能核"
        otherName = kinds.contains("M") ? "性能核" : "能效核"
    }

    private static func detect() -> Self? {
        let root = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(root, "IODeviceTree", &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var types: [Int: String] = [:]
        while case let cpu = IOIteratorNext(iterator), cpu != 0 {
            defer { IOObjectRelease(cpu) }
            guard let id = IORegistryEntryCreateCFProperty(cpu, "logical-cpu-id" as CFString, nil, 0)?.takeRetainedValue() as? Int,
                  let type = IORegistryEntryCreateCFProperty(cpu, "cluster-type" as CFString, nil, 0)?.takeRetainedValue() as? Data,
                  let kind = String(data: type.prefix { $0 != 0 }, encoding: .ascii),
                  types.updateValue(kind, forKey: id) == nil else { return nil }
        }
        return Self(types)
    }
}

struct ResourceCPU {
    private var previous: [UInt32] = []

    mutating func sample(_ host: host_t, into usage: inout LumenUsage) {
        var count: natural_t = 0, length: mach_msg_type_number_t = 0
        var buffer: processor_info_array_t?
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &buffer, &length) == KERN_SUCCESS,
              let buffer else { previous = []; return }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: buffer)), vm_size_t(length) * 4) }
        guard count > 0, count <= 4096, length == count * 4 else { previous = []; return }
        let ticks = UnsafeBufferPointer(start: buffer, count: Int(length)).map { UInt32(bitPattern: $0) }
        measure(ticks, cores: ResourceCores.current, into: &usage)
    }

    mutating func measure(_ ticks: [UInt32], cores: ResourceCores?, into usage: inout LumenUsage) {
        defer { previous = ticks }
        guard previous.count == ticks.count, ticks.count.isMultiple(of: 4) else { return }
        let fast = cores?.fast ?? []
        let split = fast.count == ticks.count / 4
        var all = 0.0, busy = 0.0, fastAll = 0.0, fastBusy = 0.0
        for i in stride(from: 0, to: ticks.count, by: 4) {
            func delta(_ state: Int32) -> Double {
                let j = i + Int(state)
                return Double(ticks[j] &- previous[j])
            }
            let used = delta(CPU_STATE_USER) + delta(CPU_STATE_SYSTEM) + delta(CPU_STATE_NICE)
            let total = used + delta(CPU_STATE_IDLE)
            all += total
            busy += used
            if split && fast[i / 4] { fastAll += total; fastBusy += used }
        }
        if all > 0 { usage.cpu = 100 * busy / all }
        if fastAll > 0 { usage.fastCPU = 100 * fastBusy / fastAll }
        if split && all > fastAll { usage.otherCPU = 100 * (busy - fastBusy) / (all - fastAll) }
    }
}

struct ResourceGPU {
    struct Client {
        let pid: pid_t
        let queues: Int
        let nanos: UInt64
    }

    private var previous: [UInt64: Client] = [:]
    private var last: UInt64 = 0

    mutating func rates(_ clients: [UInt64: Client], at now: UInt64) -> [pid_t: Double] {
        defer { previous = clients; last = now }
        guard now > last, now - last < 7_000_000_000 else { return [:] }
        let scale = 1000 / Double(now - last)
        var result: [pid_t: Double] = [:]
        for (id, client) in clients {
            guard let old = previous[id], old.pid == client.pid, old.queues == client.queues,
                  client.nanos >= old.nanos else { continue }
            result[client.pid, default: 0] += Double(client.nanos - old.nanos) * scale
        }
        return result
    }

    mutating func sample() -> (device: Double, processes: [pid_t: Double]) {
        let gpu = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        guard gpu != 0 else { self = Self(); return (.nan, [:]) }
        defer { IOObjectRelease(gpu) }
        let stats = IORegistryEntryCreateCFProperty(gpu, "PerformanceStatistics" as CFString, nil, 0)?.takeRetainedValue() as? NSDictionary
        let percent = stats?["Device Utilization %"] as? Double ?? .nan
        let device = (0...100).contains(percent) ? percent : .nan
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(gpu, kIOServicePlane, &iterator) == KERN_SUCCESS else {
            self = Self()
            return (device, [:])
        }
        defer { IOObjectRelease(iterator) }
        var clients: [UInt64: Client] = [:]
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var id: UInt64 = 0
            guard let queues = IORegistryEntryCreateCFProperty(entry, "AppUsage" as CFString, nil, 0)?
                    .takeRetainedValue() as? [NSDictionary], !queues.isEmpty,
                  IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS, id != 0 else { continue }
            // The creator is fixed for the lifetime of this registry entry.
            let pid: pid_t
            if let client = previous[id] {
                pid = client.pid
            } else {
                guard let creator = IORegistryEntryCreateCFProperty(entry, "IOUserClientCreator" as CFString, nil, 0)?
                        .takeRetainedValue() as? String, creator.hasPrefix("pid "),
                      let owner = pid_t(creator.dropFirst(4).prefix { $0.isNumber }), owner > 0 else { continue }
                pid = owner
            }
            // Queue order is unstable, so compare a client's sum only while its queue count is stable.
            var total: UInt64 = 0
            for queue in queues {
                guard let time = queue["accumulatedGPUTime"] as? UInt64, time < UInt64.max - total else {
                    total = .max
                    break
                }
                total += time
            }
            if total != .max { clients[id] = Client(pid: pid, queues: queues.count, nanos: total) }
        }
        return (device, rates(clients, at: DispatchTime.now().uptimeNanoseconds))
    }
}
