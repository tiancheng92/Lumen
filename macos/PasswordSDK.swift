import Foundation

// The desktop SDK keeps a process-wide account binding. Never share a worker between accounts.
actor PasswordSDK {
    static let shared = PasswordSDK()
    private let makeProcess: @Sendable () throws -> Process
    private var sessions: [String: Session] = [:]

    init(makeProcess: @escaping @Sendable () throws -> Process = PasswordSDK.helper) {
        self.makeProcess = makeProcess
    }

    private static func helper() throws -> Process {
        let app = Bundle.main.bundleURL
        let url = app.appending(path: "Contents/Helpers/Lumen1Password")
        guard Process.signedByLumen(url, identifier: "local.lumen.launcher.1password") else {
            throw LumenError("无法验证 Lumen 的 1Password 组件签名。")
        }
        let libraries = ["/Applications", NSHomeDirectory() + "/Applications"].map {
            URL(fileURLWithPath: $0 + "/1Password.app/Contents/Frameworks/libop_sdk_ipc_client.dylib")
        }
        guard let library = libraries.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              OnePassword.signed(library, identifier: "libop_sdk_ipc_client") else {
            throw LumenError("未找到签名有效的 1Password SDK。请安装或更新 1Password 8。")
        }
        let process = Process()
        process.executableURL = url
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.environment = ["HOME": NSHomeDirectory(), "USER": NSUserName(), "PATH": "/usr/bin:/bin",
                               "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8", "GOTRACEBACK": "none",
                               "LUMEN_VERSION": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"]
        return process
    }

    private final class Session {
        let process: Process
        let input: FileHandle
        let output: FileHandle
        let (chunks, feed) = AsyncThrowingStream<Data, Error>.makeStream()
        var busy = false
        var expiry: Task<Void, Never>?

        init(_ process: Process) throws {
            self.process = process
            let stdin = Pipe(), stdout = Pipe()
            input = stdin.fileHandleForWriting
            output = stdout.fileHandleForReading
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw LumenError("无法建立 1Password 通信管道。")
            }
            try process.run()
            output.readabilityHandler = { [feed] handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    feed.finish()
                } else { feed.yield(data) }
            }
        }

        func stop() {
            expiry?.cancel()
            output.readabilityHandler = nil
            feed.finish()
            try? input.close()
            if process.isRunning {
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [process] in
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
    }

    func close() {
        for session in sessions.values { session.stop() }
        sessions.removeAll()
    }

    private func remove(_ account: String, process: Process) {
        guard sessions[account]?.process === process else { return }
        sessions.removeValue(forKey: account)?.stop()
    }

    func request(_ request: PasswordRequest) async throws -> Data {
        try Task.checkCancellation()
        let account = request.account
        if let existing = sessions[account], !existing.process.isRunning { remove(account, process: existing.process) }
        let session: Session
        do { session = try sessions[account] ?? Session(makeProcess()) }
        catch let error as LumenError { throw error }
        catch { throw LumenError("无法启动 1Password 组件。") }
        guard !session.busy else { throw LumenError("正在读取 1Password，请稍后再试。") }
        sessions[account] = session
        session.busy = true
        session.expiry?.cancel()
        let timer = Task { [feed = session.feed] in
            try await Task.sleep(for: .seconds(request.action == "list" ? 30 : 60))
            feed.finish(throwing: LumenError("1Password 读取超时，请检查授权窗口和网络后重试。"))
        }
        defer {
            timer.cancel()
            session.busy = false
        }
        do {
            try Task.checkCancellation()
            var line = try JSONEncoder().encode(request)
            line.append(UInt8(ascii: "\n"))
            try session.input.write(contentsOf: line)
            var data = Data()
            for try await chunk in session.chunks {
                try Task.checkCancellation()
                guard data.count + chunk.count <= 32 * 1024 * 1024 else { throw LumenError("1Password 返回的数据过大。") }
                data.append(chunk)
                guard chunk.last == UInt8(ascii: "\n") else { continue }
                guard sessions[account] === session else { throw CancellationError() }
                session.expiry = Task { [process = session.process] in
                    do { try await Task.sleep(for: .seconds(600)) } catch { return }
                    remove(account, process: process)
                }
                return data
            }
            try Task.checkCancellation()
            throw LumenError("1Password 连接已中断，请重试。")
        } catch {
            remove(account, process: session.process)
            if error is CancellationError || error is LumenError { throw error }
            throw LumenError("1Password 通信失败，请重试。")
        }
    }
}
