import AppKit
import Observation

@MainActor @Observable
final class WallpaperDisplay: Identifiable {
    nonisolated let id: String
    var screen: NSScreen
    var number: CGDirectDisplayID
    var frame: CGRect
    var scale: CGFloat
    var maximumFPS: Int
    var loading = false
    var covered = false
    var coverage = 0.0
    var error: String?
    var playing: String?
    var fields: [WallpaperProperty] = []
    @ObservationIgnored var player: (any WallpaperPlayback)?
    @ObservationIgnored var pending: Task<Void, Never>?
    @ObservationIgnored var deadline: ContinuousClock.Instant?
    @ObservationIgnored var generation = UUID()
    @ObservationIgnored var liveGeneration: UUID?
    @ObservationIgnored var started: ContinuousClock.Instant?
    @ObservationIgnored var retry: Task<Void, Never>?
    @ObservationIgnored var remaining: Duration?
    @ObservationIgnored var mutedBySharing = false

    func pauseCountdown(at now: ContinuousClock.Instant = .now) {
        if let deadline { remaining = max(.zero, now.duration(to: deadline)) }
        deadline = nil
    }

    func resetCountdown() {
        remaining = nil
        deadline = nil
    }

    func apply(_ plan: WallpaperPlan, sharesDisplays: Bool = false) {
        player?.setPaused(plan.paused || covered)
        guard let playing else { return }
        if let scene = player as? WallpaperScene {
            scene.setSoundEnabled(!mutedBySharing && plan.audibleScenes.contains(playing))
            scene.apply(plan.options(playing, .scene).adjusted(coverage), spectrum: plan.spectrum)
        } else if let video = player as? WallpaperVideo {
            video.apply(plan.options(playing, .video))
        } else if let web = player as? WallpaperWeb {
            web.setSpectrum(plan.spectrum)
            if playing == WallpaperItem.aurora.id {
                web.setSyncAcrossDisplays(sharesDisplays)
                web.setFrameRateLimit(plan.frameRateLimit)
            } else {
                var options = plan.options(playing, .web).adjusted(coverage)
                if mutedBySharing { options.volume = 0 }
                web.apply(options)
            }
        }
    }

    init?(_ screen: NSScreen) {
        guard let value = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        self.screen = screen
        frame = screen.frame
        scale = screen.backingScaleFactor
        maximumFPS = screen.maximumFramesPerSecond
        let number = value.uint32Value
        self.number = number
        if let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() {
            id = CFUUIDCreateString(nil, uuid) as String
        } else { id = "display-\(number)" }
    }

    func stopPlayer() {
        liveGeneration = nil
        started = nil
        player?.stop()
        player = nil
        playing = nil
        fields = []
    }

    func stop() {
        generation = UUID()
        pending?.cancel()
        pending = nil
        stopPlayer()
        error = nil
        loading = false
        covered = false
        coverage = 0
        retry?.cancel()
        retry = nil
        resetCountdown()
    }
}

@MainActor @Observable
final class Wallpapers {
    private enum Wake { case environment, timer }
    nonisolated private static let pauseCoverage = 0.9

    private let store: Store
    private let widgets: Widgets
    private var active = false
    private(set) var settings = WallpaperSettings()
    private(set) var playback = WallpaperPlaybackSettings()
    private(set) var displays: [WallpaperDisplay] = []
    var message: String?
    var importing = false
    @ObservationIgnored let output: WallpaperOutput
    @ObservationIgnored let steam: WallpaperSteam
    @ObservationIgnored private var scan: Task<Void, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var monitorWake: (id: UUID, signal: AsyncStream<Wake>.Continuation)?
    @ObservationIgnored private var event: Task<Void, Never>?
    @ObservationIgnored private var suspendedPressure: DispatchSourceMemoryPressure?
    @ObservationIgnored private var pendingSave: Task<Void, Never>?
    @ObservationIgnored private var queuedImports = [URL]()
    @ObservationIgnored private var countdowns = [String: Duration]()

    init(store: Store, widgets: Widgets) {
        self.store = store
        steam = WallpaperSteam(store: store)
        output = WallpaperOutput(store: store)
        self.widgets = widgets
        do {
            var value = try JSONDecoder().decode(WallpaperSettings.self, from: Data(store.get("wallpapers").utf8))
            playback = try JSONDecoder().decode(WallpaperPlaybackSettings.self, from: Data(store.get("wallpaper_playback").utf8))
            if let displays = playback.displays { value.displays = displays }
            guard Set(value.library.map(\.id)).count == value.library.count else { throw LumenError("壁纸记录重复。") }
            settings = value
        } catch { message = "无法读取壁纸配置，请重新导入壁纸。" }
    }

    func setActive(_ value: Bool, keepPlayers: Bool = false) {
        let resuming = suspendedPressure != nil
        suspendedPressure?.cancel()
        suspendedPressure = nil
        active = value
        if !value {
            event?.cancel()
            monitor?.cancel()
            monitorWake?.signal.finish()
            monitorWake = nil
            output.cancel()
            leave()
            if keepPlayers, !output.locked, !output.recovery, displays.contains(where: { $0.player != nil }),
               displays.allSatisfy({ $0.pending == nil && $0.retry == nil }) {
                for display in displays {
                    display.pauseCountdown()
                    display.player?.setPaused(true)
                    (display.player as? WallpaperScene)?.setSoundEnabled(false)
                }
                // Keep the paused scene across a long lock unless macOS needs the memory.
                let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
                pressure.setEventHandler { [weak self] in
                    guard let self, !active else { return }
                    setActive(false)
                }
                suspendedPressure = pressure
                pressure.activate()
                return
            }
        } else {
            output.session(locked: false)
        }
        refreshDisplays(resuming: value && resuming)
    }

    func terminate() {
        setActive(false)
        output.session(locked: false)
        WallpaperScene.terminateAll()
    }

    private func orderedForStart(_ list: [WallpaperDisplay]) -> [WallpaperDisplay] {
        guard settings.sharesDisplays, list.count > 1 else { return list }
        return list.sorted { lhs, rhs in
            let la = lhs.frame.width * lhs.scale * lhs.frame.height * lhs.scale
            let ra = rhs.frame.width * rhs.scale * rhs.frame.height * rhs.scale
            if la != ra { return la > ra }
            return lhs.maximumFPS > rhs.maximumFPS
        }
    }

    func refreshDisplays(resuming: Bool = false) {
        guard suspendedPressure == nil else { return }
        var old = displays
        var toStart = [WallpaperDisplay]()
        displays = active ? NSScreen.screens.compactMap { screen in
            guard let next = WallpaperDisplay(screen) else { return nil }
            if let index = old.firstIndex(where: { $0.id == next.id }) {
                let current = old.remove(at: index)
                let sameSurface = current.number == next.number && current.scale == next.scale &&
                    current.frame.size == next.frame.size && current.maximumFPS == next.maximumFPS
                if current.player is WallpaperScene {
                    // The host follows origin changes. Keep the old channel until a resized one is visible.
                    current.screen = screen
                    current.frame = next.frame
                    if !sameSurface {
                        current.number = next.number
                        current.scale = next.scale
                        current.maximumFPS = next.maximumFPS
                        toStart.append(current)
                    }
                    return current
                }
                if sameSurface {
                    current.screen = screen
                    if current.frame.origin == next.frame.origin {
                        // The screen's HDR capability can change without a geometry change.
                        (current.player as? WallpaperVideo)?.layout(on: screen)
                        return current
                    }
                    if !current.loading {
                        current.frame = next.frame
                        (current.player as? WallpaperVideo)?.move(to: screen)
                        (current.player as? WallpaperWeb)?.move(to: screen)
                        return current
                    }
                }
                suspend(current)
            }
            next.remaining = countdowns.removeValue(forKey: next.id)
            if plan(next).current != nil { toStart.append(next) }
            return next
        } : []
        for display in old { suspend(display) }
        for display in orderedForStart(toStart) { start(display) }
        WallpaperWeb.syncTiming()
        if resuming {
            var resumeStart = [WallpaperDisplay]()
            for display in displays where !display.loading {
                let p = plan(display)
                if display.player == nil, p.current != nil {
                    resumeStart.append(display)
                } else {
                    display.covered = p.smartPause && p.current != nil
                    display.apply(p, sharesDisplays: settings.sharesDisplays)
                }
            }
            for display in orderedForStart(resumeStart) { start(display) }
        }
        monitorPlayback()
    }

    private func suspend(_ display: WallpaperDisplay) {
        display.pauseCountdown()
        countdowns[display.id] = display.remaining
        display.stop()
    }

    func environmentChanged(mounted: Bool = false) {
        guard active else { return }
        if mounted {
            for display in displays where display.error != nil && display.player == nil && !display.loading {
                retry(display)
            }
        }
        guard monitor != nil, displays.contains(where: {
            let p = plan($0)
            return p.smartPause && !p.paused && p.current != nil
        }) else { return }
        event?.cancel()
        if displays.contains(where: { $0.covered && !plan($0).paused }) {
            wakeMonitor()
            return
        }
        event = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
            self?.wakeMonitor()
        }
    }

    private func wakeMonitor() {
        if let monitorWake { monitorWake.signal.yield(.environment) }
        else { monitorPlayback() }
    }

    func leave() {
        if pendingSave != nil { flushEdits() }
        WallpaperPreview.clearCache()
        queuedImports.removeAll()
        scan?.cancel()
        scan = nil
        importing = false
        steam.stop()
    }

    func plan(_ display: WallpaperDisplay) -> WallpaperPlan {
        settings[display: display.id]
    }

    func shareDisplays(_ enabled: Bool, from display: WallpaperDisplay) {
        guard active, displays.contains(where: { $0 === display }), settings.sharesDisplays != enabled else { return }
        let before = settings
        var next = before
        next.shareDisplays(enabled, from: display.id)
        guard save(next) else { return }
        countdowns.removeAll()
        let ordered = orderedForStart(displays)
        let source = enabled ? (ordered.first { $0.playing == next[display: $0.id].current && $0.player is WallpaperScene }?.player ?? display.player) : nil
        for target in ordered {
            target.resetCountdown()
            update(target, from: before[display: target.id], automatic: true, joining: source)
        }
        monitorPlayback()
    }

    @discardableResult
    private func save(_ next: WallpaperSettings, libraryChanged: Bool = false, activity: WallpaperPlaybackSettings? = nil) -> Bool {
        var state = activity ?? playback
        state.displays = next.displays
        if libraryChanged {
            let ids = Set(next.library.map(\.id))
            state.favorites.formIntersection(ids)
            state.recent.removeAll { !ids.contains($0) }
        }
        do {
            try store.saveWallpapers(state, library: libraryChanged ? next : nil)
            pendingSave?.cancel()
            pendingSave = nil
            playback = state
            settings = next
            message = nil
            return true
        } catch {
            message = "保存壁纸设置失败，已保留原配置。"
            return false
        }
    }

    private func flushEdits() {
        pendingSave?.cancel()
        pendingSave = nil
        if !save(settings) { message = "调整暂时生效，但未能保存到本机。" }
    }

    func toggleFavorite(_ item: WallpaperItem) {
        var state = playback
        if !state.favorites.insert(item.id).inserted { state.favorites.remove(item.id) }
        save(settings, activity: state)
    }

    private func remember(_ id: String) {
        guard playback.recent.first != id else { return }
        var state = playback
        state.recent.removeAll { $0 == id }
        state.recent.insert(id, at: 0)
        state.recent = Array(state.recent.prefix(50))
        save(settings, activity: state)
    }

    func importItems(_ urls: [URL]) {
        queuedImports.append(contentsOf: urls)
        guard !importing else { return }
        importing = true
        message = nil
        scan = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { importing = false; scan = nil } }
            while !queuedImports.isEmpty {
                let batch = queuedImports
                queuedImports.removeAll()
                do {
                    let result = try await WallpaperItem.scan(batch)
                    guard !Task.isCancelled else { return }
                    guard !result.items.isEmpty else { message = "未找到可导入的视频、网页或场景壁纸。"; continue }
                    var next = settings
                    next.add(result.items)
                    if next != settings && !saveLibrary(next) { continue }
                    if result.skipped > 0 { message = "已读取 \(result.items.count) 项，跳过 \(result.skipped) 个不支持的项目。" }
                } catch {
                    guard !Task.isCancelled else { return }
                    message = (error as? LumenError)?.message ?? "无法读取所选目录或文件，请检查访问权限。"
                }
            }
        }
    }

    func scanWorkshop() {
        let folders = ["Steam/steamapps/workshop/content/431960", "Mirage/Workshop/content/431960", "Lumen/Workshop/431960"]
            .map { URL.applicationSupportDirectory.appending(path: $0, directoryHint: .isDirectory) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !folders.isEmpty else { message = "没有找到已下载作品，可在创意工坊下载，或导入其他 Steam 库的 431960 目录。"; return }
        importItems(folders)
    }

    func remove(_ item: WallpaperItem) {
        var next = settings
        next.remove(item.id)
        saveLibrary(next)
    }

    @discardableResult
    private func saveLibrary(_ next: WallpaperSettings) -> Bool {
        let old = settings.library
        guard save(next, libraryChanged: true) else { return false }
        for display in displays {
            if plan(display).current == nil {
                display.stop()
            } else if let id = display.playing, id != plan(display).current,
                      old.first(where: { $0.id == id }) != next.library.first(where: { $0.id == id }) {
                // Removing the fallback must not cancel the incoming player.
                display.stopPlayer()
            }
        }
        monitorPlayback()
        return true
    }

    func edit(_ display: WallpaperDisplay, trusting item: WallpaperItem? = nil, automatic: Bool = false, continuous: Bool = false,
              _ change: (inout WallpaperPlan) -> Void) {
        guard active, displays.contains(where: { $0 === display }) else { return }
        let before = settings
        let old = plan(display)
        var next = before
        if let item {
            guard settings.library.contains(item) else { return }
            if item.needsTrust { next.trusted.insert(item.id) }
        }
        var updated = old
        change(&updated)
        next[display: display.id] = updated
        if updated != old || next.trusted != settings.trusted {
            if continuous && next.trusted == settings.trusted && updated.current == old.current {
                settings = next
                pendingSave?.cancel()
                pendingSave = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    self?.flushEdits()
                }
            } else {
                guard save(next, libraryChanged: next.trusted != settings.trusted) else { return }
            }
        }
        let targets = settings.sharesDisplays ? orderedForStart(displays) : [display]
        let sharedVideos = settings.sharesDisplays
            ? targets.compactMap { $0.player as? WallpaperVideo }
            : []
        for target in targets {
            let previous = before[display: target.id]
            if target === display || previous != plan(target) {
                update(target, from: previous, automatic: automatic, continuous: continuous,
                       sharedVideos: sharedVideos)
            }
        }
    }

    private func update(_ display: WallpaperDisplay, from old: WallpaperPlan, automatic: Bool = false,
                        continuous: Bool = false, joining source: (any WallpaperPlayback)? = nil,
                        sharedVideos: [WallpaperVideo] = []) {
        let updated = plan(display)
        if !updated.smartPause { display.covered = false; display.coverage = 0 }
        if updated.current == nil {
            display.stop()
        } else if old.current != updated.current {
            display.resetCountdown()
            start(display, rotating: automatic)
        } else {
            if old.minutes != updated.minutes || old.rotation != updated.rotation { display.resetCountdown() }
            if updated.paused || display.covered { display.pauseCountdown() }
            if updated.paused { display.retry?.cancel(); display.retry = nil }
            if let id = updated.current, let item = settings.library.first(where: { $0.id == id }),
               display.playing == id {
                let before = old.options(id, item.kind), after = updated.options(id, item.kind)
                let previous = old.overrides(for: id, fields: display.fields)
                let valid = updated.overrides(for: id, fields: display.fields)
                let changes = display.fields.filter { previous[$0.id] != valid[$0.id] }
                let scenePlayer = display.player as? WallpaperScene
                let joinScene = (source as? WallpaperScene).map { peer in
                    scenePlayer?.sharesRenderer(with: peer) == false ||
                        scenePlayer?.canUpgradeToMirror(of: peer) == true
                } ?? false
                let splitMirror = scenePlayer?.isMirror == true && !settings.sharesDisplays
                let restart = (item.kind == .scene && (joinScene || splitMirror || after.requiresSceneRestart(from: before))) ||
                    (display.player as? WallpaperVideo)?.requiresRestart(after, joining: source as? WallpaperVideo,
                                                                         updatingTogether: sharedVideos) == true ||
                    before.overlays != after.overlays || changes.contains(where: \.isPath)
                // A pending video load or split rechecks the latest plan before committing.
                if restart && !(item.kind == .video && display.pending != nil) {
                    if item.kind == .video && continuous {
                        deferVideoSplit(display, id: id, rollback: old)
                        return
                    }
                    start(display, rotating: automatic, rollback: old)
                    monitorPlayback()
                    return
                }
                let delta = Dictionary(uniqueKeysWithValues: changes.map { ($0.id, valid[$0.id] ?? $0.initial) })
                if !delta.isEmpty {
                    (display.player as? WallpaperScene)?.setProperties(delta)
                    (display.player as? WallpaperWeb)?.setProperties(delta)
                }
            }
            if let video = display.player as? WallpaperVideo, let id = display.playing, !sharedVideos.isEmpty {
                video.setPaused(updated.paused || display.covered)
                video.apply(updated.options(id, .video), updatingTogether: sharedVideos)
            } else {
                display.apply(updated, sharesDisplays: settings.sharesDisplays)
            }
            if !display.loading, !updated.paused, display.retry == nil, display.playing != updated.current {
                start(display, rotating: display.player != nil)
            }
            if old.smartPause == updated.smartPause, old.paused == updated.paused,
               old.minutes == updated.minutes, old.rotation == updated.rotation { return }
        }
        monitorPlayback()
    }

    private func deferVideoSplit(_ display: WallpaperDisplay, id: String, rollback: WallpaperPlan) {
        guard display.pending == nil else { return }
        // Wait out the slider's existing save debounce and keep the first working settings.
        display.pending = Task { [weak self, weak display] in
            while let save = self?.pendingSave {
                await save.value
                if Task.isCancelled { return }
            }
            guard let self, let display, !Task.isCancelled else { return }
            display.pending = nil
            guard let video = display.player as? WallpaperVideo else { return }
            let latest = plan(display)
            if video.requiresRestart(latest.options(id, .video)) {
                start(display, rollback: rollback)
            } else {
                display.apply(latest, sharesDisplays: settings.sharesDisplays)
            }
            monitorPlayback()
        }
    }

    func changeProperties(_ display: WallpaperDisplay, item: String, values: [String: WallpaperValue], continuous: Bool = false) {
        guard active, displays.contains(where: { $0 === display }), !display.loading,
              display.playing == item, plan(display).current == item else { return }
        edit(display, continuous: continuous) { plan in
            plan.properties[item] = values
            let valid = plan.overrides(for: item, fields: display.fields)
            plan.properties[item] = valid.isEmpty ? nil : valid
        }
    }

    func retry(_ display: WallpaperDisplay) {
        guard active, displays.contains(where: { $0 === display }), plan(display).current != nil else { return }
        start(display)
        monitorPlayback()
    }

    private func start(_ display: WallpaperDisplay, attempt: Int = 0, skipped: Set<String> = [],
                       rotating: Bool = false, rollback: WallpaperPlan? = nil) {
        let selection = plan(display)
        display.retry?.cancel()
        display.retry = nil
        display.pending?.cancel()
        let token = UUID()
        display.generation = token
        display.error = nil
        display.loading = true
        // A fresh player waits for the first visibility check before starting animation or capture.
        if display.player == nil && selection.smartPause { display.covered = true }
        display.pauseCountdown()
        display.pending = Task { [weak self, weak display] in
            guard let self, let display, !Task.isCancelled else { return }
            defer {
                if display.generation == token {
                    display.pending = nil
                    display.loading = false
                    monitorPlayback()
                }
            }
            do {
                guard let item = settings.library.first(where: { $0.id == selection.current }),
                      !item.needsTrust || settings.trusted.contains(item.id) else {
                    throw LumenError("请先确认该作品的来源。")
                }
                let fields = try await Task.detached(priority: .userInitiated) { () throws -> [WallpaperProperty] in
                    if item.kind == .builtIn { return [] }
                    let checked = try WallpaperItem.read(URL(fileURLWithPath: item.id))
                    guard checked == item else { throw LumenError("作品已更改，请重新导入并确认来源。") }
                    return WallpaperProperty.load(for: item)
                }.value
                try Task.checkCancellation()
                let player = try await makePlayer(item, fields: fields, screen: display.screen, plan: selection,
                                                  initiallyPaused: selection.paused || display.covered) { [weak self, weak display] in
                    guard let self, let display, display.liveGeneration == token else { return }
                    let stable = display.started.map { $0.duration(to: .now) >= .seconds(60) } ?? false
                    display.stopPlayer()
                    guard !display.loading, display.retry == nil else { return }
                    display.pauseCountdown()
                    display.error = "壁纸播放意外中断。"
                    self.recover(display, attempt: stable ? 0 : attempt, skipped: stable ? [] : skipped)
                    self.monitorPlayback()
                }
                guard !Task.isCancelled, display.generation == token else { player.stop(); return }
                // A linked display may still be loading when another display changes the plan.
                let latest = plan(display)
                let before = selection.options(item.id, item.kind), after = latest.options(item.id, item.kind)
                if (player as? WallpaperVideo)?.requiresRestart(after) == true ||
                    (item.kind == .scene && after.requiresSceneRestart(from: before)) ||
                    before.overlays != after.overlays || latest.properties[item.id] != selection.properties[item.id] {
                    player.stop()
                    start(display, attempt: attempt, skipped: skipped, rotating: rotating, rollback: rollback)
                    return
                }
                display.liveGeneration = token
                display.started = .now
                display.player?.stop()
                display.player = player
                display.playing = item.id
                display.fields = fields
                if settings.sharesDisplays {
                    let source = displays.first { !$0.covered && $0.playing != nil && $0.playing == plan($0).current }
                    display.mutedBySharing = display !== source
                } else {
                    display.mutedBySharing = false
                }
                display.apply(latest, sharesDisplays: settings.sharesDisplays)
                remember(item.id)
            } catch {
                guard !Task.isCancelled, display.generation == token else { return }
                display.error = (error as? LumenError)?.message ?? "壁纸无法加载，请检查源文件或重新导入。"
                // A failed switch keeps the last working player. A failed restore keeps the user's choice.
                if !settings.sharesDisplays, !rotating, let previous = display.playing,
                   let item = settings.library.first(where: { $0.id == previous }) {
                    var next = settings
                    next.displays[display.id]?.current = previous
                    if let rollback, rollback.current == previous {
                        // Media sharing can change while a render configuration is loading.
                        var options = rollback.options(previous, item.kind)
                        options.media = plan(display).options(previous, item.kind).media
                        next.displays[display.id]?.properties[previous] = rollback.properties[previous]
                        next.displays[display.id]?.rendering[previous] = options == .defaults(item.kind) ? nil : options
                    }
                    save(next)
                    display.apply(plan(display), sharesDisplays: settings.sharesDisplays)
                } else {
                    recover(display, attempt: attempt, skipped: skipped)
                }
            }
        }
    }

    private func recover(_ display: WallpaperDisplay, attempt: Int, skipped: Set<String>) {
        let p = plan(display)
        guard active, !p.paused, let id = p.current else { return }
        // A surviving player can be older than the last failed switch.
        let token = display.generation
        let retrying = attempt < 2
        let excluded = skipped.union([id])
        guard retrying || (p.minutes > 0 && p.next(excluding: excluded) != nil) else { return }
        display.error = retrying ? "壁纸暂时无法播放，正在重试（\(attempt + 1)/2）。" : "此壁纸暂时不可用，将跳到下一张。"
        display.retry = Task { [weak self, weak display] in
            do { try await Task.sleep(for: .seconds(attempt == 1 ? 4 : 1)) } catch { return }
            guard let self, let display, self.active, display.generation == token else { return }
            display.retry = nil
            let current = self.plan(display)
            guard !current.paused, current.current == id else { return }
            if retrying {
                self.start(display, attempt: attempt + 1, skipped: skipped, rotating: true)
            } else if current.minutes > 0, let next = current.next(excluding: excluded) {
                let group = self.settings.sharesDisplays ? self.displays : [display]
                // A local failure must not skip a working wallpaper on the other displays.
                if self.settings.sharesDisplays, group.contains(where: { $0.playing == id || $0.loading }) {
                    display.error = "此显示器未能应用共用设置，请重试。"
                    return
                }
                var updated = self.settings
                updated[display: display.id].current = next
                guard self.save(updated) else { return }
                for target in group {
                    target.resetCountdown()
                    if target.playing == next, target.player != nil {
                        target.error = "已跳过暂时不可用的壁纸。"
                    } else {
                        self.start(target, skipped: excluded, rotating: true)
                    }
                }
                self.monitorPlayback()
            } else {
                display.error = "此壁纸暂时无法播放，请检查源文件后重试。"
            }
        }
    }

    private func makePlayer(_ item: WallpaperItem, fields: [WallpaperProperty], screen: NSScreen, plan: WallpaperPlan,
                            initiallyPaused: Bool,
                            onFailure: @escaping @MainActor () -> Void) async throws -> any WallpaperPlayback {
        let overrides = plan.overrides(for: item.id, fields: fields)
        // Subscribe only after the player is accepted and the latest display plan is applied.
        var options = plan.options(item.id, item.kind)
        options.media = false
        switch item.kind {
        case .scene:
            guard let file = item.file else { throw LumenError("找不到场景入口。") }
            return try await WallpaperScene.start(directory: item.directory, entry: file, screen: screen,
                                                  initiallyPaused: initiallyPaused, properties: overrides,
                                                  colorKeys: Set(fields.filter { $0.kind == .color }.map(\.id)),
                                                  textureKeys: Set(fields.filter { $0.kind == .file || $0.kind == .scenetexture }.map(\.id)),
                                                  shortcutKeys: Set(fields.filter { $0.kind == .usershortcut }.map(\.id)),
                                                  options: options, mirror: settings.sharesDisplays, onFailure: onFailure)
        case .video:
            guard let file = item.file else { throw LumenError("找不到视频。") }
            return try await WallpaperVideo.start(file: file, screen: screen, initiallyPaused: initiallyPaused, options: options, onFailure: onFailure)
        case .web, .builtIn:
            let limit = item.id == WallpaperItem.aurora.id ? plan.frameRateLimit : options.fps
            if settings.sharesDisplays { options.volume = 0 }
            return try await WallpaperWeb.start(file: item.file, root: item.file == nil ? nil : item.directory,
                                                screen: screen, spectrum: false, widgets: widgets,
                                                frameRateLimit: limit, initiallyPaused: initiallyPaused,
                                                properties: overrides, fields: fields, options: options,
                                                syncAcrossDisplays: settings.sharesDisplays, onFailure: onFailure)
        }
    }

    private func routeSound() {
        // Video already mixes the shared player's audio once.
        let source = displays.first { !$0.covered && $0.playing != nil && $0.playing == plan($0).current }
        for display in displays {
            let muted = settings.sharesDisplays && display !== source
            if muted != display.mutedBySharing {
                display.mutedBySharing = muted
                display.apply(plan(display), sharesDisplays: settings.sharesDisplays)
            }
        }
    }

    struct WindowGesture {
        var drags: UInt32

        mutating func released(drags current: UInt32, clicks: Int) -> Bool {
            defer { drags = current }
            return current != drags || clicks == 2
        }
    }

    private func observeWindowGestures() -> Any? {
        // Only wake on release, without delivering every drag event to Lumen.
        var gesture = WindowGesture(drags: CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDragged))
        return NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            let drags = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDragged)
            if gesture.released(drags: drags, clicks: event.clickCount) { self?.environmentChanged() }
        }
    }

    static func nextIdleChecks(previous: [CGDirectDisplayID: Double]?, current: [CGDirectDisplayID: Double],
                               idleChecks: Int) -> Int {
        guard let previous, previous == current else { return 0 }
        return min(idleChecks + 1, 6)
    }

    private func monitorPlayback() {
        monitor?.cancel()
        monitorWake?.signal.finish()
        monitorWake = nil
        guard active else { monitor = nil; return }
        routeSound()
        let targets = displays.filter {
            let p = plan($0)
            return p.current != nil && !p.paused && ($0.player != nil || $0.loading) &&
                (p.smartPause || (p.minutes > 0 && p.next != nil))
        }
        guard !targets.isEmpty else { monitor = nil; return }
        let ids = targets.compactMap { plan($0).smartPause ? $0.number : nil }
        let (wakes, wake) = AsyncStream<Wake>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let wakeID = UUID()
        monitorWake = (wakeID, wake)
        monitor = Task { [weak self] in
            var previousHidden: [CGDirectDisplayID: Double]?
            var idleChecks = 0
            var attempt = 0
            var gestures: Any?
            var iterator = wakes.makeAsyncIterator()
            defer {
                if let gestures { NSEvent.removeMonitor(gestures) }
                wake.finish()
                if self?.monitorWake?.id == wakeID { self?.monitorWake = nil }
            }
            while !Task.isCancelled, self != nil {
                let front = ids.isEmpty ? nil : NSWorkspace.shared.frontmostApplication?.processIdentifier
                let (hidden, poll) = await Self.hiddenDisplays(ids, front: front)
                guard !Task.isCancelled else { return }
                if poll, gestures == nil {
                    gestures = self?.observeWindowGestures()
                } else if !poll, let token = gestures {
                    NSEvent.removeMonitor(token)
                    gestures = nil
                }
                let retry = Self.resumeDelay(coverage: hidden, attempt: attempt)
                if retry == nil || hidden != previousHidden {
                    idleChecks = Self.nextIdleChecks(previous: previousHidden, current: hidden, idleChecks: idleChecks)
                }
                previousHidden = hidden
                for display in targets {
                    self?.tick(display, coverage: hidden[display.number] ?? 0)
                    guard !Task.isCancelled else { return }
                }
                let deadline = targets.compactMap(\.deadline).min()
                guard let deadlineWake = Self.nextWake(poll: poll, deadline: deadline, now: .now,
                                                       smartPause: !ids.isEmpty, idleChecks: idleChecks, retry: retry) else { return }
                // Coalesce background checks inside the existing response window. Never advance a rotation.
                let slack: Duration = deadline == nil && retry == nil
                    ? (poll ? (idleChecks >= 3 ? .milliseconds(250) : .milliseconds(80)) : .milliseconds(400))
                    : .zero
                let timer = Task {
                    try? await Task.sleep(until: deadlineWake - slack, tolerance: slack, clock: .continuous)
                    if !Task.isCancelled { wake.yield(.timer) }
                }
                attempt = await iterator.next() == .environment ? 0 : attempt + 1
                timer.cancel()
            }
        }
    }

    // Unlock and Space transitions can still cover the desktop for the first few samples.
    static func resumeDelay(coverage: [CGDirectDisplayID: Double], attempt: Int) -> Duration? {
        let delays = [80, 120, 200, 400]
        guard delays.indices.contains(attempt), coverage.values.contains(where: { $0 >= pauseCoverage }) else { return nil }
        return .milliseconds(delays[attempt])
    }

    static func nextWake(poll: Bool, deadline: ContinuousClock.Instant?, now: ContinuousClock.Instant,
                         smartPause: Bool = false, idleChecks: Int = 0, retry: Duration? = nil) -> ContinuousClock.Instant? {
        // Back off polling while window coverage is steady; environmentChanged wakes without losing steady backoff.
        let interval = idleChecks < 3 ? 2 : idleChecks < 6 ? 4 : 8
        let check = retry.map { now + $0 } ?? (poll ? now + .seconds(interval) : smartPause ? now + .seconds(10) : nil)
        guard let deadline else { return check }
        let rotation = deadline > now ? deadline : now + .seconds(2)
        return check.map { min($0, rotation) } ?? rotation
    }

    private func tick(_ display: WallpaperDisplay, coverage: Double) {
        let p = plan(display)
        let hidden = coverage >= Self.pauseCoverage
        let oldCoverage = display.coverage
        display.coverage = coverage
        if display.covered != hidden || (p.current.flatMap { p.rendering[$0] }.map {
            $0.adjusted(oldCoverage).fps != $0.adjusted(coverage).fps
        } ?? false) {
            display.covered = hidden
            if hidden { display.pauseCountdown() }
            display.apply(p, sharesDisplays: settings.sharesDisplays)
            if settings.sharesDisplays { routeSound() }
        }
        guard !hidden, !p.paused, display.pending == nil, display.retry == nil, display.player != nil, p.minutes > 0, let next = p.next else { return }
        if let deadline = display.deadline {
            if deadline <= .now { edit(display, automatic: true) { $0.select(next) } }
        } else {
            let shared = settings.sharesDisplays ? displays.compactMap(\.deadline).min() : nil
            display.deadline = shared ?? .now + (display.remaining ?? .seconds(min(p.minutes, 1440) * 60))
            display.remaining = nil
        }
    }

    private nonisolated static func hiddenDisplays(_ ids: [CGDirectDisplayID], front: pid_t?) async -> ([CGDirectDisplayID: Double], Bool) {
        guard !ids.isEmpty else { return ([:], false) }
        var hidden = Dictionary(uniqueKeysWithValues: ids.map { ($0, 1.0) })
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return (hidden, false) }
        let awake = ids.filter { CGDisplayIsAsleep($0) == 0 }
        guard !awake.isEmpty else { return (hidden, false) }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        var candidates: [(bounds: CGRect, layer: Int)] = []
        let single = awake.count == 1 ? CGDisplayBounds(awake[0]) : nil
        let ceiling = Int(CGWindowLevelForKey(.screenSaverWindow))
        for window in windows {
            guard let layer = window[kCGWindowLayer as String] as? Int, (0..<ceiling).contains(layer),
                  let owner = window[kCGWindowOwnerPID as String] as? pid_t, owner != getpid(),
                  acceptsWindow(layer: layer, owner: owner, front: front),
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > (layer == 0 ? 0.05 : 0.99),
                  let raw = window[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: raw), r.width >= 120, r.height >= 80 else { continue }
            if let single, r.contains(single) { return (hidden, true) }
            candidates.append((r, layer))
        }
        for id in awake { hidden[id] = coverage(CGDisplayBounds(id), by: candidates) }
        return (hidden, true)
    }

    // Background overlays can report alpha 1 despite being completely transparent.
    nonisolated static func acceptsWindow(layer: Int, owner: pid_t?, front: pid_t?) -> Bool {
        layer == 0 || (owner != nil && owner == front)
    }

    nonisolated static func covered(_ screen: CGRect, by windows: [(bounds: CGRect, layer: Int)]) -> Bool {
        coverage(screen, by: windows) >= pauseCoverage
    }

    nonisolated static func coverage(_ screen: CGRect, by windows: [(bounds: CGRect, layer: Int)]) -> Double {
        var rects: [Double] = [screen.minX, screen.minY, screen.width, screen.height]
        for (bounds, layer) in windows where bounds.intersects(screen) {
            if bounds.contains(screen) { return 1 }
            guard layer == 0 else { continue }
            let r = bounds.intersection(screen)
            rects.append(contentsOf: [r.minX, r.minY, r.width, r.height])
        }
        return rects.count > 4 ? lumen_window_coverage(rects, UInt(rects.count)) : 0
    }
}
