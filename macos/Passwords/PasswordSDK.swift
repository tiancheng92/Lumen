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
        guard let signature = LumenSignature(validateResources: false),
              signature.verifies(url, identifier: "local.lumen.launcher.1password") else {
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
        let channel: ProcessSession<Data>
        var process: Process { channel.process }
        var busy = false
        var expiry: Task<Void, Never>?

        init(_ process: Process) throws {
            channel = try ProcessSession(process, limit: 32 * 1024 * 1024) { $0 }
        }

        func stop() {
            expiry?.cancel()
            channel.stop()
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
        catch is CancellationError { throw CancellationError() }
        catch {
            LumenLog.passwords.error("Helper validation or start failed")
            throw error as? LumenError ?? LumenError("无法启动 1Password 组件。")
        }
        guard !session.busy else { throw LumenError("正在读取 1Password，请稍后再试。") }
        sessions[account] = session
        session.busy = true
        session.expiry?.cancel()
        defer { session.busy = false }
        do {
            var line = try JSONEncoder().encode(request)
            line.append(10)
            let data = try await session.channel.request(line, timeout: .seconds(request.action == "list" ? 30 : 60))
            guard sessions[account] === session else { throw CancellationError() }
            session.expiry = Task { [process = session.process] in
                do { try await Task.sleep(for: .seconds(600)) } catch { return }
                remove(account, process: process)
            }
            return data
        } catch {
            remove(account, process: session.process)
            if error is CancellationError { throw error }
            LumenLog.passwords.error("Helper request failed, code \((error as NSError).code)")
            switch (error as? URLError)?.code {
            case .timedOut: throw LumenError("1Password 读取超时，请检查授权窗口和网络后重试。")
            case .dataLengthExceedsMaximum: throw LumenError("1Password 返回的数据过大。")
            case .networkConnectionLost: throw LumenError("1Password 连接已中断，请重试。")
            default: throw LumenError("1Password 通信失败，请重试。")
            }
        }
    }
}
