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

    private static func start(_ arguments: [String], output: Pipe? = nil) throws -> Process {
        guard let cli = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
              let frameworks = Bundle.main.privateFrameworksURL else { throw CocoaError(.fileNoSuchFile) }
        let process = Process()
        process.executableURL = cli
        process.arguments = [frameworks.appendingPathComponent("MediaRemoteAdapter.framework").path] + arguments
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardOutput = output ?? FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    static func observe(_ update: @MainActor @Sendable (Self?) -> Void) async {
        let pipe = Pipe()
        guard let process = try? start(["stream", "--no-diff", "--debounce=80"], output: pipe) else { return }
        let center = NotificationCenter.default
        let token = center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            if process.isRunning { process.terminate() }
        }
        defer {
            center.removeObserver(token)
            if process.isRunning { process.terminate() }
        }
        await withTaskCancellationHandler {
            do {
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    guard !Task.isCancelled else { return }
                    await update(decode(Data(line.utf8), stream: true))
                }
            } catch { /* The widget falls back to the player when the stream ends. */ }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    static func current() -> Self? {
        let pipe = Pipe()
        guard let process = try? start(["get", "--no-artwork"], output: pipe),
              let data = try? pipe.fileHandleForReading.readToEnd() else { return nil }
        process.waitUntilExit()
        return process.terminationStatus == 0 ? decode(data) : nil
    }

    func toggle() -> Bool {
        // Commands address the system session. Don't affect a newly selected player.
        guard let active = Self.current(), active.appID == appID, active.title == title else { return false }
        guard active.playing == playing else { return true }
        guard let command = try? Self.start(["send", "2"]) else { return false }
        command.waitUntilExit()
        return command.terminationStatus == 0
    }
}
