import Foundation
import Security

// OCR and the music CLI depend on signed resources. Media checks its script separately.
struct LumenSignature {
    private let app: SecStaticCode
    private let certificate: SecCertificate

    init?(validateResources: Bool, nested: Bool = false) {
        var flags: SecCSFlags = validateResources ? [] : SecCSFlags(rawValue: kSecCSDoNotValidateResources)
        if nested { flags = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate) }
        guard let owner = Self.validate(Bundle.main.bundleURL, "local.lumen.launcher", flags: flags) else { return nil }
        (app, certificate) = owner
    }

    private static func validate(_ url: URL, _ identifier: String, flags: SecCSFlags = []) -> (SecStaticCode, SecCertificate)? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any], fields[kSecCodeInfoIdentifier as String] as? String == identifier,
              let chain = fields[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = chain.first else { return nil }
        return (code, leaf)
    }

    static func developerSigned(_ url: URL, identifier: String, team: String) -> Bool {
        let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        var code: SecStaticCode?
        let flags = SecCSFlags()
        guard SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
    }

    func verifies(_ url: URL, identifier: String, nested: Bool = false) -> Bool {
        let flags = nested ? SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate) : []
        guard let (_, leaf) = Self.validate(url, identifier, flags: flags) else { return false }
        return CFEqual(certificate, leaf)
    }

    func verifiesScript(_ url: URL) -> Bool {
        // A second media command can run after waiting for the first process to exit.
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_size <= 1024 * 1024, let data = try? file.read(upToCount: Int(info.st_size)),
              data.count == info.st_size else { return false }
        let path = "Resources/" + url.lastPathComponent
        return SecCodeValidateFileResource(app, path as CFString, data as CFData, []) == errSecSuccess
    }
}

extension Process {
    func stopIfRunning() {
        guard isRunning else { return }
        terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if self.isRunning { kill(self.processIdentifier, SIGKILL) }
        }
    }

    func capturedOutput(timeout: Duration, limit: Int = 8 * 1024 * 1024, input: Data? = nil,
                        onLine: (@Sendable (Data) -> Void)? = nil) async throws
        -> (status: Int32, output: Data, diagnostic: Data) {
        enum Event: Sendable {
            case output(Data), diagnostic(Data), exit(Int32)
        }
        let stdout = Pipe(), stderr = Pipe()
        if let input {
            // Prefill only a small secret. Never block on a child that hasn't started reading.
            let pipe = Pipe()
            let writer = pipe.fileHandleForWriting
            defer { try? writer.close() }
            guard input.count <= 8192, fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) != -1,
                  input.withUnsafeBytes({ Darwin.write(writer.fileDescriptor, $0.baseAddress, $0.count) }) == input.count
            else { throw POSIXError(.EIO) }
            standardInput = pipe
        } else {
            standardInput = FileHandle.nullDevice
        }
        standardOutput = stdout
        standardError = stderr
        let (events, feed) = AsyncThrowingStream<Event, Error>.makeStream()
        terminationHandler = { feed.yield(.exit($0.terminationStatus)) }
        try Task.checkCancellation()
        // In streaming mode, bound each line and return only the last complete event.
        let mode = onLine.map { ProcessPipe.Mode.lastLine(limit, $0) } ?? .collect(limit)
        let out = try ProcessPipe(stdout.fileHandleForReading, mode) { result in
            do { feed.yield(.output(try result.get() ?? Data())) } catch { feed.finish(throwing: error) }
        }
        let err = try ProcessPipe(stderr.fileHandleForReading, .diagnostic) { result in
            do { feed.yield(.diagnostic(try result.get() ?? Data())) } catch { feed.finish(throwing: error) }
        }
        try run()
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
