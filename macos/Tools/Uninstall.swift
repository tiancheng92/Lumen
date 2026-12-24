import AppKit
import Carbon.HIToolbox

struct UninstallItem: Decodable, Sendable {
    enum Kind: String, Decodable { case app, id, name }
    let path: String
    let size: UInt64?
    let kind: Kind
    let device: UInt64
    let inode: UInt64

    var selectable: Bool { kind == .app || (kind == .id && size != nil) }
    var url: URL { URL(fileURLWithPath: path) }

    func matches(_ other: Self) -> Bool {
        path.utf8.elementsEqual(other.path.utf8) && kind == other.kind && device == other.device && inode == other.inode
    }

    func verifyIdentity() throws {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        defer { if fd >= 0 { close(fd) } }
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_dev >= 0, UInt64(info.st_dev) == device, info.st_ino == inode,
              info.st_mode & S_IFMT == S_IFDIR || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1) else {
            throw LumenError("路径或文件已改变，请重新预览。\n\(path)")
        }
    }

    func moveToTrash() throws {
        try verifyIdentity()
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch CocoaError.fileWriteNoPermission where kind == .app {
            // Finder can present the system authentication dialog for an admin-owned app.
            guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
            else { throw LumenError("请打开访达后重试。") }
            let events = ApplicationEvents(pid: finder.processIdentifier, timeout: 120)
            guard events.permission(prompt: true) == noErr else {
                throw LumenError("需要访达协助移除应用。请在「隐私与安全性 → 自动化」中允许 Lumen 控制访达。")
            }
            try verifyIdentity()
            guard let alias = NSAppleEventDescriptor(fileURL: url).coerce(toDescriptorType: typeAlias),
                  alias.fileURLValue?.path == path else { throw LumenError("无法核对应用位置，请重新预览。") }
            do {
                _ = try events.send("core", "delo", object: alias, interactive: true)
            } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == userCanceledErr {
                throw LumenError("已取消移到废纸篓。")
            }
            var info = stat()
            guard lstat(path, &info) == -1, errno == ENOENT else {
                throw LumenError("访达未移走应用，请检查权限后重试。")
            }
        }
    }
}

struct UninstallPreview: Sendable {
    let target: UninstallTarget
    let items: [UninstallItem]

    private struct Request: Encodable {
        let app: String
        let library: String
        let ids: [String]
        let names: [String]
        let measure: Bool
    }

    static func scan(_ path: String, roots: [String], measure: Bool = true) throws -> Self {
        let target = try UninstallTarget.inspect(path, roots: roots)
        let request = Request(app: target.app, library: URL.libraryDirectory.path, ids: target.ids,
                              names: target.names, measure: measure)
        let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        guard let ptr = lumen_uninstall_scan(json) else { throw LumenError("无法安全读取应用，请检查路径和访问权限。") }
        defer { lumen_free(ptr) }
        let items = try JSONDecoder().decode([UninstallItem].self, from: Data(bytes: ptr, count: strlen(ptr)))
        guard items.first?.kind == .app, items.first?.path == target.app else {
            throw LumenError("应用路径已变化，请重新预览。")
        }
        return Self(target: target, items: items)
    }

    // The preview is the upper bound. Never add new discoveries to a confirmed operation.
    func validated(_ selected: Set<String>, against current: Self) throws -> [UninstallItem] {
        let chosen = items.filter { selected.contains($0.path) && $0.selectable }
        guard !chosen.isEmpty, chosen.count == selected.count, target == current.target,
              let app = items.first, app.kind == .app, current.items.first?.matches(app) == true,
              chosen.allSatisfy({ item in current.items.contains { item.matches($0) && $0.selectable } }) else {
            throw LumenError("应用、文件或归属已变化，请重新预览。")
        }
        try app.verifyIdentity()
        for item in chosen where item.kind != .app { try item.verifyIdentity() }
        return chosen
    }

    @MainActor var running: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == target.app && !$0.isTerminated }
    }

    @MainActor func moveToTrash(_ selected: Set<String>, roots: [String], allowQuit: Bool) async throws -> Int {
        func check() async throws -> [UninstallItem] {
            try await Task.detached(priority: .userInitiated) {
                let dataSelected = selected != [target.app]
                return try validated(selected, against: Self.scan(target.app, roots: roots, measure: dataSelected))
            }.value
        }
        var chosen = try await check()
        if chosen.contains(where: { $0.kind != .app }),
           NSRunningApplication.runningApplications(withBundleIdentifier: target.id)
            .contains(where: { !$0.isTerminated && $0.bundleURL?.path != target.app }) {
            throw LumenError("另一份相同标识的应用正在运行，已保留所有文件。")
        }
        let processes = running
        if !processes.isEmpty {
            guard allowQuit, processes.allSatisfy({ $0.bundleIdentifier == target.id }),
                  processes.allSatisfy({ $0.terminate() }) else {
                throw LumenError("请先退出目标应用，再重新预览。")
            }
            for _ in 0..<100 {
                if processes.allSatisfy(\.isTerminated) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard processes.allSatisfy(\.isTerminated) else { throw LumenError("应用未退出，已取消操作。") }
            chosen = try await check()
        }
        for (index, item) in chosen.enumerated() {
            do {
                guard running.isEmpty else { throw LumenError("应用正在运行。") }
                try await Task.detached(priority: .userInitiated) { try item.moveToTrash() }.value
            } catch {
                throw LumenError("已移入废纸篓 \(index) 项，已停止。\n\(item.path)\n\(error.localizedDescription)")
            }
        }
        return chosen.count
    }
}
