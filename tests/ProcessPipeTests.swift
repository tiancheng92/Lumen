import AppKit
import os

private func helper(_ script: String) -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script]
    return process
}

private func waitForProcess(_ process: Process, running: Bool) async throws {
    let end = ContinuousClock.now + .seconds(2)
    while process.isRunning != running && ContinuousClock.now < end {
        try await Task.sleep(for: .milliseconds(5))
    }
    expectEqual(process.isRunning, running)
}

private func testCancelDuringRead() async throws {
    let pipe = Pipe()
    let fd = pipe.fileHandleForReading.fileDescriptor
    let state = OSAllocatedUnfairLock(initialState: (reader: ProcessPipe?.none, lines: [Data]()))
    let flags = fcntl(fd, F_GETFL)
    let reader = try ProcessPipe(pipe.fileHandleForReading, .lines(16)) { result in
        guard case .success(let line?) = result else { preconditionFailure("Unexpected pipe event") }
        state.withLock {
            $0.lines.append(line)
            $0.reader?.cancel()
        }
    }
    expectEqual(fcntl(fd, F_GETFL), flags | O_NONBLOCK)
    state.withLock { $0.reader = reader }
    defer { state.withLock { $0.reader = nil } }
    try pipe.fileHandleForWriting.write(contentsOf: Data("first\nsecond\nthird\n".utf8))
    // The source closes the descriptor after its last read callback returns.
    let end = ContinuousClock.now + .seconds(2)
    while fcntl(fd, F_GETFL) != -1 && ContinuousClock.now < end {
        try await Task.sleep(for: .milliseconds(5))
    }
    precondition(fcntl(fd, F_GETFL) == -1)
    expectEqual(state.withLock { $0.lines }, [Data("first\n".utf8)])
}

private func testSessionAdmission() async throws {
    let ready = OSAllocatedUnfairLock(initialState: false)
    let release = DispatchSemaphore(value: 0)
    let process = helper("read -r x; echo ready; echo \"$x\"; read -r y; echo \"$y\"")
    let channel = try ProcessSession(process, limit: 64) { data -> Data? in
        guard data == Data("ready\n".utf8) else { return data }
        ready.withLock { $0 = true }
        _ = release.wait(timeout: .now() + 3)
        return nil
    }
    defer { release.signal(); channel.stop() }
    let first = Task { try await channel.request(Data("first\n".utf8), timeout: .seconds(4)) }
    let end = ContinuousClock.now + .seconds(2)
    while !ready.withLock({ $0 }) && ContinuousClock.now < end {
        try await Task.sleep(for: .milliseconds(5))
    }
    precondition(ready.withLock { $0 })
    do {
        _ = try await channel.request(Data("busy\n".utf8), timeout: .seconds(1))
        preconditionFailure("Concurrent request accepted")
    } catch let error as URLError { expectEqual(error.code, .resourceUnavailable) }
    release.signal()
    expectEqual(try await first.value, Data("first\n".utf8))
    for timeout in [Duration.zero, .milliseconds(-1)] {
        do {
            _ = try await channel.request(Data("expired\n".utf8), timeout: timeout)
            preconditionFailure("Expired request accepted")
        } catch let error as URLError { expectEqual(error.code, .timedOut) }
    }
    expectEqual(try await channel.request(Data("next\n".utf8), timeout: .seconds(2)), Data("next\n".utf8))
}

@MainActor func testProcessPipes() async throws {
    let invalid = FileHandle(fileDescriptor: Int32.max, closeOnDealloc: false)
    do {
        _ = try ProcessPipe(invalid, .diagnostic) { _ in preconditionFailure("Invalid descriptor started reading") }
        preconditionFailure("Invalid pipe descriptor accepted")
    } catch let error as POSIXError { expectEqual(error.code, .EBADF) }
    try await testSessionAdmission()
    try await testCancelDuringRead()
    let result = try await helper("printf ok; /usr/bin/head -c 9000 /dev/zero >&2; exit 7")
        .capturedOutput(timeout: .seconds(2), limit: 2)
    expectEqual(result.status, 7)
    expectEqual(result.output, Data("ok".utf8))
    expectEqual(result.diagnostic.count, 4096)
    let secret = Data(repeating: 42, count: 8192)
    let echoed = try await helper("/bin/cat").capturedOutput(timeout: .seconds(2), input: secret)
    expectEqual(echoed.output, secret)
    do {
        _ = try await helper("/bin/cat").capturedOutput(timeout: .seconds(2), input: secret + Data([42]))
        preconditionFailure("Overlong secret accepted")
    } catch is POSIXError {}
    let large = try await helper("/usr/bin/head -c 1048576 /dev/zero; printf end; printf warn >&2")
        .capturedOutput(timeout: .seconds(3))
    expectEqual(large.output.count, 1_048_579)
    expectEqual(large.output.suffix(3), Data("end".utf8))
    expectEqual(large.diagnostic, Data("warn".utf8))
    let ocr = Process()
    ocr.executableURL = Bundle.main.bundleURL.appendingPathComponent("LumenOCR")
    ocr.arguments = ["invalid-argument"]
    let failure = try await ocr.capturedOutput(timeout: .seconds(3))
    expectEqual(failure.status, 10)
    expectEqual(failure.diagnostic, Data("ocr:Arguments\n".utf8))
    precondition(failure.output.isEmpty)
    do {
        _ = try await helper("exec /usr/bin/yes").capturedOutput(timeout: .seconds(5), limit: 4096)
        preconditionFailure("Unbounded stdout accepted")
    } catch let error as URLError {
        expectEqual(error.code, .dataLengthExceedsMaximum)
    }
    let silent = helper("exec /bin/sleep 20")
    let wait = Task { try await silent.capturedOutput(timeout: .seconds(60)) }
    try await waitForProcess(silent, running: true)
    wait.cancel()
    do {
        _ = try await wait.value
        preconditionFailure("Cancellation ignored")
    } catch is CancellationError {}
    try await waitForProcess(silent, running: false)

    let hanging = helper("exec /bin/sleep 20")
    do {
        _ = try await hanging.capturedOutput(timeout: .milliseconds(100))
        preconditionFailure("A silent command did not time out")
    } catch let error as URLError { expectEqual(error.code, .timedOut) }
    try await waitForProcess(hanging, running: false)

    let stalled = helper("trap '' TERM; exec /bin/sleep 20")
    let session = try ProcessSession(stalled, limit: 64) { $0 }
    let start = ContinuousClock.now
    do {
        _ = try await session.request(Data(count: 4 * 1024 * 1024), timeout: .milliseconds(150))
        preconditionFailure("Blocked writer did not time out")
    } catch let error as URLError {
        expectEqual(error.code, .timedOut)
    }
    precondition(ContinuousClock.now - start < .seconds(1))
    try await waitForProcess(stalled, running: false)
    for (script, code) in [("read x; printf abc", URLError.cannotParseResponse),
                           ("read x; printf '123456789\\n'", URLError.dataLengthExceedsMaximum)] {
        let channel = try ProcessSession(helper(script), limit: 8) { $0 }
        do {
            _ = try await channel.request(Data("x\n".utf8), timeout: .seconds(2))
            preconditionFailure("Bad frame accepted")
        } catch let error as URLError { expectEqual(error.code, code) }
    }

    let store = try Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(atPath: store.directory) }
    let usage = try CodexUsage(store: store)
    let cli = helper("read init; exec /bin/sleep 20")
    let refreshing = Task { await usage.refresh { try await CodexReply.readLimits(using: cli) } }
    try await waitForProcess(cli, running: true)
    refreshing.cancel()
    await refreshing.value
    try await waitForProcess(cli, running: false)
    precondition(usage.error == nil && usage.nextRefresh <= .now)
    await usage.refresh { [CodexWindow(remaining: 55, minutes: 300, reset: nil)] }
    expectEqual(usage.windows.first?.remaining, 55)
    print("Pipe framing, bounded output, cancellation, forced exit and Codex retry OK")
}
