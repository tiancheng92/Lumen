import Foundation
import Security

extension Process {
    static func signedByLumen(_ url: URL, identifier: String) -> Bool {
        func signer(_ url: URL, _ identifier: String) -> SecCertificate? {
            var code: SecStaticCode?
            var info: CFDictionary?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess,
                  SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let fields = info as? [String: Any], fields[kSecCodeInfoIdentifier as String] as? String == identifier,
                  let chain = fields[kSecCodeInfoCertificates as String] as? [SecCertificate] else { return nil }
            return chain.first
        }
        guard let owner = signer(Bundle.main.bundleURL, "local.lumen.launcher"),
              let component = signer(url, identifier) else { return false }
        return CFEqual(owner, component)
    }

    func stopIfRunning() {
        guard isRunning else { return }
        terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if self.isRunning { kill(self.processIdentifier, SIGKILL) }
        }
    }

    func capturedOutput(timeout: Duration, limit: Int = 8 * 1024 * 1024) async throws
        -> (status: Int32, output: Data, diagnostic: Data) {
        enum Event: Sendable {
            case output(Data), diagnostic(Data), exit(Int32)
        }
        let stdout = Pipe(), stderr = Pipe()
        standardInput = FileHandle.nullDevice
        standardOutput = stdout
        standardError = stderr
        let (events, feed) = AsyncThrowingStream<Event, Error>.makeStream()
        terminationHandler = { feed.yield(.exit($0.terminationStatus)) }
        try Task.checkCancellation()
        try run()
        let out = ProcessPipe(stdout.fileHandleForReading, .collect(limit)) { result in
            do { feed.yield(.output(try result.get() ?? Data())) } catch { feed.finish(throwing: error) }
        }
        let err = ProcessPipe(stderr.fileHandleForReading, .diagnostic) { result in
            do { feed.yield(.diagnostic(try result.get() ?? Data())) } catch { feed.finish(throwing: error) }
        }
        let timer = Task {
            try await Task.sleep(for: timeout)
            feed.finish(throwing: URLError(.timedOut))
        }
        defer {
            timer.cancel()
            feed.finish()
            out.cancel()
            err.cancel()
            stopIfRunning()
        }
        // A process can exit before its last pipe data is delivered.
        var output: Data?, diagnostic: Data?, status: Int32?
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .output(let data): output = data
            case .diagnostic(let data): diagnostic = data
            case .exit(let code): status = code
            }
            if let status, let output, let diagnostic { return (status, output, diagnostic) }
        }
        throw CancellationError()
    }
}
