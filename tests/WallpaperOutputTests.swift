import Foundation
import SQLite3

@MainActor func wallpaperOutputTests(_ root: URL) throws {
    let store = try Store(directory: root.appending(path: "Output"))
    let output = WallpaperOutput(store: store)
    precondition(!output.locked && !output.recovery && output.settings == WallpaperExportSettings())
    output.update(.init(seconds: 30, fps: 24, width: 1280))
    precondition(WallpaperOutput(store: store).settings == output.settings)
    let old = try JSONDecoder().decode(WallpaperExportSettings.self, from: Data(#"{"seconds":30,"fps":24,"width":1280}"#.utf8))
    precondition(old == output.settings && old.dimensions(for: CGSize(width: 9, height: 16)) == (1280, 720))
    output.update(.init(seconds: 30, fps: 24, width: 1920, followDisplay: true))
    let aligned = WallpaperOutput(store: store).settings
    precondition(aligned.dimensions(for: CGSize(width: 1440, height: 900)) == (1920, 1200))
    precondition(aligned.dimensions(for: CGSize(width: 1080, height: 1920)) == (1080, 1920))
    precondition(aligned.dimensions(for: CGSize(width: 3440, height: 1440)).height.isMultiple(of: 2))
    precondition(aligned.dimensions(for: .zero) == (1920, 1080))
    let settings = try JSONDecoder().decode(WallpaperSettings.self, from: Data(store.get("wallpapers").utf8))
    var plan = settings.defaults
    let options = WallpaperRenderOptions(volume: 0.25, speed: 1.5, fill: "contain", offsetX: 0.2,
                                         brightness: 1.25, contrast: 0.55, saturation: 0.9, fps: 60,
                                         scale: 0.75, metalFX: true, msaa: 4, adaptive: true)
    precondition(plan.options("s", .scene).volume == 1 && plan.options("v", .video).volume == 0)
    precondition(options.requiresSceneRestart(from: .defaults(.scene)))
    precondition([0.49, 0.5, 0.75].map { options.adjusted($0).fps } == [60, 20, 10])
    plan.rendering["s"] = options
    plan.presets["s"] = ["夜景": .init(properties: ["day": .bool(false)], options: options)]
    try store.saveWallpapers(.init(displays: ["left": plan]), library: nil)
    let restored = try JSONDecoder().decode(WallpaperPlaybackSettings.self, from: Data(store.get("wallpaper_playback").utf8))
    precondition(restored.displays?["left"] == plan)
    var library = settings
    library.displays["left"] = plan
    library.remove("s")
    precondition(library.displays["left"]?.presets.isEmpty == true && library.displays["left"]?.rendering.isEmpty == true)

    typealias Object = [String: Any]
    func encode(_ value: Object) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
    }
    func decode(_ data: Data) throws -> Object {
        try PropertyListSerialization.propertyList(from: data, format: nil) as! Object
    }
    let idle = ["Content": ["Choices": [["Provider": "idle"]]]]
    let original = ["Content": ["Choices": [["Provider": "user"]]]]
    let pair: Object = ["Idle": idle, "Desktop": original, "Metadata": 13]
    let libraryData = try encode(["Spaces": ["a": pair, "b": pair], "Other": 42])
    func recovery() -> String? { try? store.get("wallpaper_lock_recovery") }
    let backup = libraryData.base64EncodedString()
    do {
        try WallpaperSaver.withRecovery(store: store, applying: libraryData) {
            precondition(recovery() == backup)
            throw WallpaperSaver.conflict
        }
        preconditionFailure("Accepted failed install")
    } catch is LumenError { precondition(recovery() == "") }
    try WallpaperSaver.withRecovery(store: store, applying: libraryData) {}
    precondition(recovery() == backup)
    do {
        try WallpaperSaver.withRecovery(store: store, applying: nil) { throw CocoaError(.fileWriteNoPermission) }
        preconditionFailure("Accepted failed recovery")
    } catch is CocoaError { precondition(recovery() == backup) }
    try WallpaperSaver.withRecovery(store: store, applying: nil) {}
    precondition(recovery() == "")

    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    precondition(sqlite3_open_v2(store.directory + "/Lumen.sqlite3", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK)
    let refuseClear = """
        CREATE TRIGGER refuse_clear BEFORE UPDATE ON settings
        WHEN OLD.key='wallpaper_lock_recovery' AND NEW.value=''
        BEGIN SELECT RAISE(ABORT, 'cleanup'); END;
        """
    precondition(sqlite3_exec(db, refuseClear, nil, nil, nil) == SQLITE_OK)
    do {
        try WallpaperSaver.withRecovery(store: store, applying: libraryData) { throw CocoaError(.fileWriteNoPermission) }
        preconditionFailure("Lost index write error")
    } catch let error as CocoaError { precondition(error.code == .fileWriteNoPermission) }
    precondition(recovery() == backup && WallpaperOutput(store: store).recovery)
    do {
        try WallpaperSaver.withRecovery(store: store, applying: nil) {}
        preconditionFailure("Ignored failed recovery cleanup")
    } catch is LumenError { precondition(recovery() == backup) }
    precondition(sqlite3_exec(db, "DROP TRIGGER refuse_clear", nil, nil, nil) == SQLITE_OK)
    try WallpaperSaver.withRecovery(store: store, applying: nil) {}
    precondition(recovery() == "" && !WallpaperOutput(store: store).recovery)

    let applied = try WallpaperSaver.transform(libraryData)
    let active = try decode(applied)
    let spaces = active["Spaces"] as! [String: Object]
    let first = spaces["a"]!
    precondition((first["Idle"] as! NSDictionary).isEqual(to: idle))
    precondition(!(first["Desktop"] as! NSDictionary).isEqual(to: original))
    let restoredData = try WallpaperSaver.transform(applied, restoring: libraryData)
    let roundTrip = try decode(restoredData) as NSDictionary
    let baseline = try decode(libraryData)
    precondition(roundTrip.isEqual(to: baseline))
    var edited = pair
    edited["Desktop"] = ["Content": ["Choices": [["Provider": "new"]]]]
    let changed = try encode(["Spaces": ["a": first, "b": edited], "Other": 24])
    let merged = try decode(WallpaperSaver.transform(changed, restoring: libraryData)) as NSDictionary
    precondition(merged.isEqual(to: ["Spaces": ["a": pair, "b": edited], "Other": 24]))
    var owned = first["Desktop"] as! Object
    var content = owned["Content"] as! Object
    content["Choices"] = (content["Choices"] as! [Object]) + [["Provider": "new"]]
    owned["Content"] = content
    let collision = try encode(["Spaces": ["a": ["Desktop": owned]]])
    precondition((try? WallpaperSaver.transform(collision, restoring: libraryData)) == nil)
    precondition((try? WallpaperSaver.transform(applied)) == nil)
    precondition((try? WallpaperSaver.transform(encode(["Unknown": 1]))) == nil)
}
