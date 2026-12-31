import AppKit
import AVFoundation
import Metal

@MainActor func testWallpapers(_ base: URL) async throws {
    let audio = WallpaperAudio()
    var delays = [Duration]()
    let recovered = await audio.beginCapture(while: { true }, open: {
        if delays.count < 6 { throw LumenError("模拟音频采集启动失败") }
    }, sleep: {
        precondition(audio.unavailable)
        delays.append($0)
    })
    precondition(recovered && !audio.unavailable)
    precondition(delays == [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30)])
    var listening = true
    let abandoned = await audio.beginCapture(while: { listening }, open: {
        precondition(listening)
        throw LumenError("模拟音频采集启动失败")
    }, sleep: { _ in listening = false })
    precondition(!abandoned)

    for (now, next) in [(0.0, 60.0), (59.999, 60.0), (60.0, 120.0), (3661.0, 3720.0)] {
        precondition(AuroraView.nextMinute(after: Date(timeIntervalSince1970: now)).timeIntervalSince1970 == next)
    }
    for (screen, target) in [(0, 60), (48, 48), (60, 60), (90, 90), (120, 120), (144, 120)] {
        let range = AuroraView.frameRateRange(for: screen)
        precondition(range.minimum == Float(min(60, target)))
        precondition(range.maximum == Float(target) && range.preferred == Float(target))
    }
    for (screen, limit, expected) in [(120, 30, 30), (120, 90, 90), (60, 90, 60), (0, 30, 30)] {
        let range = AuroraView.frameRateRange(for: screen, limit: limit)
        precondition(range.maximum == Float(expected) && range.minimum == Float(min(60, expected)))
    }
    for screen in [60, 120] {
        for limit in WallpaperPlan.frameRateLimits {
            let rate = AuroraView.frameRateRange(for: screen, limit: limit)
            for (allowed, interactive) in [(false, false), (true, false), (true, true)] {
                var pacing = AuroraFramePacing(rate: rate, canGroup: allowed, interactive: interactive)
                let paired = allowed && min(screen, limit) <= 60
                precondition(pacing.drawableCount == (paired ? 3 : 2))
                let counts = (0..<(screen * 10)).map {
                    pacing.frameCount(at: 100 + Double($0) / Double(screen), screenFPS: Float(screen))
                }
                precondition(counts.reduce(0, +) == min(screen, limit) * 10)
                precondition(counts.max() == (paired && !interactive ? 2 : 1))
                precondition(pacing.frameCount(at: 500, screenFPS: Float(screen)) > 0)
                if pacing.callbacks.maximum < Float(screen) {
                    precondition(pacing.frameCount(at: 500.001, screenFPS: Float(screen)) == 0)
                }
            }
        }
    }
    precondition(AuroraView.canvasSize(CGSize(width: 1800, height: 1169), scale: 2) == CGSize(width: 1920, height: 1247))
    precondition(AuroraView.canvasSize(CGSize(width: 1024, height: 768), scale: 1) == CGSize(width: 1024, height: 768))
    precondition(AuroraView.canvasSize(CGSize(width: 2160, height: 3840), scale: 1) == CGSize(width: 1080, height: 1920))
    if let screen = NSScreen.screens.first, MTLCreateSystemDefaultDevice() != nil {
        let cancelled = Task { @MainActor in try await AuroraRenderer() }
        cancelled.cancel()
        do { _ = try await cancelled.value; preconditionFailure("Cancelled renderer") } catch is CancellationError {}
        async let concurrent = AuroraRenderer()
        guard let renderer = try await AuroraRenderer(), let other = try await concurrent else {
            preconditionFailure("Missing Metal renderer")
        }
        precondition(renderer.device.registryID == other.device.registryID)
        let view = AuroraView(screen: screen, renderer: renderer)
        view.audio(Array(repeating: 1, count: 64) + Array(repeating: 0, count: 64))
        view.audio([0])
        precondition(view.hasSignal && view.bands.count == 64 && view.bands.allSatisfy { $0 == 0.5 })
        view.audio(Array(repeating: 0, count: 128))
        precondition(!view.hasSignal)
        let mono = (0..<64).map { Float($0)/64 }
        view.audio(mono)
        precondition(view.hasSignal && view.bands == mono)
        view.clearAudio()
        precondition(view.bands.allSatisfy { $0 == 0 })
        let preview = AuroraView(screen: screen, renderer: renderer, previewSize: CGSize(width: 160, height: 90))
        precondition((preview.layer as? CAMetalLayer)?.maximumDrawableCount == 2)
        view.setFrameRateLimit(60)
        let count = [60, 120].contains(screen.maximumFramesPerSecond) ? 3 : 2
        precondition((view.layer as? CAMetalLayer)?.maximumDrawableCount == count)
        let ready = await view.prepare()
        precondition(ready)
        view.setPaused(false)
        let oldCaption = view.layer?.sublayers?.first?.contents as AnyObject?
        view.weather = "晴 20°"
        precondition(oldCaption != nil && (view.layer?.sublayers?.first?.contents as AnyObject?) !== oldCaption)
        view.setFrameRateLimit(30)
        view.point(at: SIMD2(0.1, 0.9))
        view.flash()
        view.setFrameRateLimit(120)
        view.setPaused(true)
        view.setPaused(true)

        // Multi-display shared Aurora renders once on leader and mirrors to compatible followers.
        let leader = AuroraView(screen: screen, renderer: renderer, syncAcrossDisplays: true)
        let follower = AuroraView(screen: screen, renderer: renderer, syncAcrossDisplays: true)
        leader.setFrameRateLimit(60)
        follower.setFrameRateLimit(60)
        let leaderReady = await leader.prepare()
        let followerReady = await follower.prepare()
        precondition(leaderReady && followerReady)
        leader.setPaused(false)
        follower.setPaused(false)
        if !leader.reducedMotion {
            precondition((leader.isMirrorFollower != follower.isMirrorFollower) &&
                         (leader.hasActivePlayback != follower.hasActivePlayback))
            try? await Task.sleep(for: .milliseconds(120))
            let primary = leader.isMirrorFollower ? follower : leader
            let secondary = leader.isMirrorFollower ? leader : follower
            primary.setPaused(true)
            precondition(!secondary.isMirrorFollower && secondary.hasActivePlayback)
            try? await Task.sleep(for: .milliseconds(80))
            secondary.setPaused(true)
        } else {
            leader.setPaused(true)
            follower.setPaused(true)
        }
    }
    let store = try Store(directory: base)
    let initial = try JSONDecoder().decode(WallpaperSettings.self, from: Data(store.get("wallpapers").utf8))
    precondition(initial.displays.isEmpty && initial.library == [.aurora] && initial.trusted.isEmpty)
    precondition(initial.defaults.frameRateLimit == 120 && WallpaperPlan.frameRateLimits == [30, 60, 90, 120])
    let legacy = #"{"current":"aurora","rotation":["aurora"],"minutes":5,"paused":true,"smartPause":false,"spectrum":true}"#
    let oldPlan = try JSONDecoder().decode(WallpaperPlan.self, from: Data(legacy.utf8))
    precondition(oldPlan == WallpaperPlan(current: "aurora", rotation: ["aurora"], minutes: 5,
                                        paused: true, smartPause: false, spectrum: true))
    for limit in [0, 30, 60, 90, 120, 240] {
        var plan = oldPlan
        plan.frameRateLimit = limit
        let decoded = try JSONDecoder().decode(WallpaperPlan.self, from: JSONEncoder().encode(plan))
        precondition(decoded.frameRateLimit == (WallpaperPlan.frameRateLimits.contains(limit) ? limit : 120))
    }
    let fm = FileManager.default
    let library = base.appending(path: "431960", directoryHint: .isDirectory)
    let project = library.appending(path: "12345", directoryHint: .isDirectory)
    try fm.createDirectory(at: project, withIntermediateDirectories: true)
    let manifest = project.appending(path: "project.json")
    let video = library.appending(path: "循环.MOV")
    let scene = project.appending(path: "scene.pkg")
    try await makeWallpaperMovie(at: video)
    try Data("PKGV0001".utf8).write(to: scene)
    let metadata = #"""
    {"title":"月光","type":"scene","file":"scene.json","general":{
      "localization":{"zh-chs":{"user_wind":"海风","user_off":"关闭"}},
      "properties":{
        "wind":{"type":"slider","order":2,"text":"user_wind","value":84,"min":0,"max":135,"step":1},
        "clock":{"type":"bool","order":1,"value":false},
        "color":{"type":"color","order":3,"value":"1 0.5 0","condition":"clock"},
        "music":{"type":"combo","order":4,"options":[{"value":"off","label":"user_off"},{"value":"on","label":"开"}],"value":"on"},
        "note":{"type":"textinput","order":5,"condition":"clock.value && music.value != 'off'","value":"月光"},
        "invalid":{"type":"slider","min":12,"max":2,"value":3},
        "path":{"type":"file","value":"../untrusted"}
      }}}
    """#
    try Data(metadata.utf8).write(to: manifest)
    let scanned = try await WallpaperItem.scan([library])
    let item = try WallpaperItem.read(manifest)
    let fields = WallpaperProperty.load(for: item)
    precondition(fields.map(\.id) == ["clock", "wind", "color", "music", "note"])
    precondition(fields[1].title == "海风" && fields[3].options[0].title == "关闭")
    precondition(fields[1].accepts(.number(135)) && !fields[1].accepts(.number(136)))
    precondition(!fields[2].visible(in: ["clock": .bool(false)]) && !fields[2].accepts(.string("1 0 NaN")))
    precondition(!fields[4].visible(in: ["clock": .bool(true), "music": .string("off")]))
    precondition(fields[4].visible(in: ["clock": .bool(true), "music": .string("on")]))
    for (condition, expected) in [("mode.value == 1 ", false), ("clock.value  \t\n", false), (" (clock == true) \r\n", false),
                                  ("clock &&", true), ("clock ???", true), ("clock || missing", true)] {
        let field = WallpaperProperty(id: "test", title: "", kind: .bool, initial: .bool(true), order: 0, condition: condition)
        precondition(field.visible(in: ["clock": .bool(false), "mode": .number(0)]) == expected)
    }
    precondition(scanned.items.count == 2 && scanned.items.contains(item) && scanned.skipped == 0)
    precondition(item.file?.lastPathComponent == "scene.pkg" && item.needsTrust && item.title == "月光")
    let movie = try WallpaperItem.read(video)
    precondition(movie.kind == .video && !movie.needsTrust)

    try fm.createSymbolicLink(at: project.appending(path: "link.mov"), withDestinationURL: video)
    for bad in [#"{"type":"video","file":"../循环.MOV"}"#, #"{"type":"video","file":"link.mov"}"#,
                #"{"type":"scene","file":"/outside.json"}"#, #"{"type":"web","file":"scene.pkg"}"#] {
        try Data(bad.utf8).write(to: manifest)
        precondition((try? WallpaperItem.read(project)) == nil)
    }
    try Data(metadata.utf8).write(to: manifest)
    var saved = initial
    saved.add(scanned.items + [movie])
    saved.trusted.insert(item.id)
    saved.displays["left"] = WallpaperPlan(current: item.id, rotation: [item.id, movie.id], minutes: 5, frameRateLimit: 60)
    saved.displays["right"] = WallpaperPlan(current: movie.id, paused: true)
    saved.displays["left"]?.properties[item.id] = ["wind": .number(112), "music": .string("off"), "clock": .bool(true)]
    saved.displays["left"]?.audibleScenes.insert(item.id)
    precondition(saved.displays["left"]?.next == movie.id && saved.library.count == 3)
    var linked = saved
    precondition(!linked.sharesDisplays)
    linked[display: "left"].rendering[item.id] = .init(scale: 0.75, msaa: 4)
    linked.shareDisplays(true, from: "left")
    precondition(linked[display: "right"].current == item.id && linked[display: "right"].next == movie.id)
    precondition(linked[display: "right"].options(item.id, .scene).scale == 1)
    linked[display: "right"].rendering[item.id]?.scale = 0.5
    linked[display: "right"].rendering[item.id]?.fps = 120
    linked[display: "right"].properties[item.id]?["wind"] = .number(118)
    linked[display: "right"].paused = true
    let shared = try JSONDecoder().decode(WallpaperSettings.self, from: Data(linked.encoded.utf8))
    precondition(shared[display: "left"].options(item.id, .scene).scale == 0.75)
    precondition(shared[display: "left"].properties[item.id]?["wind"] == .number(118))
    precondition(shared[display: "left"].paused && shared[display: "left"].options(item.id, .scene).fps == 120)
    precondition(shared[display: "new"].options(item.id, .scene) == .init(fps: 120, msaa: 4))
    precondition(shared[display: "new"].audibleScenes == [item.id])
    linked.remove(item.id)
    precondition(linked[display: "right"].current == nil && linked[display: "left"].properties.isEmpty)
    linked = shared
    linked.shareDisplays(false, from: "right")
    precondition(linked[display: "right"].current == movie.id && linked[display: "right"].options(item.id, .scene).scale == 0.5)
    precondition(linked[display: "left"].current == item.id && !linked[display: "left"].paused)
    precondition(linked[display: "left"].properties == saved.displays["left"]?.properties)
    var queue = WallpaperPlan(current: "B", rotation: ["A", "B", "C", "D"])
    precondition(queue.next(excluding: ["B", "C", "D"]) == "A")
    queue.rotation.removeFirst()
    precondition(queue.next(excluding: ["B"]) == "C" && queue.next(excluding: ["B", "C", "D"]) == nil)
    try store.set("wallpapers", saved.encoded)
    let reopened = try Store(directory: base)
    let model = Wallpapers(store: reopened, widgets: try Widgets(store: reopened))
    precondition(model.settings == saved)
    let leftPlan = model.settings.displays["left"]!
    precondition(leftPlan.overrides(for: item.id, fields: fields) == leftPlan.properties[item.id])
    precondition(model.settings.displays["right"]!.overrides(for: item.id, fields: fields).isEmpty)
    var mismatched = leftPlan
    mismatched.properties[item.id] = ["wind": .number(-1), "clock": .bool(false), "music": .string("removed")]
    precondition(mismatched.overrides(for: item.id, fields: fields).isEmpty)
    let windowRects = [0.0, 0, 100, 100, -10, 0, 80, 100, 60, 0, 30, 100]
    precondition(lumen_window_coverage(windowRects, UInt(windowRects.count)) == 0.9)
    let bounds = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
    precondition(Wallpapers.acceptsWindow(layer: 0, owner: 45, front: 12))
    precondition(Wallpapers.acceptsWindow(layer: 7, owner: 12, front: 12))
    precondition(!Wallpapers.acceptsWindow(layer: 7, owner: 45, front: 12))
    precondition(!Wallpapers.acceptsWindow(layer: 23, owner: 45, front: nil))
    let left = CGRect(x: -1920, y: 0, width: 960, height: 1080)
    let windows = Array(repeating: (bounds: left, layer: 0), count: 1024)
    precondition(!Wallpapers.covered(bounds, by: windows + [(bounds.offsetBy(dx: 1920, dy: 0), 0)]))
    precondition(Wallpapers.covered(bounds, by: windows + [(left.offsetBy(dx: 960, dy: 0), 0)]))
    precondition(Wallpapers.covered(bounds, by: [(bounds, 1)]))
    precondition(!Wallpapers.covered(bounds, by: [(left, 1), (left.offsetBy(dx: 960, dy: 0), 1)]))
    let instant = ContinuousClock.now, later = instant + .seconds(3600)
    precondition(Wallpapers.nextWake(poll: false, deadline: nil, now: instant) == nil)
    precondition(Wallpapers.nextWake(poll: false, deadline: nil, now: instant, smartPause: true) == instant + .seconds(10))
    precondition(Wallpapers.nextWake(poll: false, deadline: instant + .seconds(4), now: instant, smartPause: true) == instant + .seconds(4))
    precondition(Wallpapers.nextWake(poll: false, deadline: later, now: instant) == later)
    precondition(Wallpapers.nextWake(poll: true, deadline: later, now: instant) == instant + .seconds(2))
    precondition(Wallpapers.nextWake(poll: true, deadline: later, now: instant, idleChecks: 2) == instant + .seconds(2))
    precondition(Wallpapers.nextWake(poll: true, deadline: later, now: instant, idleChecks: 3) == instant + .seconds(4))
    precondition(Wallpapers.nextWake(poll: true, deadline: later, now: instant, idleChecks: 5) == instant + .seconds(4))
    precondition(Wallpapers.nextWake(poll: true, deadline: later, now: instant, idleChecks: 6) == instant + .seconds(8))
    precondition(Wallpapers.nextWake(poll: true, deadline: instant + .seconds(1), now: instant) == instant + .seconds(1))
    precondition(Wallpapers.nextWake(poll: false, deadline: nil, now: instant, smartPause: true,
                                     retry: .milliseconds(80)) == instant + .milliseconds(80))
    precondition(Wallpapers.nextWake(poll: true, deadline: instant + .milliseconds(40), now: instant,
                                     idleChecks: 6, retry: .milliseconds(80)) == instant + .milliseconds(40))
    var gesture = Wallpapers.WindowGesture(drags: 100)
    precondition(!gesture.released(drags: 100, clicks: 1))
    precondition(gesture.released(drags: 124, clicks: 1))
    precondition(!gesture.released(drags: 124, clicks: 1))
    precondition(gesture.released(drags: 124, clicks: 2))
    precondition(gesture.released(drags: 0, clicks: 1))
    let steady: [CGDirectDisplayID: Double] = [1: 1.0]
    precondition(Wallpapers.resumeDelay(coverage: [:], attempt: 0) == nil)
    precondition(Wallpapers.resumeDelay(coverage: [1: 0.89], attempt: 0) == nil)
    precondition(Wallpapers.resumeDelay(coverage: [1: 0, 2: 0.9], attempt: 0) == .milliseconds(80))
    precondition((0...5).compactMap { Wallpapers.resumeDelay(coverage: steady, attempt: $0) }
                 == [.milliseconds(80), .milliseconds(120), .milliseconds(200), .milliseconds(400)])
    precondition(Wallpapers.nextIdleChecks(previous: nil, current: steady, idleChecks: 6) == 0)
    precondition(Wallpapers.nextIdleChecks(previous: steady, current: steady, idleChecks: 6) == 6)
    precondition(Wallpapers.nextIdleChecks(previous: steady, current: [1: 0.4], idleChecks: 6) == 0)
    saved.remove(item.id)
    precondition(saved.displays["left"]?.current == nil && saved.displays["left"]?.next == nil)
    precondition(saved.displays["left"]?.properties.isEmpty == true && saved.displays["left"]?.audibleScenes.isEmpty == true)
    precondition(saved.displays["right"]?.paused == true && saved.trusted.isEmpty)
    precondition(fm.fileExists(atPath: scene.path))
    saved.displays.removeAll()
    let alternate = base.appending(path: "alternate.mov")
    try fm.copyItem(at: video, to: alternate)
    let otherMovie = try WallpaperItem.read(alternate)
    try fm.removeItem(at: alternate)
    let page = base.appending(path: "paused.html")
    try Data("<html><body></body></html>".utf8).write(to: page)
    let web = try WallpaperItem.read(page)
    saved.add([otherMovie, web])
    try store.set("wallpapers", saved.encoded)
    let active = Wallpapers(store: store, widgets: try Widgets(store: store))
    active.setActive(true)
    defer { active.setActive(false) }
    if let screen = active.displays.first {
        active.shareDisplays(true, from: screen)
        active.edit(screen) { $0.frameRateLimit = 60; $0.spectrum = true }
        let sharedState = Wallpapers(store: store, widgets: try Widgets(store: store))
        precondition(sharedState.settings.sharesDisplays && sharedState.settings[display: "new"].spectrum)
        precondition(active.displays.allSatisfy { active.plan($0).frameRateLimit == 60 })
        if let peer = active.displays.dropFirst().first {
            active.edit(peer) { $0.select(movie.id); $0.paused = true }
            precondition(active.displays.allSatisfy { $0.loading && active.plan($0).current == movie.id })
            active.edit(screen) { $0.select(nil) }
            precondition(active.displays.allSatisfy { !$0.loading && active.plan($0).current == nil })
        }
        active.shareDisplays(false, from: screen)
        precondition(active.displays.allSatisfy { active.plan($0) == initial.defaults })
        active.edit(screen) { $0.frameRateLimit = 90 }
        let beforeDrag = try store.get("wallpaper_playback")
        for step in 1...10 {
            active.edit(screen, continuous: true) { $0.rendering[movie.id, default: .init()].brightness = Double(step) / 10 }
        }
        let duringDrag = try store.get("wallpaper_playback")
        precondition(beforeDrag == duringDrag && active.plan(screen).rendering[movie.id]?.brightness == 1)
        try await Task.sleep(for: .milliseconds(400))
        let committed = try store.get("wallpaper_playback")
        precondition(committed != duringDrag)
        active.edit(screen, continuous: true) { $0.rendering[movie.id]?.brightness = 0.5 }
        active.leave()
        let afterDrag = Wallpapers(store: store, widgets: try Widgets(store: store))
        precondition(afterDrag.plan(screen).rendering[movie.id]?.brightness == 0.5)
        let warm = PausedWallpaper()
        screen.player = warm
        active.setActive(false, keepPlayers: true)
        active.refreshDisplays()
        precondition(warm.paused && !warm.stopped)
        active.setActive(true)
        precondition(!warm.paused && !warm.stopped)
        active.setActive(false, keepPlayers: true)
        screen.frame.size.width += 1
        active.refreshDisplays()
        precondition(warm.paused && !warm.stopped)
        active.setActive(true)
        precondition(warm.paused && warm.stopped && active.displays.first !== screen)
        let second = PausedWallpaper()
        active.displays.first!.player = second
        active.setActive(false, keepPlayers: true)
        active.setActive(false)
        precondition(second.stopped && active.displays.isEmpty)
        active.setActive(true)
        let screen = active.displays.first!
        active.edit(screen) { $0.smartPause = false; $0.select(movie.id) }
        active.edit(screen) { $0.select(nil) }
        await Task.yield()
        precondition(!screen.loading && screen.player == nil && active.plan(screen).current == nil)
        active.setActive(false)
        precondition(active.displays.isEmpty)
        active.setActive(true)
        precondition(active.displays.allSatisfy { $0.player == nil && !$0.loading })
        let restored = active.displays.first!
        let now = ContinuousClock.now
        restored.deadline = now + .seconds(17)
        restored.pauseCountdown(at: now)
        precondition(restored.remaining == .seconds(17) && restored.deadline == nil)
        let beforeFavorite = try store.get("wallpapers")
        active.toggleFavorite(movie)
        let row = try store.get("wallpapers")
        precondition(row == beforeFavorite)
        let ui = Wallpapers(store: store, widgets: try Widgets(store: store))
        precondition(ui.playback.favorites == [movie.id])
        precondition(ui.plan(restored).frameRateLimit == 90 && ui.settings.defaults.frameRateLimit == 120)
        let peer = try await WallpaperVideo.prepare(file: movie.file!, screen: restored.screen, initiallyPaused: true) {}
        defer { peer.stop() }
        active.edit(restored) { $0.select(movie.id); $0.paused = true; $0.rendering[movie.id] = nil }
        await restored.pending?.value
        guard let shared = restored.player as? WallpaperVideo else { preconditionFailure("Missing shared video") }
        precondition(shared.layer.player != nil && shared.layer.player === peer.layer.player)
        active.setActive(false, keepPlayers: true)
        active.setActive(true)
        precondition(restored.player === shared && shared.layer.player?.rate == 0 && active.plan(restored).paused)
        if #available(macOS 26, *) { shared.layer.preferredDynamicRange = .constrainedHigh }
        else { shared.layer.wantsExtendedDynamicRangeContent = true }
        active.refreshDisplays()
        precondition(restored.player === shared && shared.layer.player === peer.layer.player)
        if #available(macOS 26, *) { precondition(shared.layer.preferredDynamicRange == .standard) }
        else { precondition(!shared.layer.wantsExtendedDynamicRangeContent) }
        @MainActor func dragSpeed() async {
            let generation = restored.generation
            for step in 1...20 {
                active.edit(restored, continuous: true) { $0.rendering[movie.id, default: .init()].speed = 1 + Double(step) / 20 }
            }
            precondition(restored.generation == generation && restored.pending != nil)
            while let task = restored.pending { await task.value }
        }
        let hidden = video.appendingPathExtension("hidden")
        try fm.moveItem(at: video, to: hidden)
        // While a replacement is loading, playback controls still apply to the visible player.
        active.edit(restored) { $0.rendering[movie.id, default: .init()].preload = true }
        let loading = restored.generation
        precondition(restored.loading && restored.pending != nil && shared.layer.player?.rate == 0)
        active.edit(restored) { $0.paused = false }
        precondition(restored.generation == loading && shared.layer.player?.rate == 1)
        active.edit(restored) { $0.paused = true }
        precondition(restored.generation == loading && shared.layer.player?.rate == 0)
        await restored.pending?.value
        precondition(restored.error != nil && restored.player === shared && active.plan(restored).rendering[movie.id] == nil)
        await dragSpeed()
        precondition(restored.error != nil && restored.player === shared && active.plan(restored).rendering[movie.id] == nil)
        try fm.moveItem(at: hidden, to: video)
        await dragSpeed()
        guard let split = restored.player as? WallpaperVideo else { preconditionFailure("Missing split video") }
        precondition(restored.error == nil && split.layer.player !== peer.layer.player && active.plan(restored).rendering[movie.id]?.speed == 2)
        precondition(!split.requiresRestart(.init()) && split.requiresRestart(.init(), joining: peer))
        let duplicate = try await WallpaperVideo.prepare(file: movie.file!, screen: restored.screen, initiallyPaused: true,
                                                         options: .init(speed: 2)) {}
        precondition(duplicate.layer.player === split.layer.player)
        active.edit(restored, continuous: true) { $0.rendering[movie.id]?.speed = 1.5 }
        duplicate.stop()
        await restored.pending?.value
        split.setPaused(false)
        precondition(restored.player === split && split.layer.player?.rate == 1.5)
        active.edit(restored) { $0.paused = false }
        active.edit(restored) { $0.select(otherMovie.id) }
        await restored.pending?.value
        precondition(restored.player === split && active.plan(restored).current == movie.id)
        let failedItem = split.layer.player!.currentItem!
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: failedItem)
        precondition(restored.retry != nil && restored.player == nil)
        await restored.retry?.value
        await restored.pending?.value
        precondition(restored.retry == nil && restored.playing == movie.id && restored.error == nil)
        active.edit(restored, automatic: true) { $0.select(otherMovie.id) }
        await restored.pending?.value
        precondition(restored.retry != nil && restored.playing == movie.id)
        active.edit(restored) { $0.paused = true }
        try fm.copyItem(at: video, to: alternate)
        active.edit(restored) { $0.paused = false }
        await restored.pending?.value
        precondition(restored.playing == otherMovie.id && restored.retry == nil)
        active.edit(restored) { $0.select(movie.id) }
        active.remove(otherMovie)
        precondition(restored.player == nil && restored.loading)
        await restored.pending?.value
        precondition(restored.playing == movie.id)
        active.edit(restored) { $0.select(nil) }
        try fm.removeItem(at: video)
        active.edit(restored) { plan in
            plan.rotation = [movie.id, "aurora"]
            plan.minutes = 5
            plan.select(movie.id)
        }
        await restored.pending?.value
        precondition(restored.error != nil && restored.retry != nil)
        let checked = Wallpapers(store: store, widgets: try Widgets(store: store))
        precondition(checked.plan(restored).current == movie.id && checked.plan(restored).minutes == 5)
        active.edit(restored) { $0.select(nil) }
        precondition(restored.retry == nil)
        active.remove(movie)
        let after = Wallpapers(store: store, widgets: try Widgets(store: store))
        precondition(after.playback.favorites.isEmpty && !after.settings.library.contains(movie))
        active.edit(restored, trusting: web) {
            $0.select(web.id)
            $0.paused = true
            $0.rendering[web.id, default: .defaults(.web)].media = true
        }
        await restored.pending?.value
        precondition(restored.player is WallpaperWeb)
        try fm.removeItem(at: page)
        active.edit(restored) { $0.rendering[web.id]?.overlays = [base.path] }
        precondition(restored.loading)
        active.edit(restored) { $0.rendering[web.id]?.media = false }
        await restored.pending?.value
        precondition(restored.error != nil && restored.playing == web.id)
        let rolledBack = Wallpapers(store: store, widgets: try Widgets(store: store))
        precondition(rolledBack.plan(restored).options(web.id, .web) == .defaults(.web))
        precondition(active.plan(restored) == rolledBack.plan(restored))
    }
}

@MainActor private final class PausedWallpaper: WallpaperPlayback {
    var paused = false
    var stopped = false
    func setPaused(_ value: Bool) { paused = value }
    func stop() { stopped = true }
}
