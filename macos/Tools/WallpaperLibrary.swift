import Foundation

extension FileHandle {
    // Read directly into the snapshot. Autoreleased blocks can otherwise retain a second copy of the entire movie.
    func readWallpaperBytes(_ size: Int) throws -> Data {
        guard size >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        if size == 0 { return Data() }
        guard let buffer = malloc(size) else { throw POSIXError(.ENOMEM) }
        do {
            var offset = 0
            while offset < size {
                try Task.checkCancellation()
                let count = Darwin.read(fileDescriptor, buffer + offset, min(size - offset, 1 << 20))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
                offset += count
            }
        } catch {
            free(buffer)
            throw error
        }
        return Data(bytesNoCopy: buffer, count: size, deallocator: .free)
    }
}

struct WallpaperItem: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable {
        case builtIn = "内置", video = "视频", web = "网页", scene = "场景"
    }
    static let aurora = Self(id: "aurora", title: "极光时钟", kind: .builtIn)
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi"]
    let id: String
    let title: String
    let kind: Kind
    var file: URL?
    var preview: URL?
    var modified: Date?
    var needsTrust: Bool { kind == .web || kind == .scene }
    var directory: URL { URL(fileURLWithPath: id).deletingLastPathComponent() }

    static func read(_ input: URL) throws -> Self {
        let invalid = LumenError("请选择本地视频、HTML、场景文件或包含 project.json 的作品目录。")
        guard input.isFileURL else { throw invalid }
        let url = input.resolvingSymlinksInPath().standardizedFileURL
        let isDirectory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        let source = isDirectory ? url.appending(path: "project.json") : url
        let root = source.deletingLastPathComponent()
        func local(_ name: String) -> URL? {
            let path = name.replacingOccurrences(of: "\\", with: "/")
            guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
                  !path.split(separator: "/").contains("..") else { return nil }
            let file = root.appending(path: path).standardizedFileURL
            guard file.resolvingSymlinksInPath().path == file.path,
                  file.path.hasPrefix(root.path + "/"),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
            return file
        }
        var file = source
        var title = file.deletingPathExtension().lastPathComponent
        var preview: URL?
        var declared: String?
        if source.lastPathComponent.lowercased() == "project.json" {
            struct Project: Decodable { let type, file: String; let title, preview: String? }
            guard let manifest = local(source.lastPathComponent),
                  let size = try manifest.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 4 * 1024 * 1024,
                  let meta = try? JSONDecoder().decode(Project.self, from: Data(contentsOf: manifest)) else {
                throw LumenError("无法解析壁纸的 project.json。")
            }
            declared = meta.type.lowercased()
            let name = meta.file.replacingOccurrences(of: "\\", with: "/")
            guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\0"), !name.contains(":"),
                  !name.split(separator: "/").contains("..") else { throw invalid }
            var entry = local(name)
            if declared == "scene" {
                entry = local((name as NSString).deletingPathExtension + ".pkg") ?? local("scene.pkg") ?? entry
            }
            guard let entry else { throw LumenError("壁纸入口缺失或超出了作品目录。") }
            file = entry
            title = meta.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if title.isEmpty { title = root.lastPathComponent }
            preview = meta.preview.flatMap(local)
        }
        let kind: Kind
        let expected: String
        switch file.pathExtension.lowercased() {
        case let ext where videoExtensions.contains(ext): kind = .video; expected = "video"
        case "html", "htm": kind = .web; expected = "web"
        case "pkg", "json":
            guard declared == "scene" || ["scene.pkg", "scene.json"].contains(file.lastPathComponent.lowercased())
            else { throw invalid }
            kind = .scene; expected = "scene"
        default: throw invalid
        }
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
        guard declared == nil || declared == expected, info.isRegularFile == true, (info.fileSize ?? 0) > 0
        else { throw invalid }
        return Self(id: source.path, title: String(title.prefix(150)), kind: kind, file: file,
                    preview: preview, modified: kind == .video ? nil : info.contentModificationDate)
    }

    static func scan(_ urls: [URL]) async throws -> (items: [Self], skipped: Int) {
        var results = [Self](), skipped = 0
        for url in urls {
            try Task.checkCancellation()
            let manifest = url.appending(path: "project.json")
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               !FileManager.default.fileExists(atPath: manifest.path) {
                let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                                           options: [.skipsHiddenFiles])
                for child in children.sorted(by: { $0.path < $1.path }) {
                    try Task.checkCancellation()
                    guard (try? child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { continue }
                    if let item = try? read(child) { results.append(item) } else { skipped += 1 }
                }
            } else {
                do { results.append(try read(url)) }
                catch { if urls.count == 1 { throw error }; skipped += 1 }
            }
        }
        return (results, skipped)
    }
}

struct WallpaperRenderOptions: Codable, Equatable, Sendable {
    var volume = 0.0
    var speed = 1.0
    var fill = "cover"
    var offsetX = 0.0
    var offsetY = 0.0
    var brightness = 1.0
    var contrast = 1.0
    var saturation = 1.0
    var hdr = false
    var preload = false
    var fps = 30
    var scale = 1.0
    var metalFX = false
    var msaa = 1
    var media = false
    var adaptive = false
    var overlays: [String] = []

    static func defaults(_ kind: WallpaperItem.Kind) -> Self {
        Self(volume: kind == .scene ? 1 : 0, fps: kind == .web ? 120 : 30)
    }

    func adjusted(_ coverage: Double) -> Self {
        guard adaptive, coverage >= 0.5 else { return self }
        var value = self
        value.fps = min(fps, coverage >= 0.75 ? 10 : 20)
        return value
    }

    func requiresSceneRestart(from old: Self) -> Bool {
        scale != old.scale || metalFX != old.metalFX || msaa != old.msaa || preload != old.preload
    }
}

struct WallpaperPreset: Codable, Equatable {
    let properties: [String: WallpaperValue]
    let options: WallpaperRenderOptions
}

struct WallpaperPlan: Codable, Equatable {
    static let frameRateLimits = [30, 60, 90, 120]
    static let defaultFrameRateLimit = 120

    var current: String?
    var rotation = [String]()
    var minutes = 0
    var paused = false
    var smartPause = true
    var spectrum = false
    var frameRateLimit = Self.defaultFrameRateLimit
    var properties = [String: [String: WallpaperValue]]()
    var audibleScenes = Set<String>()
    var rendering = [String: WallpaperRenderOptions]()
    var presets = [String: [String: WallpaperPreset]]()

    func options(_ id: String, _ kind: WallpaperItem.Kind) -> WallpaperRenderOptions {
        rendering[id] ?? .defaults(kind)
    }

    var next: String? { next(excluding: []) }

    func next(excluding skipped: Set<String>) -> String? {
        guard let current, rotation.count > 1, let index = rotation.firstIndex(of: current) else { return nil }
        for offset in 1..<rotation.count {
            let candidate = rotation[(index + offset) % rotation.count]
            if !skipped.contains(candidate) { return candidate }
        }
        return nil
    }

    mutating func select(_ item: String?) {
        current = item
        paused = false
    }
}

extension WallpaperPlan {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        current = try values.decodeIfPresent(String.self, forKey: .current)
        rotation = try values.decode([String].self, forKey: .rotation)
        minutes = try values.decode(Int.self, forKey: .minutes)
        paused = try values.decode(Bool.self, forKey: .paused)
        smartPause = try values.decode(Bool.self, forKey: .smartPause)
        spectrum = try values.decode(Bool.self, forKey: .spectrum)
        properties = try values.decodeIfPresent([String: [String: WallpaperValue]].self, forKey: .properties) ?? [:]
        audibleScenes = try values.decodeIfPresent(Set<String>.self, forKey: .audibleScenes) ?? []
        rendering = try values.decodeIfPresent([String: WallpaperRenderOptions].self, forKey: .rendering) ?? [:]
        presets = try values.decodeIfPresent([String: [String: WallpaperPreset]].self, forKey: .presets) ?? [:]
        if let limit = try? values.decode(Int.self, forKey: .frameRateLimit), Self.frameRateLimits.contains(limit) {
            frameRateLimit = limit
        }
    }
}

// Older installations store display plans in the library row until the first edit.
struct WallpaperPlaybackSettings: Codable, Equatable {
    var displays: [String: WallpaperPlan]?
    var favorites: Set<String> = []
    var recent: [String] = []

    var encoded: String {
        get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
    }
}

struct WallpaperSettings: Codable, Equatable {
    var defaults = WallpaperPlan()
    var library = [WallpaperItem.aurora]
    var displays = [String: WallpaperPlan]()
    var trusted = Set<String>()

    // Real keys are display UUIDs or display-<number>. Keep the individual plans for unlinking.
    private static let sharedKey = "shared"
    var sharesDisplays: Bool { displays[Self.sharedKey] != nil }

    mutating func shareDisplays(_ enabled: Bool, from id: String) {
        guard enabled != sharesDisplays else { return }
        displays[Self.sharedKey] = enabled ? defaults : nil
        if enabled { self[display: id] = displays[id] ?? defaults }
    }

    subscript(display id: String) -> WallpaperPlan {
        get {
            let local = displays[id] ?? defaults
            guard var shared = displays[Self.sharedKey] else { return local }
            for (item, options) in local.rendering where options.scale != 1 {
                shared.rendering[item, default: .defaults(.scene)].scale = options.scale
            }
            return shared
        }
        set {
            guard sharesDisplays else { displays[id] = newValue; return }
            var shared = newValue
            for (item, options) in newValue.rendering {
                if options.scale != (displays[id]?.rendering[item]?.scale ?? 1) {
                    displays[id, default: defaults].rendering[item, default: .defaults(.scene)].scale = options.scale
                }
                if options.scale != 1 { shared.rendering[item]?.scale = 1 }
            }
            displays[Self.sharedKey] = shared
        }
    }

    var encoded: String {
        get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
    }

    mutating func remove(_ id: String) {
        guard id != WallpaperItem.aurora.id else { return }
        removeTrust(for: id)
        library.removeAll { $0.id == id }
    }

    mutating func add(_ items: [WallpaperItem]) {
        var indices = Dictionary(uniqueKeysWithValues: library.enumerated().map { ($0.element.id, $0.offset) })
        for item in items {
            if let index = indices[item.id] {
                if library[index] != item {
                    removeTrust(for: item.id)
                    library[index] = item
                }
            } else {
                indices[item.id] = library.count
                library.append(item)
            }
        }
    }

    private mutating func removeTrust(for id: String) {
        trusted.remove(id)
        for key in displays.keys {
            displays[key]?.properties.removeValue(forKey: id)
            displays[key]?.audibleScenes.remove(id)
            displays[key]?.rendering.removeValue(forKey: id)
            displays[key]?.presets.removeValue(forKey: id)
            displays[key]?.rotation.removeAll { $0 == id }
            if displays[key]?.current == id { displays[key]?.select(nil) }
        }
    }
}
