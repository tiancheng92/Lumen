import Foundation

struct WallpaperDownloads: Sendable {
    struct Local: Sendable {
        let directory: URL
        let damaged: Bool
        let newer: Bool
    }

    struct Backup: Identifiable, Equatable, Sendable {
        let directory: URL
        let workshopID: String
        let modified: Date
        private let device: dev_t
        private let inode: ino_t
        var id: URL { directory }

        fileprivate init?(_ directory: URL, in root: URL) {
            let parts = directory.lastPathComponent.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == ".previous", let number = UInt64(parts[1]),
                  number > 0, String(number) == parts[1], UUID(uuidString: String(parts[2])) != nil,
                  directory.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path else { return nil }
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { return nil }
            self.directory = directory
            workshopID = String(number)
            device = info.st_dev
            inode = info.st_ino
            modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        }

        func inUse(library: [WallpaperItem], activeIDs: Set<String>) -> Bool {
            let prefix = directory.standardizedFileURL.path + "/"
            return library.contains { $0.id.hasPrefix(prefix) } || activeIDs.contains { $0.hasPrefix(prefix) }
        }

        func sameDirectory(as other: Self) -> Bool {
            directory == other.directory && workshopID == other.workshopID
                && device == other.device && inode == other.inode
        }
    }

    static let defaultRoot = URL.applicationSupportDirectory.appending(path: "Lumen/Workshop/431960", directoryHint: .isDirectory)

    let root: URL

    static func removeAbandoned(in root: URL = defaultRoot) {
        guard root.resolvingSymlinksInPath().path == root.standardizedFileURL.path else { return }
        let parent = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names {
            guard name.hasPrefix(".download-"), UUID(uuidString: String(name.dropFirst(".download-".count))) != nil else { continue }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            close(fd)
            try? FileManager.default.removeItem(at: root.appending(path: name, directoryHint: .isDirectory))
        }
    }

    func previousVersions() async throws -> [Backup] {
        guard root.resolvingSymlinksInPath().path == root.standardizedFileURL.path else {
            throw LumenError("工坊目录不能是符号链接。")
        }
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [])
        } catch CocoaError.fileReadNoSuchFile { return [] }
        var versions = [Backup]()
        for entry in entries where entry.lastPathComponent.hasPrefix(".previous-") {
            try Task.checkCancellation()
            if let version = Backup(entry, in: root) { versions.append(version) }
        }
        return versions.sorted { $0.modified > $1.modified }
    }

    func canImport(_ backup: Backup) async -> Bool {
        Backup(backup.directory, in: root)?.sameDirectory(as: backup) == true && Self.checked(backup.directory) != nil
    }

    func trash(_ backup: Backup, library: [WallpaperItem], activeIDs: Set<String>,
               move: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) async throws {
        try Task.checkCancellation()
        guard !backup.inUse(library: library, activeIDs: activeIDs),
              Backup(backup.directory, in: root)?.sameDirectory(as: backup) == true else {
            throw LumenError("旧版正在使用或目录已更改，请重新检查。")
        }
        try move(backup.directory)
    }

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
