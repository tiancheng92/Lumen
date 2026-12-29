import CryptoKit
import Foundation
import UniformTypeIdentifiers
import os

// Foundation abbreviates /private/var to /var. O_NOFOLLOW_ANY needs the physical path.
private func resourcePath(_ path: String) -> String? {
    guard path.hasPrefix("/"), path != "/", !path.contains("\0"), let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    let actual = String(cString: resolved)
    return actual == path || URL(fileURLWithPath: actual).standardizedFileURL.path == path ? actual : nil
}

extension WallpaperRenderOptions {
    var overlayRoots: [String] {
        var seen = Set<String>()
        return overlays.prefix(8).compactMap(resourcePath).filter { path in
            guard (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            else { return false }
            return seen.insert(path).inserted
        }
    }
}

struct WallpaperWebResources: Sendable {
    var overlays = [String]()
    var files = [String: URL]()
    var directories = [String: [String]]()
    var properties = [String: WallpaperValue]()

    static func mediaType(_ ext: String) -> String? {
        switch ext {
        case "ogg": return "audio/ogg"
        case "webm": return "video/webm"
        case "ktx2": return "image/ktx2"
        case "hdr": return "image/vnd.radiance"
        case "dds": return "image/vnd-ms.dds"
        default:
            guard let type = UTType(filenameExtension: ext),
                  [.image, .movie, .audio].contains(where: type.conforms(to:)) else { return nil }
            return type.preferredMIMEType
        }
    }

    static func prepare(_ options: WallpaperRenderOptions, fields: [WallpaperProperty],
                        values: [String: WallpaperValue]) async throws -> Self {
        let roots = options.overlayRoots
        guard roots.count == options.overlays.count else { throw LumenError("网页资源目录已失效，请重新选择。") }
        var result = Self(overlays: roots, properties: values)
        for field in fields where field.isPath {
            guard field.kind != .usershortcut else { result.properties[field.id] = nil; continue }
            guard case .string(let path) = values[field.id], path.hasPrefix("/") else { continue }
            let dir = field.kind == .directory
            guard let path = resourcePath(path) else { throw LumenError("请选择有效的本地资源。") }
            let url = URL(fileURLWithPath: path)
            let folder = "/lumen-assets/" + UUID().uuidString + "/"
            let children = dir ? try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                                                             options: .skipsHiddenFiles) : [url]
            var links = [String]()
            for file in children {
                try Task.checkCancellation()
                guard !file.lastPathComponent.hasPrefix("."), mediaType(file.pathExtension.lowercased()) != nil,
                      resourcePath(file.path) == file.path,
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                let key = folder + file.lastPathComponent
                result.files[key] = file
                links.append(URL(string: "lumen-wallpaper://local" + folder)!.appending(path: file.lastPathComponent).absoluteString)
                if links.count == 4096 { break }
            }
            guard let first = links.first else { throw LumenError("请选择可读取的图片、视频、音频或包含这些资源的目录。") }
            if dir { result.directories[field.id] = links.sorted() }
            result.properties[field.id] = .string(dir ? "lumen-wallpaper://local" + folder : first)
        }
        return result
    }

    func open(_ url: URL, root: String, range: String?) throws -> (FileHandle, HTTPURLResponse) {
        if let file = files[url.path(percentEncoded: false)] {
            return try WallpaperAssets.openFile(url, root: file.deletingLastPathComponent().path, range: range,
                                                 mappedName: file.lastPathComponent)
        }
        if !["html", "htm"].contains(url.pathExtension.lowercased()), url.lastPathComponent.lowercased() != "project.json" {
            for overlay in overlays {
                if let value = try? WallpaperAssets.openFile(url, root: overlay, range: range) { return value }
            }
        }
        return try WallpaperAssets.openFile(url, root: root, range: range)
    }

    private static let live2DPatch: String? = {
        guard let url = Bundle.main.url(forResource: "WRLive2DCompatibility", withExtension: "js", subdirectory: "Scene")
        else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }()
    private static let live2DCache = OSAllocatedUnfairLock(initialState: [(key: Data, value: Data)]())

    // Match only the upstream WebRenderer's known Cubism runtime and bootstrap.
    static func adaptLive2D(_ original: Data) -> Data? {
        let boundary = "  const WL = window.WallpaperLayout;"
        guard original.range(of: Data(boundary.utf8)) != nil else { return nil }
        let key = Data(SHA256.hash(data: original))
        if let hit = live2DCache.withLock({ entries in entries.first { $0.key == key }?.value }) {
            return hit
        }
        guard let script = String(data: original, encoding: .utf8), !script.contains("__wrLive2DCompatibility") else { return nil }
        let parts = script.components(separatedBy: boundary)
        let bootstrap = """
            app = new Application({
              view: document.getElementById("canvas"),
              transparent: true,
              autoStart: true,
              resizeTo: window,
              antialias: true
            });
        """
        guard parts.count == 2, parts[1].components(separatedBy: bootstrap).count == 2,
              SHA256.hash(data: Data(parts[0].utf8)).map({ String(format: "%02x", $0) }).joined() ==
                  "07d88ba7497b331d76781cc1d72e056a2a202b48a9027ffa24245b1dbe76fdc8",
              let patch = live2DPatch else { return nil }
        var runtime = parts[0]
        for pair in ["ARRAY_BUFFER, vertexArray", "ARRAY_BUFFER, uvArray", "ELEMENT_ARRAY_BUFFER, indexArray"] {
            let upload = "this.gl.bufferData(this.gl.\(pair), this.gl.DYNAMIC_DRAW);"
            runtime = runtime.replacingOccurrences(of: upload, with: "if (!bufferData.__wrUploaded) " + upload)
        }
        let retina = bootstrap.replacingOccurrences(of: "resizeTo: window,", with: "resizeTo: window, resolution: devicePixelRatio || 1, autoDensity: true,")
        let body = parts[1].replacingOccurrences(of: bootstrap, with: retina + "\n    __wrLive2DCompatibility.attachApplication(app);")
        let adapted = Data((runtime + patch + "\n" + boundary + body).utf8)
        live2DCache.withLock { entries in
            if !entries.contains(where: { $0.key == key }) {
                if entries.count >= 4 { entries.removeFirst() }
                entries.append((key, adapted))
            }
        }
        return adapted
    }
}
