import Foundation

struct WallpaperDownloads: Sendable {
    struct Local: Sendable {
        let directory: URL
        let damaged: Bool
        let newer: Bool
    }

    let root: URL

    static func checked(_ directory: URL) -> WallpaperItem? {
        guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path,
              (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        return try? WallpaperItem.read(directory)
    }

    func inspect(_ items: [WallpaperWorkshopPage.Item], library: [WallpaperItem]) async -> [String: Local] {
        let ids = Set(items.map(\.id))
        var imported = [String: URL]()
        for entry in library where entry.kind != .builtIn {
            let directory = entry.directory
            if ids.contains(directory.lastPathComponent), directory.deletingLastPathComponent().lastPathComponent == "431960" {
                imported[directory.lastPathComponent] = directory
            }
        }
        var result = [String: Local]()
        for item in items {
            if Task.isCancelled { break }
            let destination = root.appending(path: item.id, directoryHint: .isDirectory)
            let exists = FileManager.default.fileExists(atPath: destination.path)
            guard let directory = exists ? destination : imported[item.id] else { continue }
            guard let local = Self.checked(directory) else {
                result[item.id] = Local(directory: directory, damaged: true, newer: false)
                continue
            }
            // Steam can replace the entry in place without changing the directory's timestamp.
            let modified = [directory, directory.appending(path: "project.json"), local.file].compactMap { file in
                try? file?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }.max()
            result[item.id] = Local(directory: directory, damaged: false, newer: item.hasUpdate(since: modified))
        }
        return result
    }

    func stage() async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        guard root.resolvingSymlinksInPath().path == root.standardizedFileURL.path else {
            throw LumenError("工坊目录不能是符号链接。")
        }
        let scratch = root.appending(path: ".download-\(UUID())", directoryHint: .isDirectory)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        return scratch
    }

    func install(_ item: WallpaperWorkshopPage.Item, from scratch: URL) async throws -> (URL, URL?) {
        let fm = FileManager.default
        let destination = root.appending(path: item.id, directoryHint: .isDirectory)
        let source = scratch.appending(path: item.id, directoryHint: .isDirectory)
        guard scratch.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              source.resolvingSymlinksInPath().path == source.standardizedFileURL.path,
              (try source.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true,
              let checked = try? WallpaperItem.read(source),
              checked.kind.rawValue == WallpaperWorkshopPage.kinds[item.kind] else {
            throw LumenError("作品入口或类型无效，原文件已保留。")
        }
        try Task.checkCancellation()
        var previous: URL?
        if fm.fileExists(atPath: destination.path) {
            guard destination.resolvingSymlinksInPath().path == destination.standardizedFileURL.path,
                  try destination.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw LumenError("原目录异常，未覆盖。")
            }
            let backup = root.appending(path: ".previous-\(item.id)-\(UUID())", directoryHint: .isDirectory)
            try fm.moveItem(at: destination, to: backup)
            previous = backup
        }
        do {
            try fm.moveItem(at: source, to: destination)
            return (destination, previous)
        } catch {
            if let previous { try? fm.moveItem(at: previous, to: destination) }
            throw error
        }
    }
}
