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

    func capturedOutput(timeout: Duration) async throws -> (status: Int32, output: Data, diagnostic: Data) {
        enum Event: Sendable {
            case output(Data), diagnostic(Data), exit(Int32)
        }

        let stdout = Pipe(), stderr = Pipe()
        standardInput = FileHandle.nullDevice
        standardOutput = stdout
        standardError = stderr
        let (events, feed) = AsyncStream<Event>.makeStream()
        terminationHandler = { feed.yield(.exit($0.terminationStatus)) }
        try Task.checkCancellation()
        try run()
        let timer = Task {
            try await Task.sleep(for: timeout)
            feed.finish()
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            feed.yield(.output(data))
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            feed.yield(.diagnostic(data))
        }
        defer {
            timer.cancel()
            feed.finish()
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            if isRunning {
                terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    if self.isRunning { kill(self.processIdentifier, SIGKILL) }
                }
            }
        }
        // A process can exit before its last pipe data is delivered.
        var output = Data(), diagnostic = Data()
        var status: Int32?, outDone = false, errDone = false
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case .output(let data):
                outDone = data.isEmpty
                output.append(data)
            case .diagnostic(let data):
                errDone = data.isEmpty
                diagnostic.append(data.prefix(4096 - diagnostic.count))
            case .exit(let code): status = code
            }
            if let status, outDone, errDone { return (status, output, diagnostic) }
        }
        try Task.checkCancellation()
        throw URLError(.timedOut)
    }
}
