import AppKit

enum WallpaperSaver {
    static let folder = URL.applicationSupportDirectory.appending(path: "Lumen/ScreenSaver")
    private static let identifier = "local.lumen.launcher.saver"
    static let index = URL.applicationSupportDirectory.appending(path: "com.apple.wallpaper/Store/Index.plist")
    static let unsupported = LumenError("系统墙纸配置不可用或格式不兼容，未改动墙纸。")
    static let conflict = LumenError("系统墙纸配置已变化，未覆盖当前设置。")

    static func module(lock: Bool) -> URL {
        let name = lock ? "Screen Savers/LumenLock.saver" : "Screen Savers/Lumen.saver"
        return URL.libraryDirectory.appending(path: name, directoryHint: .isDirectory)
    }

    static func movie(lock: Bool) -> URL { folder.appending(path: lock ? "Lock.mp4" : "Idle.mp4") }

    static func verify(_ url: URL) throws {
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              LumenSignature(validateResources: false)?.verifies(url, identifier: identifier, nested: true) == true
        else { throw LumenError("无法验证屏保组件签名，已保留现有文件。") }
    }

    static func install(lock: Bool) throws {
        let fm = FileManager.default
        let source = Bundle.main.bundleURL.appending(path: "Contents/Resources/Lumen.saver")
        let destination = module(lock: lock)
        try verify(source)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stage = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? fm.removeItem(at: stage) }
        let copy = stage.appending(path: destination.lastPathComponent)
        try fm.copyItem(at: source, to: copy)
        try verify(copy)
        if fm.fileExists(atPath: destination.path) {
            try verify(destination)
            _ = try fm.replaceItemAt(destination, withItemAt: copy)
        } else {
            try fm.moveItem(at: copy, to: destination)
        }
        try verify(destination)
    }

    // Only replace desktop choices. Restore ours alone so changes to other Spaces survive.
    static func transform(_ data: Data, restoring backup: Data? = nil) throws -> Data {
        let url = module(lock: true)
        let provider = "com.apple.wallpaper.choice.screen-saver"
        let config = try PropertyListSerialization.data(fromPropertyList: ["module": ["relative": url.absoluteString]],
                                                       format: .binary, options: 0)
        func decode(_ bytes: Data) throws -> Any {
            try PropertyListSerialization.propertyList(from: bytes, format: nil)
        }
        func owns(_ content: [String: Any]) throws -> Bool {
            guard let choices = content["Choices"] as? [[String: Any]] else { return false }
            for choice in choices where choice["Provider"] as? String == provider {
                guard let bytes = choice["Configuration"] as? Data,
                      let value = try? decode(bytes) as? [String: Any],
                      let module = value["module"] as? [String: Any],
                      let path = module["relative"] as? String, let file = URL(string: path), file.isFileURL
                else { throw conflict }
                if file.standardizedFileURL.path == url.standardizedFileURL.path {
                    guard choices.count == 1 else { throw conflict }
                    return true
                }
            }
            return false
        }
        var changed = false
        func visit(_ value: Any, prior: Any?, depth: Int) throws -> Any {
            guard depth < 64 else { throw unsupported }
            if var object = value as? [String: Any] {
                let old = prior as? [String: Any]
                if var desktop = object["Desktop"] as? [String: Any],
                   let original = desktop["Content"] as? [String: Any] {
                    if backup != nil {
                        if try owns(original) {
                            guard let saved = old?["Desktop"] as? [String: Any],
                                  let content = saved["Content"] as? [String: Any], try !owns(content) else { throw conflict }
                            desktop["Content"] = content
                            changed = true
                        }
                    } else if let idle = object["Idle"] as? [String: Any], var content = idle["Content"] as? [String: Any] {
                        guard try !owns(original) else { throw conflict }
                        content["Choices"] = [["Provider": provider, "Files": [], "Configuration": config] as [String: Any]]
                        desktop["Content"] = content
                        changed = true
                    }
                    object["Desktop"] = desktop
                }
                for key in object.keys where key != "Desktop" {
                    object[key] = try visit(object[key]!, prior: old?[key], depth: depth + 1)
                }
                return object
            }
            if let array = value as? [Any] {
                let old = prior as? [Any]
                return try array.enumerated().map { index, child in
                    try visit(child, prior: old.flatMap { $0.indices.contains(index) ? $0[index] : nil }, depth: depth + 1)
                }
            }
            return value
        }
        let result = try visit(decode(data), prior: backup.map(decode), depth: 0)
        guard changed else {
            if backup != nil { return data }
            throw unsupported
        }
        return try PropertyListSerialization.data(fromPropertyList: result, format: .binary, options: 0)
    }

    static func readIndex() throws -> Data {
        guard index.resolvingSymlinksInPath().path == index.path,
              let info = try? index.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              info.isRegularFile == true, let size = info.fileSize, size < 16 << 20,
              let bytes = try? Data(contentsOf: index) else { throw unsupported }
        return bytes
    }

    @MainActor
    static func changeLock(_ lock: Bool, store: Store) throws {
        let saved = try store.get("wallpaper_lock_recovery")
        guard lock == saved.isEmpty else { return }
        if lock {
            try verify(module(lock: true))
            guard FileManager.default.isReadableFile(atPath: movie(lock: true).path) else { throw unsupported }
        }
        let original = try readIndex()
        let backup = Data(base64Encoded: saved)
        guard lock || backup != nil else { throw conflict }
        let updated = try transform(original, restoring: lock ? nil : backup)
        try withRecovery(store: store, applying: lock ? original : nil) {
            guard original != updated else { return }
            guard try readIndex() == original else { throw conflict }
            try updated.write(to: index, options: .atomic)
            for agent in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.wallpaper.agent") {
                _ = agent.terminate()
            }
        }
    }

    @MainActor
    static func withRecovery(store: Store, applying original: Data?, write: () throws -> Void) throws {
        // Commit the backup before touching the system file so a crash is recoverable.
        if let original { try store.set("wallpaper_lock_recovery", original.base64EncodedString()) }
        do {
            try write()
        } catch {
            // A failed cleanup leaves the backup available for retry. Preserve the index error.
            if original != nil { try? store.set("wallpaper_lock_recovery", "") }
            throw error
        }
        if original == nil { try store.set("wallpaper_lock_recovery", "") }
    }
}
