import AppKit
import ImageIO

struct NowPlayingSession: Sendable {
    let appID: String
    let title: String
    let playing: Bool
    let artwork: CGImage?

    private struct Metadata: Decodable {
        let bundleIdentifier: String
        let parentApplicationBundleIdentifier: String?
        let title: String
        let playing: Bool
        let artworkData: String?
    }

    private struct Update: Decodable { let payload: Metadata }

    static func decode(_ data: Data, stream: Bool = false) -> Self? {
        let decoder = JSONDecoder()
        let metadata = stream ? try? decoder.decode(Update.self, from: data).payload
                              : try? decoder.decode(Metadata.self, from: data)
        guard let metadata else { return nil }
        let appID = metadata.parentApplicationBundleIdentifier ?? metadata.bundleIdentifier
        let title = metadata.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appID.isEmpty, !title.isEmpty else { return nil }
        return Self(appID: appID, title: title, playing: metadata.playing, artwork: thumbnail(metadata.artworkData))
    }

    private static func thumbnail(_ encoded: String?) -> CGImage? {
        guard let encoded, encoded.utf8.count <= 16 * 1024 * 1024, let data = Data(base64Encoded: encoded),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 192,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    private static func adapter(_ arguments: [String], signedBy signature: LumenSignature?) throws -> Process {
        guard let cli = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
              let frameworks = Bundle.main.privateFrameworksURL else { throw CocoaError(.fileNoSuchFile) }
        let framework = frameworks.appendingPathComponent("MediaRemoteAdapter.framework")
        guard let signature, signature.verifies(framework, identifier: "com.vandenbe.MediaRemoteAdapter"),
              signature.verifiesScript(cli) else {
            LumenLog.media.error("Adapter signature mismatch")
            throw CocoaError(.fileReadNoPermission)
        }
        let process = Process()
        process.executableURL = cli
        process.arguments = [framework.path] + arguments
        process.environment = ["PATH": "/usr/bin:/bin"]
        return process
    }

    static func observe(_ update: @MainActor @Sendable (Self?) -> Void) async {
        do {
            let process = try adapter(["stream", "--no-diff", "--debounce=80"],
                                      signedBy: LumenSignature(validateResources: false))
            let center = NotificationCenter.default
            let token = center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
                process.stopIfRunning()
            }
            defer { center.removeObserver(token) }
            try await observe(process, update)
        } catch {
            if !Task.isCancelled { LumenLog.media.error("Media stream failed, code \((error as NSError).code)") }
        }
    }

    static func observe(_ process: Process, _ update: @MainActor @Sendable (Self?) -> Void) async throws {
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        // Full snapshots supersede one another while the UI is busy.
        let (lines, feed) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let reader = try ProcessPipe(pipe.fileHandleForReading, .lines(20 * 1024 * 1024)) { result in
            switch result {
            case .success(let line?): feed.yield(line)
            case .success(nil): feed.finish()
            case .failure(let error): feed.finish(throwing: error)
            }
        }
        try process.run()
        defer {
            reader.cancel()
            feed.finish()
            process.stopIfRunning()
        }
        for try await line in lines {
            try Task.checkCancellation()
            await update(decode(line, stream: true))
        }
    }

    private static func command(_ arguments: [String], signedBy signature: LumenSignature?) async -> Data? {
        do {
            let process = try adapter(arguments, signedBy: signature)
            let result = try await process.capturedOutput(timeout: .seconds(3), limit: 1024 * 1024)
            guard result.status == 0 else {
                LumenLog.media.error("Adapter exited with status \(result.status)")
                return nil
            }
            return result.output
        } catch {
            if !Task.isCancelled { LumenLog.media.error("Media command failed, code \((error as NSError).code)") }
            return nil
        }
    }

    static func current() async -> Self? {
        await current(signedBy: LumenSignature(validateResources: false))
    }

    private static func current(signedBy signature: LumenSignature?) async -> Self? {
        guard let data = await command(["get", "--no-artwork"], signedBy: signature) else { return nil }
        return decode(data)
    }

    func toggle() async -> Bool {
        // Commands address the system session. Don't affect a newly selected player.
        let signature = LumenSignature(validateResources: false)
        guard let active = await Self.current(signedBy: signature),
              active.appID == appID, active.title == title else { return false }
        guard active.playing == playing else { return true }
        return await Self.command(["send", "2"], signedBy: signature) != nil
    }
}
