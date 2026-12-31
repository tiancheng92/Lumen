import Foundation

@MainActor
func wallpaperSceneTests() async throws {
    let dir = URL.temporaryDirectory.appending(path: "scene-share-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "scene.pkg")
    let packages = WallpaperScenePackages()
    let missing = await packages.snapshot(file)
    precondition(missing == nil)
    try Data([1, 2, 3]).write(to: file)
    if let first = await packages.snapshot(file) {
        let second = await packages.snapshot(file)
        precondition(first === second)
        try Data([4, 5, 6]).write(to: file, options: .atomic)
        let replacement = await packages.snapshot(file)
        precondition(replacement != nil && replacement !== first)
        precondition((try? Data(contentsOf: first.file)) == Data([1, 2, 3]))
        try Data().write(to: file)
        let empty = await packages.snapshot(file)
        precondition(empty == nil)
        precondition((try? Data(contentsOf: replacement!.file)) == Data([4, 5, 6]))
    }
    if #available(macOS 14.2, *) {
        do {
            _ = try await WallpaperRuntime.sceneRuntime()
            preconditionFailure("The test executable must not launch an unverified renderer")
        } catch let error as LumenError {
            precondition(error.message.contains("签名"))
        }
    }

    func helper(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        return process
    }
    func waitUntil(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        precondition(done())
    }

    let handshake = """
        echo '{"event":"scene-ready"}'
        echo '{"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"activate"}' || exit 1
        echo '{"event":"activated"}'

        """
    var failures = 0
    let player = helper(handshake + """
        read -r cmd && test "$cmd" = '{"cmd":"pause"}' || exit 2
        read -r cmd && test "$cmd" = '{"cmd":"resume"}' || exit 3
        echo '{"event":"renderer-error"}'
        read -r cmd
        """)
    let scene = try await WallpaperScene.launch(player, timeout: .seconds(3), initiallyPaused: true) { failures += 1 }
    scene.setPaused(true)
    scene.setPaused(true)
    scene.setPaused(false)
    try await waitUntil { failures == 1 && !player.isRunning }
    precondition(![2, 3].contains(player.terminationStatus))
    scene.stop()

    let shared = helper(#"""
        test "$MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS" = 0 || exit 50
        echo '{"display":8,"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"activate","display":8}' || exit 51
        echo '{"display":8,"event":"activated"}'
        read -r cmd && test "$(printf %s "$cmd" | /usr/bin/plutil -extract cmd raw -o - -)" = frameTiming || exit 96
        token="$(printf %s "$cmd" | /usr/bin/plutil -extract token raw -o - -)" || exit 97
        printf '{"display":8,"event":"frame-timing","token":"%s","fps":59.9,"gpuMS":1.25}\n' "$token"
        read -r cmd && test "$cmd" = '{"cmd":"attachDisplay","display":9,"metalfx":true,"msaa":4,"preload":true,"scale":0.75,"screen":2}' || exit 52
        echo '{"display":9,"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"fps","display":9,"value":60}' || exit 64
        read -r cmd && test "$cmd" = '{"cmd":"fillmode","display":9,"value":"contain"}' || exit 65
        read -r cmd && test "$cmd" = '{"cmd":"activate","display":9}' || exit 53
        echo '{"display":9,"event":"activated"}'
        read -r cmd && test "$cmd" = '{"cmd":"pause","display":9}' || exit 54
        read -r cmd && test "$cmd" = '{"cmd":"attachDisplay","display":10,"scale":1,"screen":2}' || exit 55
        echo '{"display":10,"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"activate","display":10}' || exit 56
        echo '{"display":10,"event":"activated"}'
        read -r cmd && test "$cmd" = '{"cmd":"detachDisplay","display":9}' || exit 57
        echo '{"display":9,"event":"renderer-error"}'
        read -r cmd && token="$(printf %s "$cmd" | /usr/bin/plutil -extract token raw -o - -)" || exit 58
        printf '{"display":8,"event":"script-storage","token":"%s","values":{}}\n' "$token"
        printf '{"display":10,"event":"script-storage","token":"%s","values":{"id":"2"}}\n' "$token"
        read -r cmd && test "$cmd" = '{"cmd":"attachDisplay","display":11,"scale":1,"screen":3}' || exit 59
        echo '{"display":11,"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"activate","display":11}' || exit 81
        echo '{"display":11,"event":"activation-failed"}'
        read -r cmd && test "$cmd" = '{"cmd":"detachDisplay","display":11}' || exit 60
        read -r cmd && test "$cmd" = '{"cmd":"attachDisplay","display":12,"scale":1,"screen":3}' || exit 67
        echo '{"display":11,"event":"activation-failed"}'
        echo '{"display":12,"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"activate","display":12}' || exit 68
        echo '{"display":12,"event":"activated"}'
        read -r cmd && test "$cmd" = '{"cmd":"detachDisplay","display":12}' || exit 69
        for channel in 13 14; do
            read -r cmd && test "$cmd" = '{"cmd":"attachDisplay","display":'"$channel"',"scale":1,"screen":3}' || exit 70
            echo '{"display":'"$channel"',"event":"renderer-error"}'
            read -r cmd && test "$cmd" = '{"cmd":"detachDisplay","display":'"$channel"'}' || exit 71
        done
        read -r cmd && test "$cmd" = '{"cmd":"attachDisplay","display":15,"scale":1,"screen":3}' || exit 73
        echo '{"display":15,"event":"renderer-error"}'
        read -r cmd && test "$cmd" = '{"cmd":"detachDisplay","display":15}' || exit 74
        : > "$DETACHED"
        read -r cmd && test "$cmd" = '{"cmd":"attachDisplay","display":16,"scale":1,"screen":3}' || exit 76
        echo '{"display":16,"event":"scene-ready"}'
        read -r cmd && test "$cmd" = '{"cmd":"detachDisplay","display":16}' || exit 77
        read -r cmd && test "$cmd" = '{"cmd":"attachDisplay","display":17,"scale":1,"screen":3}' || exit 78
        echo '{"display":16,"event":"first-frame-presented"}'
        echo '{"display":17,"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"activate","display":17}' || exit 79
        echo '{"display":17,"event":"activated"}'
        read -r cmd && test "$cmd" = '{"cmd":"detachDisplay","display":17}' || exit 80
        read -r cmd && test "$cmd" = '{"cmd":"pause","display":8}' || exit 61
        exit 0
        """#)
    let detached = dir.appending(path: "detached")
    shared.environment = ["PATH": "/usr/bin:/bin", "DETACHED": detached.path]
    var stoppedChannels = [Int]()
    let leader = try await WallpaperScene.launch(shared, timeout: .seconds(3), display: 8, sharing: ["same"]) {
        stoppedChannels.append(8)
    }
    let unrelated = await WallpaperScene.frameTimings(for: [getpid()])
    let timings = await WallpaperScene.frameTimings(for: [shared.processIdentifier])
    precondition(unrelated.isEmpty && timings.count == 1 && timings[0].hasSuffix("59.9 FPS  ·  GPU 1.25 ms/帧"))
    // When the main monitor changes, a surviving desktop can move without resizing.
    let store = try Store(directory: dir)
    let wallpapers = Wallpapers(store: store, widgets: try Widgets(store: store))
    wallpapers.setActive(true)
    if let display = wallpapers.displays.first {
        let frame = display.frame
        display.player = leader
        display.frame.origin.x += 100
        wallpapers.refreshDisplays()
        precondition(wallpapers.displays.first === display && display.frame == frame)
        precondition(display.player === leader && !display.loading && shared.isRunning)
        display.player = nil
    }
    wallpapers.setActive(false)
    let peer = try await WallpaperScene.launch(helper("exit 62"), timeout: .seconds(3), initiallyPaused: true,
        options: WallpaperRenderOptions(volume: 1, fill: "contain", preload: true, fps: 60, scale: 0.75, metalFX: true, msaa: 4),
        display: 2, sharing: ["same"]) { stoppedChannels.append(9) }
    let replacement = try await WallpaperScene.launch(helper("exit 63"), timeout: .seconds(3),
        display: 2, sharing: ["same"]) { stoppedChannels.append(10) }
    precondition(leader.sharesRenderer(with: peer) && leader.sharesRenderer(with: replacement))
    peer.stop()
    let routed = try await replacement.exportScriptStorage()
    precondition(routed == ["id": "2"] && stoppedChannels.isEmpty)
    let isolated = helper("""
        echo '{"display":4,"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"activate","display":4}' || exit 66
        echo '{"display":4,"event":"activated"}'
        read -r cmd
        """)
    let otherProject = try await WallpaperScene.launch(isolated, timeout: .seconds(3),
        display: 4, sharing: ["different"]) { preconditionFailure() }
    precondition(!otherProject.sharesRenderer(with: leader))
    otherProject.stop()
    let hotplug = try await WallpaperScene.launch(helper("exit 72"), timeout: .seconds(3),
        display: 3, sharing: ["same"]) { preconditionFailure() }
    precondition(hotplug.sharesRenderer(with: leader) && stoppedChannels.isEmpty)
    hotplug.stop()
    let unused = helper("exit 75")
    // Repeated failures affect only the new screen and must never start a second renderer.
    do {
        _ = try await WallpaperScene.launch(unused, timeout: .seconds(3),
            display: 3, sharing: ["same"]) { preconditionFailure() }
        preconditionFailure("Rejected display was reported as visible")
    } catch is LumenError {}
    precondition(unused.processIdentifier == 0 && shared.isRunning && stoppedChannels.isEmpty)
    // Unplugging during the retry delay must not open another channel.
    let unplugged = Task {
        try await WallpaperScene.launch(unused, timeout: .seconds(3),
            display: 3, sharing: ["same"]) { preconditionFailure() }
    }
    try await waitUntil { FileManager.default.fileExists(atPath: detached.path) }
    unplugged.cancel()
    do { _ = try await unplugged.value; preconditionFailure() } catch is CancellationError {}
    precondition(unused.processIdentifier == 0)
    // A missing first frame must not consume the whole retry window or strand the other screens.
    let reconnected = try await WallpaperScene.launch(unused, timeout: .seconds(6),
        display: 3, sharing: ["same"]) { preconditionFailure() }
    precondition(reconnected.sharesRenderer(with: leader) && unused.processIdentifier == 0 && stoppedChannels.isEmpty)
    reconnected.stop()
    leader.setPaused(true)
    try await waitUntil { stoppedChannels.count == 2 && !shared.isRunning }
    precondition(stoppedChannels.sorted() == [8, 10] && shared.terminationStatus == 0 && unused.processIdentifier == 0)

    // Verify Metal mirror attach protocol, mirror flag detection, and duplicate-command suppression.
    let mirrorHost = helper(#"""
        echo '{"display":20,"event":"scene-ready"}'
        echo '{"display":20,"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"activate","display":20}' || exit 90
        echo '{"display":20,"event":"activated"}'
        read -r cmd && test "$cmd" = '{"cmd":"attachDisplay","display":21,"mirror":true,"mirrorLeader":20,"scale":1,"screen":21}' || exit 91
        echo '{"display":21,"event":"scene-ready","mirrored":true}'
        echo '{"display":21,"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"activate","display":21}' || exit 92
        echo '{"display":21,"event":"activated"}'
        read -r cmd && test "$cmd" = '{"cmd":"fps","display":21,"value":60}' || exit 93
        read -r cmd && test "$cmd" = '{"cmd":"muted","display":21,"value":false}' || exit 94
        read -r cmd && test "$cmd" = '{"cmd":"detachDisplay","display":21}' || exit 95
        read -r cmd && test "$cmd" = '{"cmd":"pause","display":20}' || exit 96
        exit 0
        """#)
    let mirrorLeader = try await WallpaperScene.launch(
        mirrorHost, timeout: .seconds(3), display: 20, sharing: ["mirror-test"],
        screenPixels: CGSize(width: 3840, height: 2160), maxFPS: 60) {}
    precondition(!mirrorLeader.isMirror)
    let mirroredPeer = try await WallpaperScene.launch(
        helper("exit 97"), timeout: .seconds(3), display: 21, sharing: ["mirror-test"],
        mirror: true, screenPixels: CGSize(width: 2560, height: 1440), maxFPS: 60) {}
    precondition(mirroredPeer.isMirror && mirroredPeer.sharesRenderer(with: mirrorLeader))
    mirroredPeer.setProperties(["wind": .number(50)])
    var mirrorOpts = WallpaperRenderOptions.defaults(.scene)
    mirrorOpts.fps = 60
    mirrorOpts.speed = 2
    mirrorOpts.fill = "contain"
    mirroredPeer.apply(mirrorOpts, spectrum: false)
    mirroredPeer.setSoundEnabled(true)
    mirroredPeer.stop()
    mirrorLeader.setPaused(true)
    try await waitUntil { !mirrorHost.isRunning }
    precondition(mirrorHost.terminationStatus == 0)
    mirrorLeader.stop()

    let controlled = helper(#"""
        echo '{"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"setProperty","key":"clock","value":true}' || exit 21
        read -r cmd && test "$cmd" = '{"cmd":"setProperty","key":"color","type":"color","value":"1 0.5 0"}' || exit 22
        read -r cmd && test "${#cmd}" -gt 131072 || exit 30
        read -r cmd && test "$cmd" = '{"cmd":"setProperty","key":"title","value":"a\n\"b"}' || exit 23
        read -r cmd && test "$cmd" = '{"cmd":"setProperty","key":"wind","value":42.5}' || exit 24
        read -r cmd && test "$cmd" = '{"cmd":"activate"}' || exit 25
        echo '{"event":"activated"}'
        read -r cmd && test "$cmd" = '{"cmd":"setProperty","key":"color","type":"color","value":"0 1 0"}' || exit 26
        read -r cmd && test "$cmd" = '{"cmd":"muted","value":false}' || exit 27
        read -r cmd && test "$cmd" = '{"cmd":"muted","value":true}' || exit 28
        read -r cmd && test "$cmd" = '{"cmd":"pause"}' || exit 29
        exit 0
        """#)
    var ended = false
    let custom = try await WallpaperScene.launch(controlled, timeout: .seconds(3),
        properties: ["clock": .bool(true), "wind": .number(42.5), "color": .string("1 0.5 0"),
                     "text": .string(String(repeating: "x", count: 131072)), "title": .string("a\n\"b")],
        colorKeys: ["color"]) { ended = true }
    custom.setSoundEnabled(false)
    custom.setProperties(["color": .string("0 1 0")])
    custom.setSoundEnabled(true)
    custom.setSoundEnabled(true)
    custom.setSoundEnabled(false)
    custom.setPaused(true)
    try await waitUntil { ended && !controlled.isRunning }
    precondition(controlled.terminationStatus == 0)

    let settings = WallpaperRenderOptions(volume: 0.25, speed: 2, fill: "contain", offsetX: -1, offsetY: 1,
                                          brightness: 0.5, contrast: 2, saturation: 0, preload: true, fps: 60,
                                          scale: 0.75, metalFX: true, msaa: 4)
    let args = WallpaperScene.arguments(settings)
    precondition(args == ["--external-spectrum", "--fps", "60", "--fill", "contain",
                           "--position-x", "0.0", "--position-y", "1.0", "--brightness", "0.5",
                           "--contrast", "2.0", "--saturation", "0.0", "--render-scale", "0.75",
                           "--msaa", "4", "--metalfx", "--load-from-memory"])
    precondition(WallpaperScene.shortcutURL("javascript:alert(1)") == nil)
    precondition(WallpaperScene.shortcutURL("https://example.org")?.host == "example.org")
    let preload = helper(#"""
        test "$0" = '--user-properties' && test -f "$1" || exit 31
        test "$(/usr/bin/plutil -extract tint.type raw -o - "$1")" = color || exit 32
        test "$(/usr/bin/plutil -extract image.type raw -o - "$1")" = scenetexture || exit 33
        test "$(/usr/bin/plutil -extract link.type raw -o - "$1")" = usershortcut || exit 34
        test "$(/usr/bin/plutil -extract amount raw -o - "$1")" = 5 || exit 35
        echo '{"event":"audio-demand","needed":true}'
        echo '{"event":"first-frame-presented"}'
        read -r cmd && test "$cmd" = '{"cmd":"volume","value":0.25}' || exit 36
        read -r cmd && test "$cmd" = '{"cmd":"speed","value":2}' || exit 37
        read -r cmd && test "$cmd" = '{"cmd":"activate"}' || exit 38
        echo '{"event":"activated"}'
        read -r cmd && test "$cmd" = '{"cmd":"setProperty","key":"image","type":"scenetexture","value":"new"}' || exit 39
        read -r cmd && test "$cmd" = '{"cmd":"volume","value":1}' || exit 40
        read -r cmd && test "$cmd" = '{"cmd":"speed","value":1}' || exit 41
        read -r cmd && test "$cmd" = '{"cmd":"fps","value":30}' || exit 42
        read -r cmd && test "$cmd" = '{"cmd":"fillmode","value":"cover"}' || exit 43
        read -r cmd && test "$cmd" = '{"cmd":"position","x":0.5,"y":0.5}' || exit 44
        read -r cmd && test "$cmd" = '{"cmd":"colorAdjustment","value":{"brightness":1,"contrast":1,"saturation":1}}' || exit 45
        read -r cmd && test "$cmd" = '{"cmd":"resetScriptStorage"}' || exit 46
        read -r cmd && token="$(printf %s "$cmd" | /usr/bin/plutil -extract token raw -o - -)" || exit 47
        echo '{"event":"script-storage","token":"unrelated","values":{}}'
        printf '{"event":"script-storage","token":"%s","values":{"score":"42"}}\n' "$token"
        read -r cmd && token="$(printf %s "$cmd" | /usr/bin/plutil -extract token raw -o - -)" || exit 48
        path="$(printf %s "$cmd" | /usr/bin/plutil -extract path raw -o - -)" || exit 49
        printf %s iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII= | /usr/bin/base64 -D >"$path"
        printf '{"event":"snapshot-done","token":"%s","ok":true}\n' "$token"
        read -r cmd && test "$cmd" = '{"cmd":"pause"}' || exit 50
        exit 0
        """#)
    let loaded = try await WallpaperScene.launch(preload, timeout: .seconds(5),
        properties: ["tint": .string("1 0 0"), "image": .string("old"), "link": .string(""), "amount": .number(5)],
        colorKeys: ["tint"], textureKeys: ["image"], shortcutKeys: ["link"], preloadProperties: true, options: settings) {}
    precondition(!FileManager.default.fileExists(atPath: preload.arguments!.last!))
    loaded.setProperties(["image": .string("new")])
    loaded.apply(.defaults(.scene), spectrum: false)
    loaded.apply(.defaults(.scene), spectrum: false)
    loaded.resetScriptStorage()
    let storage = try await loaded.exportScriptStorage()
    precondition(storage == ["score": "42"])
    let snapshot = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).heic")
    defer { try? FileManager.default.removeItem(at: snapshot) }
    try await loaded.snapshot(to: snapshot)
    precondition(FileManager.default.fileExists(atPath: snapshot.path))
    do {
        try await loaded.snapshot(to: snapshot)
        preconditionFailure("A snapshot must not replace an existing file")
    } catch is LumenError {}
    loaded.setPaused(true)
    loaded.apply(settings, spectrum: true)
    try await waitUntil { !preload.isRunning }
    precondition(preload.terminationStatus == 0)
    loaded.stop()

    let session = NowPlayingSession.decode(Data(#"""
        {"payload":{"bundleIdentifier":"app","playing":true,"title":"test","artist":"artist","album":"album",
        "elapsedTimeMicros":1000000,"timestampEpochMicros":1000000,"durationMicros":5000000,"playbackRate":1.5}}
        """#.utf8), stream: true)
    let meta = WallpaperSceneMedia.metadata(session, now: Date(timeIntervalSince1970: 3))
    precondition(meta["position"] as? Double == 4 && meta["duration"] as? Double == 5)
    precondition(meta["state"] as? Int == 1 && meta["artist"] as? String == "artist" && meta["album"] as? String == "album")
    precondition(WallpaperSceneMedia.metadata(nil)["state"] as? Int == 0)
    var delivery = WallpaperSceneMedia.Delivery()
    var covered = meta
    covered["artURL"] = "a"
    covered["thumbnail"] = "cover"
    precondition(delivery.payload(covered)["thumbnail"] as? String == "cover")
    covered["position"] = 5.0
    precondition(Set(delivery.payload(covered).keys) == ["position", "duration"])
    covered["state"] = 2
    let paused = delivery.payload(covered)
    precondition(paused["thumbnail"] == nil && paused["state"] as? Int == 2)
    var newDisplay = WallpaperSceneMedia.Delivery()
    covered["previousArtURL"] = "not-shared"
    let first = newDisplay.payload(covered)
    precondition(first["thumbnail"] as? String == "cover" && first["previousArtURL"] as? String == "")
    covered["previousArtURL"] = "a"
    covered["artURL"] = "b"
    precondition(newDisplay.payload(covered)["previousArtURL"] as? String == "a")
    precondition(delivery.payload(["state": 0, "artURL": "", "thumbnail": ""])["thumbnail"] as? String == "")

    var frames = WallpaperScene.SpectrumFrames()
    let silentBands = [Float](repeating: 0, count: 128)
    let loudBands = [Float](repeating: 0.1234567, count: 128)
    let t = ContinuousClock.now
    precondition(frames.packet(silentBands, interval: 45, now: t) != nil)
    precondition(frames.packet(silentBands, interval: 45, now: t + .seconds(2)) == nil)
    let quantized = frames.packet(loudBands, interval: 45, now: t + .seconds(3))!
    precondition(quantized[0] == 0.1235 && frames.needsClear)
    let packet = (0..<128).map { Double($0 * 71) / 10000 }
    let bytes = try JSONEncoder().encode(WallpaperScene.SpectrumPacket(data: packet))
    let payload = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
    precondition(bytes.count < 1024 && payload?["cmd"] as? String == "audioSpectrum")
    precondition(payload?["data"] as? [Double] == packet)
    precondition(frames.packet(loudBands, interval: 45, now: t + .milliseconds(3100)) == nil)
    precondition(frames.packet(loudBands, interval: 45, now: t + .milliseconds(3170)) != nil)
    precondition(frames.packet(silentBands, interval: 45, now: t + .milliseconds(3171)) != nil && !frames.needsClear)
    precondition(frames.packet(loudBands, interval: 100, now: t + .milliseconds(3172)) != nil && frames.needsClear)
    precondition(frames.packet(silentBands, interval: 100, now: t + .milliseconds(3173)) != nil)

    let stopped = helper(handshake + "read -r cmd")
    let other = try await WallpaperScene.launch(stopped, timeout: .seconds(3)) { failures += 1 }
    other.stop()
    other.stop()
    try await waitUntil { !stopped.isRunning }

    let silent = helper("read -r cmd")
    let task = Task { try await WallpaperScene.launch(silent) { failures += 1 } }
    try await waitUntil { silent.isRunning }
    task.cancel()
    do {
        _ = try await task.value
        preconditionFailure("Silent scene survived cancellation")
    } catch is CancellationError {}
    try await waitUntil { !silent.isRunning }

    let stalled = helper("echo '{\"event\":\"scene-ready\"}'; read -r cmd")
    do {
        _ = try await WallpaperScene.launch(stalled, timeout: .milliseconds(100)) { failures += 1 }
        preconditionFailure("A loaded scene is not yet visible")
    } catch let error as LumenError { precondition(error.message.contains("超时")) }
    try await waitUntil { !stalled.isRunning }
    let stubborn = helper("trap '' TERM\n" + handshake + "exec /bin/sleep 5")
    let final = try await WallpaperScene.launch(stubborn, timeout: .seconds(3)) { failures += 1 }
    final.stop()
    WallpaperScene.terminateAll()
    let deadline = ContinuousClock.now + .milliseconds(400)
    while stubborn.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!stubborn.isRunning)
    precondition(stubborn.terminationReason == .uncaughtSignal && stubborn.terminationStatus == SIGKILL)
    precondition(failures == 1)
}
