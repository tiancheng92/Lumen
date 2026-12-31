import AppKit
import CryptoKit

// Map an immutable clone, so replacing or truncating a workshop file cannot invalidate a running scene.
actor WallpaperScenePackages {
    static let shared = WallpaperScenePackages()
    private let active = NSMapTable<NSURL, Snapshot>.strongToWeakObjects()

    final class Snapshot: Sendable {
        let file = URL.temporaryDirectory.appending(path: "lumen-pkg-\(UUID())")
        let version: stat

        init?(_ descriptor: Int32, _ version: stat) {
            self.version = version
            guard fclonefileat(descriptor, AT_FDCWD, file.path, UInt32(CLONE_NOOWNERCOPY)) == 0 else { return nil }
        }

        deinit { try? FileManager.default.removeItem(at: file) }
    }

    func snapshot(_ source: URL) -> Snapshot? {
        let descriptor = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
        if let existing = active.object(forKey: source as NSURL) {
            let old = existing.version
            if old.st_dev == info.st_dev, old.st_ino == info.st_ino, old.st_size == info.st_size,
               old.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec, old.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec {
                return existing
            }
        }
        guard let copy = Snapshot(descriptor, info) else { return nil }
        active.setObject(copy, forKey: source as NSURL)
        return copy
    }
}

@MainActor
final class WallpaperScene: WallpaperPlayback, WallpaperAudioClient {
    private struct Message: Decodable, Sendable {
        let event: String
        let display: UInt32?
        let needed, ok, timeline, mirrored: Bool?
        let fps, gpuMS: Double?
        let name, value, token: String?
        let values: [String: String]?
    }

    private static let children = NSHashTable<Process>.weakObjects()
    private static func updateAudioFilter() {
        if #available(macOS 14.2, *) {
            WallpaperSpectrum.excludeScenes(Set(children.allObjects.filter(\.isRunning).map(\.processIdentifier)))
        }
    }
    private static let renderers = NSHashTable<Renderer>.weakObjects()
    private static var starting = [[String]: [UUID: CheckedContinuation<Void, Never>]]()
    private var renderer: Renderer?
    private let display: UInt32?
    private(set) var isMirror = false
    private var requestedMirrorLeader: UInt32?
    private var mirrorLeaderID: UInt32?
    private var screenPixels = CGSize.zero
    private var maxFPS = 60
    private var pending: CheckedContinuation<Void, Error>?
    private var requestedActivation = false
    private var initialProperties: [String: WallpaperValue] = [:]
    private var currentProperties: [String: WallpaperValue] = [:]
    private var propertyTypes = [String: String]()
    private var shortcuts = [String: WallpaperValue]()
    private var replies = [String: CheckedContinuation<Message, Error>]()
    private var options = WallpaperRenderOptions.defaults(.scene)
    private var spectrum = false
    private var audioDemand = false
    private var mediaProgress = true
    private var sentAudio = SpectrumFrames()
    private var mediaTask: Task<Void, Never>?
    private var paused = false
    private var soundEnabled = false
    private var onFailure: (@MainActor () -> Void)?

    static func start(directory: URL, entry: URL, screen: NSScreen, initiallyPaused: Bool,
                      properties: [String: WallpaperValue] = [:], colorKeys: Set<String> = [],
                      textureKeys: Set<String> = [], shortcutKeys: Set<String> = [],
                      options: WallpaperRenderOptions = .defaults(.scene), spectrum: Bool = false,
                      mirror: Bool = false,
                      onFailure: @escaping @MainActor () -> Void) async throws -> WallpaperScene {
        guard let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              directory.isFileURL, entry.isFileURL,
              ["pkg", "json"].contains(entry.pathExtension.lowercased()),
              entry.resolvingSymlinksInPath().path.hasPrefix(directory.resolvingSymlinksInPath().path + "/")
        else { throw LumenError("无法读取场景文件或目标显示器") }
        let project = SHA256.hash(data: Data(directory.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let root = URL.cachesDirectory.appending(path: "Lumen/SceneRenderer")
        let cache = root.appending(path: project)
        let sharingKey = [entry.path, cache.path]
        let screenPixels = CGSize(width: (screen.frame.width * screen.backingScaleFactor).rounded(),
                                  height: (screen.frame.height * screen.backingScaleFactor).rounded())
        let maxFPS = screen.maximumFramesPerSecond > 0 ? screen.maximumFramesPerSecond : 60
        let ownsGate = try await acquireStartGate(for: sharingKey, options: options)
        var gateHeld = ownsGate
        defer { if gateHeld { releaseStartGate(for: sharingKey) } }
        let (executable, assets, driver) = try await WallpaperRuntime.sceneRuntime()
        try Task.checkCancellation()
        // The engine stores script data under $HOME, keyed only by the project folder's basename.
        let home = URL.applicationSupportDirectory.appending(path: "Lumen/Scenes/\(project)/\(display.stringValue)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = executable
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": home.path,
                               "LUMEN_SCENE_LEGACY_CACHE": root.path,
                               "FONTCONFIG_FILE": assets.deletingLastPathComponent().appending(path: "fonts.conf").path,
                               "VK_DRIVER_FILES": driver.path, "VK_ICD_FILENAMES": driver.path]
        var package: WallpaperScenePackages.Snapshot?
        process.environment?["SCENERENDERER_DIAGNOSTIC_CACHE"] = cache.appending(path: "vulkan").path
        if options.preload, entry.pathExtension.lowercased() == "pkg" {
            package = await WallpaperScenePackages.shared.snapshot(entry)
            process.environment?["LUMEN_SCENE_PRELOAD"] = package?.file.path
        }
        process.arguments = [assets.path, entry.path, "--display-id", display.stringValue,
                             "--control-stdin", "--deferred-show", "--muted", "--cache-path", cache.path]
                            + arguments(options)
        return try await launch(process, initiallyPaused: initiallyPaused, properties: properties,
                                colorKeys: colorKeys, textureKeys: textureKeys, shortcutKeys: shortcutKeys,
                                preloadProperties: true, options: options, spectrum: spectrum,
                                display: display.uint32Value, sharing: sharingKey, package: package,
                                mirror: mirror, screenPixels: screenPixels, maxFPS: maxFPS,
                                onRendererStarted: {
                                    if gateHeld {
                                        gateHeld = false
                                        releaseStartGate(for: sharingKey)
                                    }
                                }, onFailure: onFailure)
    }

    private static func acquireStartGate(for key: [String], options: WallpaperRenderOptions) async throws -> Bool {
        while true {
            try Task.checkCancellation()
            if renderers.allObjects.contains(where: { $0.readerActive && $0.key == key && $0.process.isRunning }) {
                return false
            }
            if starting[key] == nil {
                starting[key] = [:]
                return true
            }
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if starting[key] == nil {
                        continuation.resume()
                    } else {
                        starting[key]?[waiterID] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    starting[key]?.removeValue(forKey: waiterID)?.resume()
                }
            }
        }
    }

    private static func releaseStartGate(for key: [String]) {
        guard let waiters = starting.removeValue(forKey: key) else { return }
        for continuation in waiters.values { continuation.resume() }
    }

    static func arguments(_ options: WallpaperRenderOptions) -> [String] {
        // The child never opens a system tap. This enables live input from Lumen over stdin.
        var result = ["--external-spectrum", "--fps", String(options.fps), "--fill", options.fill,
                      "--position-x", String((options.offsetX + 1) / 2), "--position-y", String((options.offsetY + 1) / 2),
                      "--brightness", String(options.brightness), "--contrast", String(options.contrast),
                      "--saturation", String(options.saturation), "--render-scale", String(options.scale),
                      "--msaa", String(options.msaa)]
        if options.metalFX { result.append("--metalfx") }
        if options.preload { result.append("--load-from-memory") }
        return result
    }

    private nonisolated static func types(_ colors: Set<String>, _ textures: Set<String>,
                                          _ shortcuts: Set<String>) -> [String: String] {
        var types = [String: String]()
        for key in colors { types[key] = "color" }
        for key in textures { types[key] = "scenetexture" }
        for key in shortcuts { types[key] = "usershortcut" }
        return types
    }

    nonisolated static func propertyData(_ properties: [String: WallpaperValue], colorKeys: Set<String>,
                                         textureKeys: Set<String>, shortcutKeys: Set<String>) throws -> Data {
        let types = types(colorKeys, textureKeys, shortcutKeys)
        var values = properties.mapValues(\.raw)
        for (key, type) in types {
            if let value = properties[key] { values[key] = ["type": type, "value": value.raw] }
        }
        return try JSONSerialization.data(withJSONObject: values)
    }

    // Keep IPC and process lifetime shared. Playback state and replies stay local to each screen.
    @MainActor
    private final class Renderer {
        let process: Process
        let key: [String]?
        let initial: WallpaperRenderOptions
        let package: WallpaperScenePackages.Snapshot?
        let scenes = NSMapTable<NSNumber, WallpaperScene>.strongToWeakObjects()
        var hasActivated = false
        private var lastChannel: UInt32 = 0
        private let input = Pipe()
        private var reader: ProcessPipe?
        private(set) var outgoing = Data()
        private var writeRetry: Task<Void, Never>?

        init(_ process: Process, key: [String]?, options: WallpaperRenderOptions, package: WallpaperScenePackages.Snapshot?) throws {
            self.key = key
            // Direct bindings avoid MoltenVK's per-frame fence blits.
            if key != nil { process.environment?["MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS"] = "0" }
            // Newly attached windows inherit the original CLI settings, including the default audio level and speed.
            var initial = options
            initial.volume = 1
            initial.speed = 1
            self.initial = initial
            self.package = package
            self.process = process
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            let fd = input.fileHandleForWriting.fileDescriptor
            guard fcntl(fd, F_SETNOSIGPIPE, 1) != -1, fcntl(fd, F_SETFL, O_NONBLOCK) != -1
            else { throw LumenError("无法打开场景控制通道") }
            // Up to 1 MiB of script storage plus JSON escapes and the reply envelope.
            reader = try ProcessPipe(output.fileHandleForReading, .lines(7 * 1024 * 1024)) { [weak self] result in
                guard case .success(let line?) = result else {
                    DispatchQueue.main.async { self?.fail() }
                    return
                }
                guard let message = try? JSONDecoder().decode(Message.self, from: line),
                      message.event != "script-storage" || message.token != nil else { return }
                DispatchQueue.main.async { self?.receive(message) }
            }
        }

        var readerActive: Bool { reader != nil }

        func accepts(key: [String], options: WallpaperRenderOptions, package: WallpaperScenePackages.Snapshot?) -> Bool {
            // Only preloaded sessions can read the immutable clone inherited at launch.
            reader != nil && self.key == key && process.isRunning &&
                (!options.preload || self.package == nil || self.package === package)
        }

        func mirrorLeader(for screenPixels: CGSize, maxFPS: Int, options: WallpaperRenderOptions,
                          properties: [String: WallpaperValue]) -> UInt32? {
            guard !options.metalFX, screenPixels.width > 0, screenPixels.height > 0 else { return nil }
            let targetAspect = screenPixels.width / screenPixels.height
            var best: (id: UInt32, area: CGFloat, fps: Int)?
            for case let peer as WallpaperScene in scenes.objectEnumerator()?.allObjects ?? [] {
                guard !peer.isMirror, let id = peer.display,
                      peer.screenPixels.width >= screenPixels.width,
                      peer.screenPixels.height >= screenPixels.height,
                      peer.maxFPS >= maxFPS else { continue }
                let peerAspect = peer.screenPixels.width / peer.screenPixels.height
                guard abs(peerAspect - targetAspect) <= 0.002 * max(peerAspect, targetAspect) else { continue }
                guard peer.matchesSharedRender(options: options, properties: properties) else { continue }
                let area = peer.screenPixels.width * peer.screenPixels.height
                if let current = best {
                    if area > current.area || (area == current.area && peer.maxFPS > current.fps) {
                        best = (id, area, peer.maxFPS)
                    }
                } else {
                    best = (id, area, peer.maxFPS)
                }
            }
            return best?.id
        }

        func syncGroupInputs(_ groupID: UInt32?) {
            let members = (scenes.objectEnumerator()?.allObjects as? [WallpaperScene] ?? [])
                .filter { $0.mirrorGroupID == groupID }
            guard !members.isEmpty else { return }
            let running = members.filter { $0.renderer != nil && $0.onFailure != nil && !$0.paused }
            let owner = running.first(where: { !$0.isMirror }) ?? running.first
            for member in members {
                member.applyInputOwnership(isOwner: member === owner)
            }
        }

        // Keep the previous player alive during a resolution change. Late replies belong to it alone.
        func channel(for screen: UInt32) -> UInt32? {
            guard key != nil else { return nil }
            if lastChannel == 0 {
                lastChannel = screen
            } else {
                repeat { lastChannel = lastChannel == .max ? 1 : lastChannel + 1 }
                while scenes.object(forKey: NSNumber(value: lastChannel)) != nil
            }
            return lastChannel
        }

        func run() throws {
            process.terminationHandler = { child in
                DispatchQueue.main.async {
                    children.remove(child)
                    updateAudioFilter()
                }
            }
            try process.run()
            children.add(process)
            if key != nil { renderers.add(self) }
            updateAudioFilter()
        }

        private func receive(_ message: Message) {
            let id = key == nil ? 0 : message.display
            guard let id else { return }
            scenes.object(forKey: NSNumber(value: id))?.receive(message)
        }

        private func fail() {
            guard reader != nil else { return }
            close()
            let clients = scenes.objectEnumerator()?.allObjects ?? []
            for case let scene as WallpaperScene in clients { scene.fail() }
        }

        func remove(_ scene: WallpaperScene) {
            let id = scene.display ?? 0
            scenes.removeObject(forKey: NSNumber(value: id))
            guard reader != nil else { return }
            if scenes.count > 0 { scene.send("detachDisplay") }
            else { close() }
        }

        private func close() {
            renderers.remove(self)
            reader?.cancel()
            reader = nil
            writeRetry?.cancel()
            outgoing.removeAll()
            try? input.fileHandleForWriting.close()
            process.stopIfRunning()
        }

        func enqueue(_ bytes: Data) {
            guard reader != nil else { return }
            guard outgoing.count + bytes.count + 1 <= 1024 * 1024 else { fail(); return }
            outgoing.append(bytes)
            outgoing.append(10)
            if writeRetry == nil { flush(until: .now + .seconds(3)) }
        }

        // Large property snapshots can fill the pipe. Keep the unwritten tail ahead of activation.
        private func flush(until deadline: ContinuousClock.Instant) {
            let fd = input.fileHandleForWriting.fileDescriptor
            let written = outgoing.withUnsafeBytes { data in
                var n: Int
                repeat { n = Darwin.write(fd, data.baseAddress, data.count) } while n == -1 && errno == EINTR
                return n
            }
            if written < 0 && errno != EAGAIN { fail(); return }
            if written > 0 { outgoing.removeFirst(written) }
            guard !outgoing.isEmpty else { return }
            let next = written > 0 ? ContinuousClock.now + .seconds(3) : deadline
            guard .now < next else { fail(); return }
            writeRetry = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                guard let self, reader != nil else { return }
                writeRetry = nil
                flush(until: next)
            }
        }
    }

    private init(_ renderer: Renderer, display: UInt32?) {
        self.renderer = renderer
        self.display = display
        renderer.scenes.setObject(self, forKey: NSNumber(value: display ?? 0))
    }

    func sharesRenderer(with other: WallpaperScene) -> Bool {
        renderer != nil && renderer === other.renderer
    }

    private var mirrorGroupID: UInt32? {
        isMirror ? mirrorLeaderID : display
    }

    private func matchesSharedRender(options other: WallpaperRenderOptions,
                                     properties otherProps: [String: WallpaperValue]) -> Bool {
        options.scale == other.scale && options.msaa == other.msaa && options.metalFX == other.metalFX &&
            options.fill == other.fill && options.offsetX == other.offsetX && options.offsetY == other.offsetY &&
            options.brightness == other.brightness && options.contrast == other.contrast &&
            options.saturation == other.saturation && options.speed == other.speed &&
            currentProperties == otherProps
    }

    func canUpgradeToMirror(of leader: WallpaperScene) -> Bool {
        guard !isMirror, !leader.isMirror, self !== leader, sharesRenderer(with: leader),
              !options.metalFX, screenPixels.width > 0, screenPixels.height > 0,
              leader.screenPixels.width >= screenPixels.width,
              leader.screenPixels.height >= screenPixels.height,
              leader.maxFPS >= maxFPS else { return false }
        let leaderAspect = leader.screenPixels.width / leader.screenPixels.height
        let myAspect = screenPixels.width / screenPixels.height
        return abs(leaderAspect - myAspect) <= 0.002 * max(leaderAspect, myAspect) &&
            leader.matchesSharedRender(options: options, properties: currentProperties)
    }

    static func launch(_ process: Process, timeout: Duration = .seconds(75), initiallyPaused: Bool = false,
                       properties: [String: WallpaperValue] = [:], colorKeys: Set<String> = [],
                       textureKeys: Set<String> = [], shortcutKeys: Set<String> = [], preloadProperties: Bool = false,
                       options: WallpaperRenderOptions = .defaults(.scene), spectrum: Bool = false,
                       display: UInt32 = 0, sharing key: [String]? = nil, package: WallpaperScenePackages.Snapshot? = nil,
                       mirror: Bool = false, screenPixels: CGSize = .zero, maxFPS: Int = 60,
                       onRendererStarted: (@MainActor () -> Void)? = nil,
                       onFailure: @escaping @MainActor () -> Void) async throws -> WallpaperScene {
        try Task.checkCancellation()
        // Transient IPC for properties consumed during scene parsing. Settings stay in SQLite.
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        if preloadProperties && !properties.isEmpty {
            temporary = try? await Task.detached(priority: .userInitiated) {
                let bytes = try propertyData(properties, colorKeys: colorKeys, textureKeys: textureKeys,
                                             shortcutKeys: shortcutKeys)
                let file = FileManager.default.temporaryDirectory.appending(path: "lumen-scene-\(UUID())")
                try bytes.write(to: file, options: .withoutOverwriting)
                return file
            }.value
        }
        if let temporary {
            process.arguments = (process.arguments ?? []) + ["--user-properties", temporary.path]
        }
        try Task.checkCancellation()
        let existing = key.flatMap { key in
            renderers.allObjects.first { $0.accepts(key: key, options: options, package: package) }
        }
        func connect(_ renderer: Renderer, attaching: Bool, deadline: ContinuousClock.Instant) async throws -> WallpaperScene {
            let scene = WallpaperScene(renderer, display: renderer.channel(for: display))
            scene.options = options
            scene.spectrum = spectrum
            scene.screenPixels = screenPixels
            scene.maxFPS = maxFPS
            scene.currentProperties = properties
            scene.propertyTypes = types(colorKeys, textureKeys, shortcutKeys)
            scene.shortcuts = properties.filter { shortcutKeys.contains($0.key) }
            if temporary == nil { scene.initialProperties = properties }
            let timer = Task {
                try await Task.sleep(until: deadline, clock: .continuous)
                if scene.pending != nil { scene.fail(LumenError("场景加载超时")) }
            }
            defer { timer.cancel() }
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { continuation in
                    scene.pending = continuation
                    if attaching {
                        var fields: [String: Any] = ["screen": display, "scale": options.scale]
                        if options.msaa != renderer.initial.msaa { fields["msaa"] = options.msaa }
                        if options.metalFX != renderer.initial.metalFX { fields["metalfx"] = options.metalFX }
                        if options.preload != renderer.initial.preload { fields["preload"] = options.preload }
                        fields["properties"] = temporary?.path
                        if mirror, let leaderID = renderer.mirrorLeader(for: screenPixels, maxFPS: maxFPS,
                                                                        options: options, properties: properties) {
                            fields["mirror"] = true
                            fields["mirrorLeader"] = leaderID
                            scene.requestedMirrorLeader = leaderID
                        }
                        scene.send("attachDisplay", fields)
                    } else {
                        do {
                            try renderer.run()
                            onRendererStarted?()
                        }
                        catch { scene.fail(LumenError("无法启动场景渲染器")) }
                    }
                }
            } onCancel: {
                Task { @MainActor in scene.stop() }
            }
            try Task.checkCancellation()
            scene.setPaused(initiallyPaused)
            guard scene.renderer != nil, renderer.process.isRunning else { throw LumenError("场景渲染器已退出") }
            scene.onFailure = onFailure
            renderer.hasActivated = true
            scene.syncInputs()
            return scene
        }
        if let existing, let key {
            // AppKit can report the new screen in Lumen before the running renderer sees it.
            let deadline = ContinuousClock.now + timeout
            func attach() async throws -> WallpaperScene {
                // A missing frame or activation must leave time to retry. Cold starts can still be loading.
                let limit = existing.hasActivated ? min(deadline, .now + .seconds(3)) : deadline
                return try await connect(existing, attaching: true, deadline: limit)
            }
            do { return try await attach() }
            catch {
                try Task.checkCancellation()
                let retry = ContinuousClock.now + .milliseconds(350)
                guard existing.process.isRunning, retry < deadline else { throw error }
                try await Task.sleep(until: retry, clock: .continuous)
                guard existing.accepts(key: key, options: options, package: package),
                      ContinuousClock.now < deadline else { throw error }
            }
            return try await attach()
        }
        let renderer = try Renderer(process, key: key, options: options, package: package)
        return try await connect(renderer, attaching: false, deadline: .now + timeout)
    }

    private func receive(_ message: Message) {
        guard let renderer else { return }
        switch message.event {
        case "scene-ready":
            if message.mirrored == true {
                isMirror = true
                mirrorLeaderID = requestedMirrorLeader
            }
        case "first-frame-presented" where !requestedActivation:
            requestedActivation = true
            if isMirror {
                initialProperties.removeAll()
                if options.fps != renderer.initial.fps { send("fps", ["value": options.fps]) }
            } else {
                setProperties(initialProperties)
                initialProperties.removeAll()
                sendOptions(from: renderer.initial)
            }
            send("activate")
        case "activated" where requestedActivation:
            pending?.resume()
            pending = nil
        case "renderer-error", "activation-failed":
            fail()
        case "audio-demand":
            audioDemand = message.needed == true
            // Older renderers require the full metadata stream.
            if let timeline = message.timeline, mediaProgress != timeline {
                mediaProgress = timeline
                if mediaTask != nil { WallpaperSceneMedia.syncTimeline(refresh: timeline) }
            }
            syncInputs()
        case "open-shortcut":
            guard !paused, onFailure != nil, let key = message.name, let value = message.value,
                  shortcuts[key] == .string(value), let url = Self.shortcutURL(value) else { return }
            NSWorkspace.shared.open(url)
        case "snapshot-done", "script-storage", "frame-timing":
            if let token = message.token { replies.removeValue(forKey: token)?.resume(returning: message) }
        default:
            break
        }
    }

    static func shortcutURL(_ value: String) -> URL? {
        guard !value.contains("\0") else { return nil }
        if value.hasPrefix("/") { return URL(fileURLWithPath: value) }
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["http", "https", "mailto"].contains(scheme) else { return nil }
        return url
    }

    func setProperties(_ changes: [String: WallpaperValue]) {
        for (key, value) in changes.sorted(by: { $0.key < $1.key }) {
            currentProperties[key] = value
            if propertyTypes[key] == "usershortcut" { shortcuts[key] = value }
            guard !isMirror else { continue }
            var fields: [String: Any] = ["key": key, "value": value.raw]
            fields["type"] = propertyTypes[key]
            send("setProperty", fields)
        }
    }

    func setSoundEnabled(_ enabled: Bool) {
        guard enabled != soundEnabled else { return }
        soundEnabled = enabled
        send("muted", ["value": !enabled])
    }

    func apply(_ options: WallpaperRenderOptions, spectrum: Bool) {
        let old = self.options
        self.options = options
        self.spectrum = spectrum
        sendOptions(from: old)
        syncInputs()
    }

    private func sendOptions(from old: WallpaperRenderOptions) {
        if isMirror {
            if options.fps != old.fps { send("fps", ["value": options.fps]) }
            return
        }
        if options.volume != old.volume { send("volume", ["value": options.volume]) }
        if options.speed != old.speed { send("speed", ["value": options.speed]) }
        if options.fps != old.fps { send("fps", ["value": options.fps]) }
        if options.fill != old.fill { send("fillmode", ["value": options.fill]) }
        if options.offsetX != old.offsetX || options.offsetY != old.offsetY {
            send("position", ["x": (options.offsetX + 1) / 2, "y": (options.offsetY + 1) / 2])
        }
        if options.brightness != old.brightness || options.contrast != old.contrast || options.saturation != old.saturation {
            send("colorAdjustment", ["value": ["brightness": options.brightness, "contrast": options.contrast,
                                                "saturation": options.saturation]])
        }
    }

    struct SpectrumPacket: Encodable {
        let cmd = "audioSpectrum"
        let data: [Double]
        var display: UInt32?
    }

    struct SpectrumFrames {
        private var last: [Float]?
        private var sent = ContinuousClock.Instant.now
        var started: Bool { last != nil }
        var needsClear: Bool { last?.contains { $0 != 0 } == true }

        mutating func packet(_ bands: [Float], interval: Int, now: ContinuousClock.Instant = .now) -> [Double]? {
            guard bands.count == 128 else { return nil }
            if let last {
                let elapsed = sent.duration(to: now)
                // The renderer expires live samples after 250 ms. Silence needs no heartbeat.
                if last == bands, elapsed < .milliseconds(150) || !bands.contains(where: { $0 != 0 }) { return nil }
                if elapsed < .milliseconds(interval), needsClear, bands.contains(where: { $0 != 0 }) { return nil }
            }
            last = bands
            sent = now
            return bands.map { (Double($0) * 10000).rounded() / 10000 }
        }
    }

    var monoSpectrum: Bool { false }
    var spectrumInterval: Int { max(45, 1000 / max(options.fps, 5)) }
    private static let spectrumEncoder = JSONEncoder()

    func sendAudio(_ bands: [Float]) {
        guard let renderer, renderer.outgoing.isEmpty, replies.isEmpty,
              let packet = sentAudio.packet(bands, interval: spectrumInterval),
              let bytes = try? Self.spectrumEncoder.encode(SpectrumPacket(data: packet, display: display)) else { return }
        renderer.enqueue(bytes)
    }

    func showAudioWarning(_ denied: Bool) {
        if denied && sentAudio.needsClear { sendAudio([Float](repeating: 0, count: 128)) }
    }

    private func resetSpectrum() {
        guard sentAudio.started else { return }
        sentAudio = SpectrumFrames()
        send("resetAudioSpectrum")
    }

    private func syncInputs() {
        if let renderer, mirrorGroupID != nil {
            renderer.syncGroupInputs(mirrorGroupID)
            return
        }
        applyInputOwnership(isOwner: true)
    }

    private func applyInputOwnership(isOwner: Bool) {
        let running = isOwner && renderer != nil && onFailure != nil && !paused
        let listen = running && spectrum && audioDemand
        WallpaperAudio.shared.listen(self, enabled: listen)
        if !listen {
            resetSpectrum()
        } else if !sentAudio.started {
            sendAudio([Float](repeating: 0, count: 128))
        }
        if !running || !options.media {
            guard let mediaTask else { return }
            self.mediaTask = nil
            mediaTask.cancel()
            if !isMirror { send("mediaStatus", ["data": ["state": 0]]) }
        } else if mediaTask == nil {
            mediaTask = Task { [weak self] in
                await WallpaperSceneMedia.observe(progress: { [weak self] in self?.mediaProgress == true }) { [weak self] data in
                    var data = data
                    data["thumbnail"] = nil
                    self?.send(data["state"] == nil ? "mediaTimeline" : "mediaStatus", ["data": data])
                }
            }
        }
    }

    func resetScriptStorage() { send("resetScriptStorage") }

    func exportScriptStorage() async throws -> [String: String] {
        let reply = try await request("exportScriptStorage")
        guard reply.event == "script-storage", let values = reply.values else { throw LumenError("无法读取场景脚本数据") }
        return values
    }

    func snapshot(to url: URL) async throws {
        let files = FileManager.default
        guard url.isFileURL, !files.fileExists(atPath: url.path) else { throw LumenError("请选择新的快照文件") }
        // A late renderer reply after cancellation must never overwrite the destination.
        let staging = files.temporaryDirectory.appending(path: "lumen-snapshot-\(UUID())")
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let frame = staging.appending(path: "frame.heic")
        let reply = try await request("snapshot", ["path": frame.path])
        try Task.checkCancellation()
        guard reply.event == "snapshot-done", reply.ok == true,
              let image = CGImageSourceCreateWithURL(frame as CFURL, nil), CGImageSourceGetCount(image) == 1 else {
            throw LumenError("场景快照生成失败")
        }
        try files.moveItem(at: frame, to: url)
    }

    static func frameTimings(for pids: Set<pid_t>) async -> [String] {
        var readings: [String] = []
        for renderer in renderers.allObjects where renderer.process.isRunning && pids.contains(renderer.process.processIdentifier) {
            for case let scene as WallpaperScene in renderer.scenes.objectEnumerator()?.allObjects ?? [] {
                guard !Task.isCancelled, !scene.paused, renderer.outgoing.isEmpty, scene.replies.isEmpty,
                      let display = scene.display,
                      let sample = try? await scene.request("frameTiming"),
                      let fps = sample.fps, fps >= 0, fps.isFinite,
                      let ms = sample.gpuMS, ms > 0, ms.isFinite else { continue }
                let screen = NSScreen.screens.first {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
                }
                let name = screen?.localizedName ?? "显示器 \(display)"
                let rate = fps > 0 ? String(format: "%.1f", fps) : "—"
                readings.append(name + "  " + rate + String(format: " FPS  ·  GPU %.2f ms/帧", ms))
            }
        }
        return readings.sorted()
    }

    private func request(_ command: String, _ fields: [String: Any] = [:]) async throws -> Message {
        guard renderer != nil else { throw LumenError("场景渲染器已退出") }
        let token = UUID().uuidString
        let timer = Task {
            try await Task.sleep(for: .seconds(8))
            replies.removeValue(forKey: token)?.resume(throwing: LumenError("场景响应超时"))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                replies[token] = continuation
                var message = fields
                message["token"] = token
                send(command, message)
            }
        } onCancel: {
            Task { @MainActor in self.replies.removeValue(forKey: token)?.resume(throwing: CancellationError()) }
        }
    }

    private func send(_ command: String, _ fields: [String: Any] = [:]) {
        guard renderer != nil else { return }
        var message = fields
        message["cmd"] = command
        message["display"] = display
        guard let bytes = try? JSONSerialization.data(withJSONObject: message, options: .sortedKeys) else { return }
        renderer?.enqueue(bytes)
    }

    func setPaused(_ paused: Bool) {
        guard self.paused != paused else { return }
        self.paused = paused
        send(paused ? "pause" : "resume")
        syncInputs()
    }

    // At app exit the delayed SIGKILL in stopIfRunning may never run.
    static func terminateAll() {
        let running = children.allObjects.filter(\.isRunning)
        for process in running where process.isRunning { process.terminate() }
        let end = ContinuousClock.now + .milliseconds(300)
        while ContinuousClock.now < end && running.contains(where: \.isRunning) {
            Thread.sleep(forTimeInterval: 0.005)
        }
        for process in running where process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    private func fail(_ error: Error = LumenError("无法渲染此场景")) {
        let notify = onFailure
        stop(throwing: error)
        notify?()
    }

    func stop() { stop(throwing: CancellationError()) }

    private func stop(throwing error: Error) {
        guard let renderer else { return }
        let groupID = mirrorGroupID
        renderer.remove(self)
        self.renderer = nil
        applyInputOwnership(isOwner: false)
        if let groupID { renderer.syncGroupInputs(groupID) }
        for continuation in replies.values { continuation.resume(throwing: error) }
        replies.removeAll()
        onFailure = nil
        pending?.resume(throwing: error)
        pending = nil
    }

    isolated deinit { stop() }
}
