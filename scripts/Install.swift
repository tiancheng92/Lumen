import AppKit

let fm = FileManager.default
let build = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let target = URL(fileURLWithPath: "/Applications/Lumen.app", isDirectory: true)
let identifier = "local.lumen.launcher"

func fail(_ reason: String) -> NSError {
    NSError(domain: "Lumen", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
}

@MainActor func install() throws {
    let stage = target.deletingLastPathComponent().appendingPathComponent(".Lumen-\(UUID().uuidString)")
    let bundle = stage.appendingPathComponent("Lumen.app")
    let contents = bundle.appendingPathComponent("Contents")
    let bin = contents.appendingPathComponent("MacOS")
    let resources = contents.appendingPathComponent("Resources")
    let frameworks = contents.appendingPathComponent("Frameworks")
    let helpers = contents.appendingPathComponent("Helpers")
    try fm.createDirectory(at: stage, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: stage) }
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    try fm.createDirectory(at: resources, withIntermediateDirectories: false)
    try fm.createDirectory(at: frameworks, withIntermediateDirectories: false)
    try fm.createDirectory(at: helpers, withIntermediateDirectories: false)
    for name in ["Lumen1Password", "LumenOCR", "LumenSteam"] {
        try fm.copyItem(at: build.appendingPathComponent(name), to: helpers.appendingPathComponent(name))
    }
    try fm.copyItem(at: build.appending(path: "Lumen.saver"), to: resources.appending(path: "Lumen.saver"))
    let scene = build.appending(path: "scene/out")
    for name in ["LumenScene", "LumenVideo", "LumenSceneBaker", "LumenWebBaker", "LumenVideoBaker"] {
        try fm.copyItem(at: scene.appending(path: "Helpers").appending(path: name), to: helpers.appending(path: name))
    }
    try fm.copyItem(at: scene.appending(path: "Scene"), to: resources.appending(path: "Scene"))
    for file in try fm.contentsOfDirectory(at: scene.appending(path: "Frameworks"), includingPropertiesForKeys: nil) {
        try fm.copyItem(at: file, to: frameworks.appending(path: file.lastPathComponent))
    }
    try fm.copyItem(at: build.appendingPathComponent("LumenSteam-source.tar.gz"), to: resources.appendingPathComponent("LumenSteam-source.tar.gz"))
    try fm.copyItem(at: build.appendingPathComponent("MediaRemoteAdapter.framework"), to: frameworks.appendingPathComponent("MediaRemoteAdapter.framework"))
    try fm.copyItem(at: build.appendingPathComponent("libonnxruntime.dylib"), to: frameworks.appendingPathComponent("libonnxruntime.dylib"))
    let recognition = resources.appendingPathComponent("PaddleOCR", isDirectory: true)
    try fm.createDirectory(at: recognition, withIntermediateDirectories: false)
    for file in ["rec.onnx", "dict.txt", "PaddleOCR-LICENSE", "ONNXRuntime-LICENSE", "ONNXRuntime-ThirdPartyNotices.txt", "Sources.txt"] {
        try fm.copyItem(at: build.appendingPathComponent("PaddleOCR/" + file), to: recognition.appendingPathComponent(file))
    }
    try fm.copyItem(at: build.appendingPathComponent("mediaremote-adapter.pl"), to: resources.appendingPathComponent("mediaremote-adapter.pl"))
    try fm.copyItem(at: URL(fileURLWithPath: "LICENSE"), to: resources.appendingPathComponent("LICENSE"))
    try fm.copyItem(at: build.appendingPathComponent("Lumen"), to: bin.appendingPathComponent("Lumen"))
    try fm.copyItem(at: build.appendingPathComponent("Lumen.icns"), to: resources.appendingPathComponent("Lumen.icns"))
    try fm.copyItem(at: URL(fileURLWithPath: "macos/Info.plist"), to: contents.appendingPathComponent("Info.plist"))
    let sign = Process()
    sign.executableURL = URL(fileURLWithPath: "scripts/sign.sh")
    sign.arguments = [bundle.path]
    try sign.run()
    sign.waitUntilExit()
    guard sign.terminationStatus == 0 else { throw fail("签名未通过，已取消安装") }

    let prepare = Process()
    prepare.executableURL = bin.appendingPathComponent("Lumen")
    prepare.arguments = ["--prepare-ocr"]
    try prepare.run()
    prepare.waitUntilExit()
    if prepare.terminationStatus != 0 {
        print("未能提前准备文字识别，首次画框翻译时将重试。")
    }

    if fm.fileExists(atPath: target.path) {
        guard try target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
              Bundle(url: target)?.bundleIdentifier == identifier else { throw fail("同名应用不属于 Lumen，已取消安装") }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: identifier) where app.bundleURL?.path == target.path {
            let pid = app.processIdentifier
            app.terminate()
            let deadline = Date().addingTimeInterval(5)
            while !app.isTerminated {
                // Launch Services can lag behind process exit in a command-line installer.
                if pid > 0 && kill(pid, 0) == -1 && errno == ESRCH { break }
                guard Date() < deadline else { throw fail("旧版 Lumen 仍在运行，已取消安装") }
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
        }
        guard renamex_np(bundle.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
            throw fail(String(cString: strerror(errno)))
        }
    } else {
        try fm.moveItem(at: bundle, to: target)
    }
}

do { try install() }
catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
