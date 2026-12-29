import AVFoundation
import UniformTypeIdentifiers

// Displays can start together, before either has a player to share. Coalesce just the pending work.
@MainActor
final class WallpaperVideoLoad<Value: Sendable> {
    private let installer = WallpaperRuntime.Installer()
    private var value: Value?

    static func shared(_ file: URL, in loads: NSMapTable<NSURL, WallpaperVideoLoad>,
                       load: @escaping @Sendable (URL) async throws -> Value) async throws -> Value {
        let pending = loads.object(forKey: file as NSURL) ?? WallpaperVideoLoad()
        loads.setObject(pending, forKey: file as NSURL)
        if let result = pending.value { return result }
        try await pending.installer.run {
            let result = try await load(file)
            try Task.checkCancellation()
            await MainActor.run { pending.value = result }
        }
        guard let result = pending.value else { throw CancellationError() }
        return result
    }
}

// AVURLAsset's resource loader only holds a weak reference to its delegate.
final class WallpaperVideoMemory: NSObject, AVAssetResourceLoaderDelegate, Sendable {
    private let bytes: Data
    private let type: String

    init(file: URL) async throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var info = stat()
        guard fstat(input.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_size <= ProcessInfo.processInfo.physicalMemory / 8 else {
            throw LumenError("视频为空或超过物理内存的八分之一，请关闭预载后重试。")
        }
        do { bytes = try input.readWallpaperBytes(Int(info.st_size)) }
        catch CocoaError.fileReadCorruptFile { throw LumenError("视频预载中断，请检查文件。") }
        type = UTType(filenameExtension: file.pathExtension)?.identifier ?? UTType.movie.identifier
    }

    func asset(for file: URL) -> AVURLAsset {
        let url = URL(string: "lumen-video://memory/")!.appending(path: UUID().uuidString).appending(path: file.lastPathComponent)
        let asset = wallpaperVideoAsset(url)
        asset.resourceLoader.setDelegate(self, queue: DispatchQueue(label: "local.lumen.video.memory"))
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loading: AVAssetResourceLoadingRequest) -> Bool {
        guard !loading.isCancelled, !loading.isFinished else { return false }
        if let info = loading.contentInformationRequest {
            info.contentType = type
            info.contentLength = Int64(bytes.count)
            info.isByteRangeAccessSupported = true
            info.isEntireLengthAvailableOnDemand = true
        }
        if let request = loading.dataRequest {
            let offset = max(request.requestedOffset, request.currentOffset)
            guard request.requestedOffset >= 0, offset <= bytes.count, request.requestedLength >= 0 else {
                loading.finishLoading(with: URLError(.badServerResponse))
                return true
            }
            let start = Int(request.requestedOffset)
            let end = request.requestsAllDataToEndOfResource ? bytes.count : start + min(request.requestedLength, bytes.count - start)
            var cursor = Int(offset)
            while cursor < end && !loading.isCancelled && !loading.isFinished {
                let next = min(end, cursor + (1 << 20))
                autoreleasepool { request.respond(with: bytes[cursor..<next]) }
                cursor = next
            }
        }
        if !loading.isCancelled, !loading.isFinished { loading.finishLoading() }
        return true
    }
}

// The last display releases the converted copy. The original is never modified.
final class WallpaperVideoConversion: Sendable {
    private static let directory = FileManager.default.temporaryDirectory.appending(path: "LumenVideo", directoryHint: .isDirectory)
    private let folder: URL
    let file: URL

    static func removeAbandoned(in root: URL = directory) {
        let parent = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for entry in entries {
            let name = entry.split(separator: "-", maxSplits: 1)
            guard name.count == 2, let pid = pid_t(name[0]), pid > 0, UUID(uuidString: String(name[1])) != nil,
                  kill(pid, 0) != 0, errno == ESRCH else { continue }
            let fd = openat(parent, entry, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            unlinkat(fd, "video.mp4", 0)
            close(fd)
            unlinkat(parent, entry, AT_REMOVEDIR)
        }
    }

    init(source: URL) async throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard (try Self.directory.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else {
            throw LumenError("无法创建视频转码临时目录。")
        }
        let stage = Self.directory.appending(path: "\(getpid())-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let output = stage.appending(path: "video.mp4")
        do {
            try Task.checkCancellation()
            if #available(macOS 14.2, *) {
                let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/LumenVideo")
                guard let signature = LumenSignature(validateResources: true, nested: true),
                      signature.verifies(helper, identifier: "local.lumen.launcher.video") else {
                    throw LumenError("无法验证视频转码组件，请重新安装 Lumen。")
                }
                let process = Process()
                process.executableURL = helper
                process.arguments = [source.path, output.path]
                process.environment = ["PATH": "/usr/bin:/bin"]
                let result = try await process.capturedOutput(timeout: .seconds(600), limit: 4096)
                guard result.status == 0 else { throw URLError(.cannotDecodeContentData) }
            } else {
                try await Self.export(source, to: output)
            }
            try Task.checkCancellation()
            folder = stage
            file = output
        } catch {
            try? FileManager.default.removeItem(at: stage)
            try Task.checkCancellation()
            throw (error as? LumenError) ?? LumenError("视频无法解码，自动转为 H.264 失败。")
        }
    }

    @MainActor private static func export(_ source: URL, to output: URL) async throws {
        guard let session = AVAssetExportSession(asset: wallpaperVideoAsset(source), presetName: AVAssetExportPresetHighestQuality)
        else { throw URLError(.cannotDecodeContentData) }
        session.outputFileType = .mp4
        session.outputURL = output
        let cancel: @MainActor @Sendable () -> Void = { session.cancelExport() }
        let timeout = Task { try await Task.sleep(for: .seconds(600)); cancel() }
        defer { timeout.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { completion in session.exportAsynchronously { completion.resume() } }
        } onCancel: {
            Task { @MainActor in cancel() }
        }
        guard session.status == .completed else { throw URLError(.cannotDecodeContentData) }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}
