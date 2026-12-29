import Foundation
import os

// The dispatch source owns its descriptor until the last read callback returns.
// A quiet long-lived stream must never block readers for other processes.
final class ProcessPipe: @unchecked Sendable {
    enum Mode { case lines(Int), lastLine(Int, @Sendable (Data) -> Void), collect(Int), diagnostic }
    private let source: DispatchSourceRead
    private var pending = Data() // Only touched on this pipe's serial queue.
    private var lastLine: Data?

    init(_ handle: FileHandle, _ mode: Mode,
         receive: @escaping @Sendable (Result<Data?, Error>) -> Void) throws {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "local.lumen.pipe"))
        source.setCancelHandler { try? handle.close() }
        source.setEventHandler { [weak self] in
            guard let self, !source.isCancelled else { return }
            var bytes = Data(count: max(1, Int(min(65536, source.data))))
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { return }
                receive(.failure(POSIXError(.EIO)))
                source.cancel()
                return
            }
            if count == 0 {
                source.cancel()
                switch mode {
                case .lines, .lastLine:
                    if pending.isEmpty { receive(.success(lastLine)) }
                    else { receive(.failure(URLError(.cannotParseResponse))) }
                case .collect, .diagnostic: receive(.success(pending))
                }
                return
            }
            bytes.count = count
            switch mode {
            case .lines(let limit), .lastLine(let limit, _):
                var start = bytes.startIndex
                while start < bytes.endIndex && !source.isCancelled {
                    let newline = bytes[start...].firstIndex(of: 10)
                    let end = newline.map { $0 + 1 } ?? bytes.endIndex
                    guard end - start <= limit - pending.count else {
                        source.cancel()
                        receive(.failure(URLError(.dataLengthExceedsMaximum)))
                        return
                    }
                    pending.append(bytes[start..<end])
                    if newline != nil {
                        if case .lastLine(_, let onLine) = mode {
                            if pending.contains(where: { $0 != 10 && $0 != 13 && $0 != 32 && $0 != 9 }) {
                                lastLine = pending
                            }
                            onLine(pending)
                        } else {
                            receive(.success(pending))
                        }
                        pending = Data()
                    }
                    start = end
                }
            case .collect(let limit):
                guard count <= limit - pending.count else {
                    source.cancel()
                    receive(.failure(URLError(.dataLengthExceedsMaximum)))
                    return
                }
                pending.append(bytes)
            case .diagnostic:
                pending.append(bytes.prefix(4096 - pending.count))
            }
        }
        source.resume()
    }

    func cancel() { source.cancel() }
    deinit { source.cancel() }
}

// One in-flight request and one continuous reader per helper. Never queue a stray
// reply for the next request, particularly when the payload is a password.
final class ProcessSession<Reply: Sendable>: @unchecked Sendable {
    private struct Pending {
        var busy = false
        var waiting: CheckedContinuation<Reply, Error>?
        var failure: Error?
        var generation = 0
        var stopped = false
    }
    let process: Process
    private let writer: DispatchIO
    private let reader: ProcessPipe
    private let state = OSAllocatedUnfairLock(initialState: Pending())

    init(_ process: Process, limit: Int, decode: @escaping @Sendable (Data) throws -> Reply?) throws {
        try Task.checkCancellation()
        self.process = process
        let input = Pipe(), output = Pipe()
        let handle = input.fileHandleForWriting
        guard fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw POSIXError(.EIO) }
        process.standardInput = input
        process.standardOutput = output
        if process.standardError == nil { process.standardError = FileHandle.nullDevice }
        reader = try ProcessPipe(output.fileHandleForReading, .lines(limit)) { [state] result in
            do {
                guard let line = try result.get() else { throw URLError(.networkConnectionLost) }
                guard let reply = try decode(line) else { return }
                let waiting = state.withLock { pending in
                    defer { pending.waiting = nil }
                    if pending.waiting == nil { pending.failure = URLError(.badServerResponse) }
                    return pending.waiting
                }
                waiting?.resume(returning: reply)
            } catch {
                Self.fail(state, error)
            }
        }
        try process.run()
        writer = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: .global()) { _ in
            try? handle.close()
        }
    }

    private static func fail(_ state: OSAllocatedUnfairLock<Pending>, _ error: Error, generation: Int? = nil) {
        let waiting = state.withLock { pending -> CheckedContinuation<Reply, Error>? in
            if let generation, pending.generation != generation || pending.waiting == nil { return nil }
            if pending.failure == nil { pending.failure = error }
            defer { pending.waiting = nil }
            return pending.waiting
        }
        waiting?.resume(throwing: error)
    }

    func request(_ bytes: Data, timeout: Duration) async throws -> Reply {
        try await request(bytes, deadline: .now + timeout)
    }

    func request(_ bytes: Data, deadline: ContinuousClock.Instant) async throws -> Reply {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
        // Only the caller that owns the request may cancel or stop this session.
        try state.withLock { pending in
            guard !pending.busy else { throw URLError(.resourceUnavailable) }
            pending.busy = true
        }
        var timer: Task<Void, Error>?
        defer {
            timer?.cancel()
            state.withLock { $0.busy = false }
        }
        let data = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
        do {
            let value = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Reply, Error>) in
                    let generation = state.withLock { pending -> Int? in
                        if let failure = pending.failure { waiting.resume(throwing: failure); return nil }
                        pending.generation &+= 1
                        pending.waiting = waiting
                        return pending.generation
                    }
                    guard let generation else { return }
                    timer = Task { [state] in
                        try await Task.sleep(until: deadline, tolerance: .zero)
                        Self.fail(state, URLError(.timedOut), generation: generation)
                    }
                    writer.write(offset: 0, data: data, queue: .global()) { [state] _, _, error in
                        if error != 0 { Self.fail(state, POSIXError(.EPIPE), generation: generation) }
                    }
                }
            } onCancel: { self.stop() }
            try Task.checkCancellation()
            return value
        } catch {
            stop()
            try Task.checkCancellation()
            throw error
        }
    }

    func stop() {
        let firstStop = state.withLock { pending in
            guard !pending.stopped else { return false }
            pending.stopped = true
            return true
        }
        guard firstStop else { return }
        Self.fail(state, CancellationError())
        writer.close(flags: .stop)
        reader.cancel()
        process.stopIfRunning()
    }

    deinit { stop() }
}
