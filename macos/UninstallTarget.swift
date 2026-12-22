import AppKit
import Darwin

struct UninstallTarget: Equatable, Sendable {
    let app: String
    let id: String
    let ids: [String]
    let names: [String]
    let warning: String?

    private static let roots = ["/Applications", NSHomeDirectory() + "/Applications"]

    // Search rows use only the literal path. Repeat the filesystem checks at confirmation.
    static func allows(_ path: String) -> Bool {
        guard let root = roots.first(where: { path.hasPrefix($0 + "/") }),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        let parts = path.dropFirst(root.count + 1).split(separator: "/", omittingEmptySubsequences: false)
        guard let name = parts.last?.lowercased(), name.hasSuffix(".app"), name != "lumen.app", name != "safari.app",
              !parts.contains(where: { $0.isEmpty || $0.hasPrefix(".") }) else { return false }
        return !parts.dropLast().contains { $0.lowercased().hasSuffix(".app") }
    }

    static func candidate(_ path: String) -> Bool {
        (try? checked(path)) != nil
    }

    private static func checked(_ path: String) throws -> AppOwnership {
        guard allows(path) else { throw LumenError("只支持卸载应用程序目录内的第三方应用。") }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let package = try AppOwnership.verify(url)
        var folder = url.deletingLastPathComponent()
        while !Self.roots.contains(folder.path) {
            guard try folder.resourceValues(forKeys: [.isPackageKey]).isPackage == false,
                  folder.path != "/" else { throw LumenError("不能卸载其他软件包内的应用。") }
            folder.deleteLastPathComponent()
        }
        return package
    }

    static func inspect(_ path: String, roots: [String]) throws -> UninstallTarget {
        let package = try checked(path)
        let registered = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: package.id)
        let locations = Set(Self.roots + ["/System/Applications", "/System/Library/CoreServices"] + roots)
        let claims = package.check(roots: locations.map { URL(fileURLWithPath: $0, isDirectory: true) } + registered)
        return UninstallTarget(app: package.url.path, id: package.id, ids: claims.ids, names: claims.names, warning: claims.warning)
    }
}

// Metadata alone never grants permission to uninstall a path.
struct AppOwnership {
    let url: URL
    let id: String
    let ids: [String]
    let names: [String]

    private static func validID(_ id: String) -> Bool {
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        return id.utf8.count <= 255 && parts.count >= 2 && parts.allSatisfy {
            !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-") &&
            $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    private static func component(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && name.utf8.count <= 255 &&
        name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
        name.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil
    }

    private static let shared: Set<String> = [
        "apple", "google", "microsoft", "adobe", "mozilla", "jetbrains", "electron", "lumen",
        "shared", "common", "default", "data", "user data", "library", "developer", "applications",
        "application support", "application scripts", "saved application state", "preferences", "logs",
        "containers", "group containers", "caches", "cache", "webkit", "crashreporter", "icloud", "clouddocs"
    ]

    private static func key(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                       locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func candidate(_ name: String) -> Bool {
        component(name) && name.utf8.count >= 3 && name.count <= 80 && name.contains(where: \.isLetter) &&
        !name.contains(".") && !shared.contains(key(name))
    }

    // O_NOFOLLOW_ANY covers the application, all parent folders and Contents/MacOS.
    // Reading from the checked descriptor avoids Bundle's process-wide metadata cache.
    private static func read(_ url: URL, executable: Bool = false) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              executable ? info.st_mode & 0o111 != 0 : info.st_size <= 4 * 1024 * 1024,
              var data = try handle.read(upToCount: executable ? 32 : Int(info.st_size)) else {
            throw LumenError("应用包中的文件无效。")
        }
        if executable {
            let invalid = LumenError("无法识别应用的可执行文件。")
            guard data.count == 32 else { throw invalid }
            // For a universal executable inspect the first slice, not only the fat magic.
            let magic = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            if [FAT_MAGIC, FAT_CIGAM, FAT_MAGIC_64, FAT_CIGAM_64].contains(magic) {
                let offset: UInt64 = data.withUnsafeBytes { bytes in
                    if magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64 {
                        let value = bytes.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
                        return magic == FAT_CIGAM_64 ? value.byteSwapped : value
                    }
                    let value = bytes.loadUnaligned(fromByteOffset: 16, as: UInt32.self)
                    return UInt64(magic == FAT_CIGAM ? value.byteSwapped : value)
                }
                guard offset >= 28, offset < UInt64(info.st_size) else { throw invalid }
                try handle.seek(toOffset: offset)
                guard let slice = try handle.read(upToCount: 32), slice.count == 32 else { throw invalid }
                data = slice
            }
            let header = data.withUnsafeBytes { $0.loadUnaligned(as: mach_header.self) }
            let start = try handle.offset() - 32
            guard header.magic == MH_MAGIC || header.magic == MH_MAGIC_64, header.filetype == MH_EXECUTE,
                  header.ncmds > 0, header.ncmds <= header.sizeofcmds / 8,
                  start + 28 + UInt64(header.sizeofcmds) <= UInt64(info.st_size) else { throw invalid }
        }
        return data
    }

    private static func metadata(_ bundle: URL, at path: String = "Contents/Info.plist") throws -> [String: Any] {
        let data = try read(bundle.appendingPathComponent(path))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw LumenError("无法读取应用信息。")
        }
        return info
    }

    private static func otherMetadata(_ bundle: URL) throws -> [String: Any] {
        do { return try metadata(bundle) }
        catch let error as POSIXError where error.code == .ENOENT {
            // Some flat system services have no Contents directory or plist.
            // Keep the filename claim, but never relax checks on an uninstall target.
            var attributes = stat()
            guard lstat(bundle.appendingPathComponent("Contents").path, &attributes) != 0,
                  errno == ENOENT else { throw error }
            for path in ["Info.plist", "Resources/Info.plist"] {
                do { return try metadata(bundle, at: path) }
                catch let missing as POSIXError where missing.code == .ENOENT { continue }
            }
            return [:]
        }
    }

    private static func checked(_ bundle: URL, type: String) throws -> (id: String, name: String?) {
        let info = try metadata(bundle)
        guard info["CFBundlePackageType"] as? String == type,
              let id = info["CFBundleIdentifier"] as? String, validID(id),
              let file = info["CFBundleExecutable"] as? String, component(file) else {
            throw LumenError("应用包的标识、类型或可执行文件无效。")
        }
        _ = try read(bundle.appendingPathComponent("Contents/MacOS/" + file), executable: true)
        return (id, info["CFBundleName"] as? String)
    }

    private static func plugins(_ bundle: URL) throws -> [URL] {
        let folder = bundle.appendingPathComponent("Contents/PlugIns", isDirectory: true)
        var attributes = stat()
        guard lstat(folder.path, &attributes) == 0 else {
            if errno == ENOENT { return [] }
            throw LumenError("无法检查应用扩展目录。")
        }
        guard attributes.st_mode & S_IFMT == S_IFDIR else { throw LumenError("应用扩展目录无效。") }
        let items = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return items.filter { $0.pathExtension.lowercased() == "appex" }
    }

    private static func loginItems(_ bundle: URL) throws -> [URL] {
        let folder = bundle.appendingPathComponent("Contents/Library/LoginItems", isDirectory: true)
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return [] }
            throw LumenError("无法核对登录助手目录。")
        }
        defer { close(fd) }
        let items = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return items.filter { $0.pathExtension.lowercased() == "app" }
    }

    // Foundation may shorten /private/var to the /var symbolic link.
    // Resolve links only for competing bundles, never for the uninstall target.
    private static func physicalURL(_ url: URL) throws -> URL {
        guard let path = realpath(url.path, nil) else { throw LumenError("无法核对其他应用的位置。") }
        defer { free(path) }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
    }

    static func verify(_ app: URL) throws -> AppOwnership {
        let (id, name) = try checked(app, type: "APPL")
        let key = id.lowercased()
        guard key != "com.apple", !key.hasPrefix("com.apple."), !key.hasPrefix("local.lumen.launcher") else {
            throw LumenError("不能卸载系统应用或 Lumen 自身。")
        }
        let extensions = try plugins(app).compactMap { try? checked($0, type: "XPC!").id }
        let helpers = try loginItems(app).compactMap { try? checked($0, type: "APPL").id }
        let children = (extensions + helpers).filter { $0.hasPrefix(id + ".") }
        let names = [app.deletingPathExtension().lastPathComponent, name]
            .compactMap { $0 }.filter(candidate)
        return AppOwnership(url: app, id: id, ids: [id] + Set(children).sorted(), names: Set(names).sorted())
    }

    func check(roots: [URL]) -> (ids: [String], names: [String], warning: String?) {
        var occupied = Set<String>()
        var seen = Set<String>()
        var remaining = 10_000
        var complete = true
        func claim(_ value: String?) {
            if let value { occupied.insert(Self.key(value)) }
        }
        func directoryStatus(_ path: String) throws -> Bool? {
            var info = stat()
            if stat(path, &info) == 0 { return info.st_mode & S_IFMT == S_IFDIR }
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw LumenError("没有权限核对应用位置。")
        }
        func consider(_ entry: URL) throws {
            guard let directory = try directoryStatus(entry.path) else { return }
            let resolved = directory ? entry :
                try URL(resolvingAliasFileAt: entry, options: [.withoutUI, .withoutMounting])
            let path = try Self.physicalURL(resolved)
            guard path.path != url.path else { return }
            claim(entry.deletingPathExtension().lastPathComponent)
            guard seen.insert(path.path).inserted else { return }
            claim(path.deletingPathExtension().lastPathComponent)
            let info = try Self.otherMetadata(path)
            claim(info["CFBundleIdentifier"] as? String)
            claim(info["CFBundleName"] as? String)
            claim(info["CFBundleDisplayName"] as? String)
            for plugin in try Self.plugins(path) {
                claim(try Self.metadata(Self.physicalURL(plugin))["CFBundleIdentifier"] as? String)
            }
            for helper in try Self.loginItems(path) {
                claim(try Self.otherMetadata(Self.physicalURL(helper))["CFBundleIdentifier"] as? String)
            }
        }
        let fm = FileManager.default
        do {
            for root in roots {
                guard try directoryStatus(root.path) != nil else { continue }
                if root.pathExtension.lowercased() == "app" {
                    try consider(root)
                    continue
                }
                guard root.path != "/", root.path != NSHomeDirectory(),
                      let entries = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                                  options: .skipsPackageDescendants,
                                                  errorHandler: { _, _ in complete = false; return false }) else {
                    complete = false
                    break
                }
                for case let entry as URL in entries {
                    remaining -= 1
                    if remaining < 0 || Task.isCancelled { complete = false; break }
                    if entry.pathExtension.lowercased() == "app" {
                        entries.skipDescendants()
                        try consider(entry)
                    }
                }
                if !complete { break }
            }
        } catch { complete = false }
        guard complete else { return ([], [], "未能完整核对其他应用，仅移除应用本身。") }
        guard !occupied.contains(Self.key(id)) else { return ([], [], "其他应用也使用此标识，已保留所有关联数据。") }
        let uniqueIDs = ids.filter { !occupied.contains(Self.key($0)) }
        let uniqueNames = names.filter { !occupied.contains(Self.key($0)) }
        let shared = uniqueIDs.count < ids.count || uniqueNames.count < names.count
        return (uniqueIDs, uniqueNames, shared ? "已排除与其他应用共用的名称或扩展标识。" : nil)
    }
}
