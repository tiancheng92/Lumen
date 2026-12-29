import Foundation

@MainActor
func wallpaperBakeTests() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let source = root.appending(path: "original.mp4"), output = root.appending(path: "copy.mp4")
    try Data([0, 1, 2]).write(to: source)
    try fm.linkItem(at: source, to: output)
    func job(_ file: URL, fps: Int = 30, values: [String: WallpaperValue] = [:]) throws -> WallpaperBaker {
        try WallpaperBaker(item: WallpaperItem.read(file), seconds: 1, fps: fps, width: 256, height: 144,
                           properties: values, options: .init(speed: 1.5), storage: ["clock": "12"])
    }
    let video = try job(source)
    do { try video.validate(output: output); preconditionFailure("Accepted source file alias") }
    catch let problem as LumenError { precondition(problem.message.contains("覆盖")) }
    try fm.removeItem(at: output)
    try video.validate(output: output)
    do { try job(source, fps: 120).validate(output: output); preconditionFailure("Invalid rate") }
    catch is LumenError {}

    let stagedMovie = root.appending(path: "new.mp4")
    try Data([1]).write(to: output)
    try Data([2]).write(to: stagedMovie)
    do {
        try WallpaperBaker.commit(stagedMovie, to: output) { throw CocoaError(.fileWriteNoPermission) }
        preconditionFailure("Ignored failed saver install")
    } catch is CocoaError {}
    precondition((try? Data(contentsOf: output)) == Data([1]))
    try WallpaperBaker.commit(stagedMovie, to: output) {}
    precondition((try? Data(contentsOf: output)) == Data([2]))

    func request(_ job: WallpaperBaker) async throws -> [String: Any] {
        let stage = root.appending(path: UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let url = try await job.writeRequest(in: stage, resources: root, movie: output)
        let data = try Data(contentsOf: url)
        guard let request = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { preconditionFailure() }
        precondition(request["audio"] as? Bool == false && request["volume"] as? Int == 0)
        return request
    }
    var options = WallpaperRenderOptions()
    options.fill = "contain"
    options.offsetX = -1
    options.offsetY = 1
    options.brightness = 0.5
    options.contrast = 0
    options.saturation = 1.25
    let adjusted = try await request(WallpaperBaker(item: video.item, seconds: 1, fps: 30, width: 256, height: 144,
                                                    properties: [:], options: options, storage: [:]))
    precondition(adjusted["fillMode"] as? String == "contain" && adjusted["positionX"] as? Double == 0 &&
                 adjusted["positionY"] as? Double == 1 && adjusted["brightness"] as? Double == 0.5 &&
                 adjusted["contrast"] as? Double == 0 && adjusted["saturation"] as? Double == 1.25)
    let manifest = root.appending(path: "project.json")
    let meta = #""general":{"properties":{"launch":{"type":"usershortcut"},"tint":{"type":"color","value":"1 0 0"},"photo":{"type":"file","value":""}}}"#
    try Data("{\"type\":\"scene\",\"file\":\"scene.json\",\(meta)}".utf8).write(to: manifest)
    try Data("{}".utf8).write(to: root.appending(path: "scene.json"))
    let values: [String: WallpaperValue] = ["launch": .string("/bin/false"), "tint": .string("0 1 0")]
    let scene = try await request(job(manifest, values: values))
    let sceneProps = scene["properties"] as? [String: Any]
    precondition(sceneProps?["launch"] == nil && (sceneProps?["tint"] as? [String: String])?["type"] == "color")
    precondition(scene["speed"] as? Double == 1.5 && (scene["storage"] as? [String: String])?["clock"] == "12")
    try Data("{\"type\":\"web\",\"file\":\"index.html\",\(meta)}".utf8).write(to: manifest)
    try Data("<body>Test</body>".utf8).write(to: root.appending(path: "index.html"))
    let photo = root.appending(path: "illustration.png")
    try Data([1, 2, 3]).write(to: photo)
    var webValues = values
    webValues["photo"] = .string(photo.path)
    let web = try await request(job(manifest, values: webValues))
    guard let props = web["properties"] as? [String: [String: String]],
          let link = props["photo"]?["value"], let path = URL(string: link)?.path,
          let page = web["directory"] as? String else { preconditionFailure("Missing web property") }
    precondition(link.hasPrefix("we-wallpaper://wallpaper/lumen-assets/") && fm.fileExists(atPath: page + path))
    precondition(props["launch"] == nil && web["speed"] as? Double == 1)
    try Data([4, 5, 6]).write(to: photo)
    let staged = try Data(contentsOf: URL(fileURLWithPath: page + path))
    precondition(staged == Data([1, 2, 3]))

    func helper(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        return process
    }
    let (updates, feed) = AsyncStream<Double>.makeStream()
    let ok = helper(#"""
        printf '{"event":"progress","completed":'
        printf '1,"total":2}\n'
        sleep 0.1
        echo '{"event":"complete"}'
        printf '\n \t\r\n'
        """#)
    try await WallpaperBaker.run(ok, timeout: .seconds(3)) { feed.yield($0) }
    feed.finish()
    var iterator = updates.makeAsyncIterator()
    let fraction = await iterator.next()
    precondition(fraction == 0.49)
    // A stream can exceed the old total cap without any individual event being large.
    let many = helper(#"""
        /usr/bin/awk 'BEGIN { for(i=0;i<36000;i++) printf "{\"event\":\"progress\",\"completed\":%d,\"total\":36000,\"padding\":\"%064d\"}\n", i, 0 }'
        echo '{"event":"complete"}'
        """#)
    try await WallpaperBaker.run(many, timeout: .seconds(15)) { _ in }
    let oversized = helper(#"/usr/bin/awk 'BEGIN { printf "%070000d\n",0 }'"#)
    do {
        try await WallpaperBaker.run(oversized, timeout: .seconds(3)) { _ in }
        preconditionFailure("Accepted oversized line")
    } catch let error as URLError { precondition(error.code == .dataLengthExceedsMaximum) }
    let failure = helper(#"echo '{"event":"error","code":"capture_permission"}'; echo"#)
    do {
        try await WallpaperBaker.run(failure, timeout: .seconds(3)) { _ in }
        preconditionFailure("Accepted zero exit without completion")
    } catch let error as LumenError { precondition(error.message.contains("录屏权限")) }
    let slow = helper("exec /bin/sleep 15")
    let task = Task { try await WallpaperBaker.run(slow, timeout: .seconds(3)) { _ in } }
    let deadline = ContinuousClock.now + .seconds(2)
    while !slow.isRunning && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    precondition(slow.isRunning)
    task.cancel()
    do { try await task.value; preconditionFailure("Cancelled export succeeded") }
    catch is CancellationError {}
    while slow.isRunning && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!slow.isRunning)
}
