import Foundation

struct WallpaperBaker: Sendable {
    let item: WallpaperItem
    let seconds, fps, width, height: Int
    let properties: [String: WallpaperValue]
    let options: WallpaperRenderOptions
    let storage: [String: String]

    @MainActor
    static func bake(item: WallpaperItem, output: URL, seconds: Int, fps: Int, properties: [String: WallpaperValue],
                     width: Int = 1920, height: Int = 1080, options: WallpaperRenderOptions = .init(),
                     storage: [String: String] = [:], beforeSave: @Sendable () throws -> Void,
                     progress: @escaping @MainActor (Double) -> Void) async throws {
        let job = Self(item: item, seconds: seconds, fps: fps, width: width, height: height,
                       properties: properties, options: options, storage: storage)
        let (updates, sender) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let listener = Task {
            var last = 0.0
            for await value in updates where value > last && !Task.isCancelled {
                progress(value)
                last = value
            }
        }
        defer { sender.finish(); listener.cancel() }
        progress(0)
        try await job.export(to: output, beforeSave: beforeSave, progress: { sender.yield($0) })
        listener.cancel()
        progress(1)
    }

    private var renderer: String {
        switch item.kind {
        case .scene: "Scene"
        case .video: "Video"
        case .web, .builtIn: "Web"
        }
    }

    private func executable() throws -> URL {
        guard #available(macOS 14.2, *) else { throw LumenError("壁纸烘焙需要 macOS 14.2 或更新版本。") }
        let contents = Bundle.main.bundleURL.appending(path: "Contents")
        let helper = contents.appending(path: "Helpers/Lumen\(renderer)Baker")
        let engine = contents.appending(path: "Frameworks/libLumenSceneEngine.dylib")
        guard let signature = LumenSignature(validateResources: true, nested: true),
              signature.verifies(helper, identifier: "local.lumen.launcher.\(renderer.lowercased()).baker"),
              item.kind != .scene || signature.verifies(engine, identifier: "local.lumen.launcher.scene.engine")
        else { throw LumenError("壁纸烘焙组件签名无效，请重新安装 Lumen。") }
        return helper
    }

    func validate(output: URL) throws {
        guard (1...600).contains(seconds), [24, 30, 60].contains(fps),
              [width, height].allSatisfy({ (128...4096).contains($0) && $0.isMultiple(of: 2) }),
              (0.1...4).contains(options.speed), ["cover", "contain", "stretch"].contains(options.fill),
              [options.offsetX, options.offsetY].allSatisfy({ (-1...1).contains($0) }),
              [options.brightness, options.contrast, options.saturation].allSatisfy({ (0...2).contains($0) }),
              [1, 2, 4, 8].contains(options.msaa), output.isFileURL, output.pathExtension.lowercased() == "mp4"
        else { throw LumenError("请检查烘焙尺寸、时长、帧率和 MP4 导出路径。") }
        if item.kind != .builtIn {
            guard let file = item.file, file.isFileURL, try WallpaperItem.read(URL(fileURLWithPath: item.id)) == item
            else { throw LumenError("壁纸源文件已变化，请刷新后重试。") }
            var source = stat(), destination = stat()
            if stat(file.path, &source) == 0, stat(output.path, &destination) == 0,
               source.st_dev == destination.st_dev, source.st_ino == destination.st_ino {
                throw LumenError("请勿覆盖壁纸源文件。")
            }
        }
    }

    func writeRequest(in stage: URL, resources: URL, movie: URL) async throws -> URL {
        let cache = stage.appending(path: "cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        var request: [String: Any] = [
            "source": item.file?.path ?? "", "output": movie.path, "cache": cache.path,
            "assets": resources.appending(path: "assets").path, "audio": false, "volume": 0,
            "width": width, "height": height, "fps": fps, "duration": seconds, "warmup": 2, "seed": 1,
            "speed": renderer == "Web" ? 1 : options.speed, "fillMode": options.fill,
            "positionX": (options.offsetX + 1) / 2, "positionY": (options.offsetY + 1) / 2,
            "brightness": options.brightness, "contrast": options.contrast, "saturation": options.saturation,
            "msaa": options.msaa, "preload": options.preload
        ]
        let fields = WallpaperProperty.load(for: item)
        var values = [String: WallpaperValue]()
        for field in fields where !field.heading && field.kind != .usershortcut {
            if let value = properties[field.id], field.accepts(value) { values[field.id] = value }
            else if item.kind == .web { values[field.id] = field.initial }
        }
        if item.kind == .scene {
            let data = try WallpaperScene.propertyData(values, colorKeys: Set(fields.filter { $0.kind == .color }.map(\.id)),
                textureKeys: Set(fields.filter { $0.kind == .file || $0.kind == .scenetexture }.map(\.id)), shortcutKeys: [])
            request["properties"] = try JSONSerialization.jsonObject(with: data)
            request["storage"] = storage
        } else if renderer == "Web" {
            // Never write generated manifests into the user's wallpaper directory.
            let web = stage.appending(path: "web")
            try FileManager.default.createDirectory(at: web, withIntermediateDirectories: false)
            var entry = "index.html"
            if let file = item.file {
                let assets = try await WallpaperWebResources.prepare(options, fields: fields, values: values)
                for (path, source) in assets.files {
                    try Task.checkCancellation()
                    let target = web.appending(path: String(path.dropFirst()))
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    // Prefer a copy-on-write snapshot. COPYFILE_CLONE falls back to copying across volumes.
                    let flags = copyfile_flags_t(COPYFILE_DATA | COPYFILE_CLONE | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
                    guard copyfile(source.path, target.path, nil, flags) == 0,
                          try target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw LumenError("无法暂存网页素材，请检查文件权限和剩余空间。")
                    }
                }
                func remap(_ link: String) -> String {
                    link.replacingOccurrences(of: "lumen-wallpaper://local/lumen-assets/", with: "we-wallpaper://wallpaper/lumen-assets/")
                }
                for field in fields where field.isPath {
                    if case .string(let link) = assets.properties[field.id] { values[field.id] = .string(remap(link)) }
                }
                request["directories"] = assets.directories.mapValues { $0.map(remap) }
                let prefix = item.directory.path == "/" ? "/" : item.directory.path + "/"
                entry = String(file.path.dropFirst(prefix.count))
                request["overlays"] = assets.overlays + [item.directory.path]
            } else {
                let html = await WallpaperWeb.aurora
                try html.write(to: web.appending(path: entry), atomically: true, encoding: .utf8)
                request["source"] = web.appending(path: entry).path
            }
            let manifest = try JSONSerialization.data(withJSONObject: ["type": "web", "file": entry])
            try manifest.write(to: web.appending(path: "project.json"))
            request["directory"] = web.path
            request["properties"] = values.mapValues { ["value": $0.raw] }
        }
        let file = stage.appending(path: "request.json")
        let data = try JSONSerialization.data(withJSONObject: request)
        guard data.count <= 16 * 1024 * 1024 else { throw LumenError("烘焙参数过大。") }
        try data.write(to: file)
        return file
    }

    private func export(to output: URL, beforeSave: @Sendable () throws -> Void,
                        progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        try validate(output: output)
        let helper = try executable()
        let resources = Bundle.main.bundleURL.appending(path: "Contents/Resources/Scene")
        let fm = FileManager.default
        let stage = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: output, create: true)
        defer { try? fm.removeItem(at: stage) }
        let movie = stage.appending(path: "wallpaper.mp4")
        let request = try await writeRequest(in: stage, resources: resources, movie: movie)
        let process = Process()
        process.executableURL = helper
        process.currentDirectoryURL = stage
        process.arguments = [request.path]
        let driver = resources.appending(path: "vulkan/icd.d/MoltenVK_icd.json")
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": stage.path, "TMPDIR": stage.path,
                               "FONTCONFIG_FILE": resources.appending(path: "fonts.conf").path,
                               "VK_DRIVER_FILES": driver.path, "VK_ICD_FILENAMES": driver.path]
        try await Self.run(process, timeout: .seconds(180 + seconds * 20), progress: progress)
        try validate(output: output)
        try Self.commit(movie, to: output, beforeSave: beforeSave)
    }

    static func commit(_ movie: URL, to output: URL, beforeSave: @Sendable () throws -> Void) throws {
        try Task.checkCancellation()
        let result = try movie.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard result.isRegularFile == true, (result.fileSize ?? 0) > 0 else { throw LumenError("未生成有效的 MP4。") }
        try beforeSave()
        try Task.checkCancellation()
        guard rename(movie.path, output.path) == 0 else { throw LumenError("无法保存 MP4，请检查目录权限和剩余空间。") }
    }

    private struct Event: Decodable {
        let event: String
        let completed, total: Double?
        let code: String?
    }

    static func run(_ process: Process, timeout: Duration, progress: @escaping @Sendable (Double) -> Void) async throws {
        let result = try await process.capturedOutput(timeout: timeout, limit: 64 * 1024) { line in
            guard let event = try? JSONDecoder().decode(Event.self, from: line),
                  event.event == "progress", let n = event.completed, let total = event.total,
                  total > 0, (0...total).contains(n) else { return }
            progress(0.98 * n / total)
        }
        try Task.checkCancellation()
        let final = try? JSONDecoder().decode(Event.self, from: result.output)
        guard result.status == 0, final?.event == "complete" else {
            switch final?.code {
            case "capture_permission": throw LumenError("网页烘焙需录屏权限，请在系统设置中允许 Lumen 录屏后重试。")
            case "capture_too_slow", "encoder_unavailable": throw LumenError("请降低导出分辨率或帧率后重试。")
            case "hdr_unsupported": throw LumenError("暂不支持烘焙 HDR 视频。")
            case "capture_timeout", "render_timeout": throw LumenError("壁纸渲染超时，请检查资源后重试。")
            default: throw LumenError("壁纸烘焙失败，请检查源文件和磁盘空间。")
            }
        }
    }
}
