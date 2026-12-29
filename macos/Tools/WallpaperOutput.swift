import AppKit
import Observation

struct WallpaperExportSettings: Codable, Equatable {
    static let widths = [1280, 1920, 2560, 3840]
    var seconds = 15
    var fps = 30
    var width = 1920
    var followDisplay = false
    var encoded: String { get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) } }

    func dimensions(for display: CGSize, longEdge: Int? = nil) -> (width: Int, height: Int) {
        let edge = longEdge ?? width
        guard followDisplay, display.width > 0, display.height > 0,
              display.width.isFinite, display.height.isFinite else { return (edge, edge * 9 / 16) }
        let ratio = min(display.width, display.height) / max(display.width, display.height)
        let short = max(128, Int((CGFloat(edge / 2) * ratio).rounded()) * 2)
        return display.width >= display.height ? (edge, short) : (short, edge)
    }
}

extension WallpaperExportSettings {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        seconds = try values.decode(Int.self, forKey: .seconds)
        fps = try values.decode(Int.self, forKey: .fps)
        let savedWidth = try values.decode(Int.self, forKey: .width)
        if Self.widths.contains(savedWidth) { width = savedWidth }
        followDisplay = try values.decodeIfPresent(Bool.self, forKey: .followDisplay) ?? false
    }
}

@MainActor @Observable
final class WallpaperOutput {
    private let store: Store
    private(set) var settings: WallpaperExportSettings
    private(set) var locked: Bool
    private(set) var progress: Double?
    private(set) var status = ""
    private(set) var recovery = false
    @ObservationIgnored private var job: Task<Void, Never>?

    init(store: Store) {
        self.store = store
        settings = (try? JSONDecoder().decode(WallpaperExportSettings.self, from: Data(store.get("wallpaper_export").utf8))) ?? .init()
        locked = (try? store.get("wallpaper_lock_enabled")) == "1"
        recovery = (try? store.get("wallpaper_lock_recovery").isEmpty) == false
    }

    func update(_ value: WallpaperExportSettings) {
        do {
            try store.set("wallpaper_export", value.encoded)
            settings = value
        } catch { status = "无法保存导出设置。" }
    }

    func session(locked entering: Bool) {
        guard entering ? locked : recovery else { return }
        do {
            try WallpaperSaver.changeLock(entering, store: store)
            if !entering { status = "" }
        } catch {
            status = entering ? "动态锁屏未能启动，请检查屏保文件与墙纸访问权限。" : "桌面恢复未完成，请点按重试恢复。"
        }
        recovery = (try? store.get("wallpaper_lock_recovery").isEmpty) != true
    }

    func disableLock() {
        do {
            try store.set("wallpaper_lock_enabled", "0")
            locked = false
            session(locked: false)
        } catch { status = "无法关闭动态锁屏。" }
    }

    func cancel() { job?.cancel() }

    func snapshot(_ scene: WallpaperScene) {
        guard job == nil else { return }
        job = Task {
            defer { progress = nil; job = nil }
            progress = 0
            status = "生成场景快照"
            do {
                let folder = try Self.snapshots()
                let file = folder.appending(path: "Lumen-\(UUID().uuidString).heic")
                try await scene.snapshot(to: file)
                status = "快照已保存。"
                NSWorkspace.shared.activateFileViewerSelecting([file])
            } catch { status = Task.isCancelled ? "已取消。" : "拍摄失败，请确认场景正在渲染。" }
        }
    }

    static func snapshots() throws -> URL {
        let url = URL.applicationSupportDirectory.appending(path: "Lumen/Snapshots")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    enum Destination {
        case file(URL), batch(URL), saver(lock: Bool)
    }

    func export(_ items: [WallpaperItem], to target: Destination, flow: Wallpapers, display: WallpaperDisplay) {
        guard job == nil, !items.isEmpty else { return }
        let plan = flow.plan(display), config = settings
        let size = config.dimensions(for: display.frame.size)
        progress = 0
        job = Task {
            defer { progress = nil; job = nil }
            var exported = [URL]()
            do {
                for (index, item) in items.enumerated() {
                    try Task.checkCancellation()
                    guard flow.settings.library.contains(item), !item.needsTrust || flow.settings.trusted.contains(item.id)
                    else { throw LumenError("请先应用该作品并确认信任。") }
                    let file: URL
                    switch target {
                    case .file(let url): file = url
                    case .batch(let folder):
                        let name = item.title.components(separatedBy: CharacterSet(charactersIn: "/:\0")).joined(separator: "-")
                        file = folder.appending(path: "\(index + 1)-\(String(name.prefix(40)))-\(UUID().uuidString.prefix(6)).mp4")
                    case .saver(let lock):
                        if lock {
                            guard item.kind == .video || item.kind == .scene, !recovery else { throw WallpaperSaver.unsupported }
                            _ = try WallpaperSaver.transform(WallpaperSaver.readIndex())
                        }
                        try FileManager.default.createDirectory(at: WallpaperSaver.folder, withIntermediateDirectories: true)
                        file = WallpaperSaver.movie(lock: lock)
                    }
                    status = "正在烘焙 \(index + 1) / \(items.count)"
                    let fields = await Task.detached { WallpaperProperty.load(for: item) }.value
                    let overrides = plan.overrides(for: item.id, fields: fields)
                    let values = Dictionary(uniqueKeysWithValues: fields.filter { !$0.heading }.map { ($0.id, overrides[$0.id] ?? $0.initial) })
                    var storage = [String: String]()
                    if display.playing == item.id, let scene = display.player as? WallpaperScene {
                        storage = try await scene.exportScriptStorage()
                    }
                    try await WallpaperBaker.bake(item: item, output: file, seconds: config.seconds,
                        fps: config.fps, properties: values, width: size.width, height: size.height,
                        options: plan.options(item.id, item.kind), storage: storage, beforeSave: {
                            if case .saver(let lock) = target { try WallpaperSaver.install(lock: lock) }
                        }) { value in
                        self.progress = (Double(index) + value) / Double(items.count)
                    }
                    exported.append(file)
                }
                try Task.checkCancellation()
                if case .saver(let lock) = target {
                    if lock {
                        try store.set("wallpaper_lock_enabled", "1")
                        locked = true
                        status = "动态锁屏已启用，下次锁屏生效。"
                    } else {
                        status = "屏保已安装，请在系统设置中选择 Lumen。"
                    }
                } else {
                    status = "已导出 \(exported.count) 个无声视频。"
                    NSWorkspace.shared.activateFileViewerSelecting(exported)
                }
            } catch {
                status = Task.isCancelled ? "已取消，保留已完成的文件。" : (error as? LumenError)?.message ?? "导出或安装失败，请检查目标目录和权限。"
            }
        }
    }
}
