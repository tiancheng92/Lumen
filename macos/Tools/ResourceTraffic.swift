import Foundation
import os

struct ResourceTraffic {
    struct Bytes {
        var down = 0.0
        var up = 0.0
    }

    struct Batch {
        var interval = 0.0
        var rates: [pid_t: Bytes] = [:]
        var pending: [pid_t: Bytes] = [:]
    }

    struct Stream {
        var interval: TimeInterval = 1
        private var header: TimeInterval?
        private var reversed = false
        private var batch = Batch()

        mutating func accept(_ line: Data, now: TimeInterval) {
            let text = String(decoding: line, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("time,") {
                let fields = text.split(separator: ",")
                guard fields == ["time", "bytes_in", "bytes_out"] || fields == ["time", "bytes_out", "bytes_in"] else {
                    header = nil
                    batch = Batch()
                    return
                }
                reversed = fields[1] == "bytes_out"
                batch.interval = header.map { now - $0 } ?? 0
                header = now
                batch.rates.removeAll(keepingCapacity: true)
                return
            }
            // The first -d report contains totals from before we started observing.
            guard batch.interval > 0, let comma = text.firstIndex(of: ",") else { return }
            let fields = text[comma...].split(separator: ",").suffix(3)
            guard fields.count == 3, let process = fields.first, let dot = process.lastIndex(of: "."),
                  let pid = pid_t(process[process.index(after: dot)...]), pid > 0,
                  let first = UInt64(fields[fields.startIndex + 1]), let second = UInt64(fields[fields.startIndex + 2]),
                  batch.pending.count < 131072 else { return }
            let bytes = Bytes(down: Double(reversed ? second : first), up: Double(reversed ? first : second))
            batch.rates[pid] = Bytes(down: bytes.down / batch.interval, up: bytes.up / batch.interval)
            batch.pending[pid, default: Bytes()].down += bytes.down
            batch.pending[pid, default: Bytes()].up += bytes.up
        }

        mutating func take(now: TimeInterval) -> Batch? {
            guard let header, now - header < interval + 1.5, batch.interval > 0 else { return nil }
            defer { batch.pending = [:] }
            return batch
        }
    }

    private let process = Process()
    private let reader: ProcessPipe
    private let stream = OSAllocatedUnfairLock(initialState: Stream())

    init(interval: Int) throws {
        // nettop block-buffers pipes. A terminal flushes each CSV row as it arrives.
        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw POSIXError(.EIO) }
        let input = FileHandle(fileDescriptor: master, closeOnDealloc: true)
        let output = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        defer { try? output.close() }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        stream.withLock { $0.interval = Double(interval) }
        process.arguments = ["-P", "-n", "-x", "-d", "-L", "0", "-s", String(interval), "-J", "time,bytes_in,bytes_out"]
        // EOF on stdin makes nettop spin even in logging mode.
        process.standardInput = output
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        reader = try ProcessPipe(input, .lines(4096)) { [stream] result in
            if case .success(let line?) = result {
                stream.withLock { $0.accept(line, now: ProcessInfo.processInfo.systemUptime) }
            }
        }
        try process.run()
    }

    func take() -> Batch? {
        guard process.isRunning else { return nil }
        return stream.withLock { $0.take(now: ProcessInfo.processInfo.systemUptime) }
    }

    func stop() {
        reader.cancel()
        process.stopIfRunning()
    }
}
