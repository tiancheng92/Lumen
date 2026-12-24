import AppKit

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

@MainActor func testProcessPipes() async throws {
    let result = try await helper("printf ok; /usr/bin/head -c 9000 /dev/zero >&2; exit 7")
        .capturedOutput(timeout: .seconds(2), limit: 2)
    expectEqual(result.status, 7)
    expectEqual(result.output, Data("ok".utf8))
    expectEqual(result.diagnostic.count, 4096)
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
