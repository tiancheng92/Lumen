import AppKit
import UniformTypeIdentifiers
import WebKit

// Only expose regular media and web assets under the selected project, never file://.
@MainActor
final class WallpaperAssets: NSObject, WKURLSchemeHandler, WKScriptMessageHandler {
    let entry: URL
    let root: String?
    var resources = WallpaperWebResources()
    private var requests = [ObjectIdentifier: Task<Void, Never>]()
    private var waiting = [WKURLSchemeTask]()
    private(set) var webGL = false
    var onSubscription: ((Bool) -> Void)?
    var onMedia: ((_ active: Bool, _ progress: Bool) -> Void)?
    nonisolated static let policy = "default-src 'none'; script-src lumen-wallpaper: 'unsafe-inline' 'unsafe-eval'; style-src lumen-wallpaper: 'unsafe-inline'; img-src lumen-wallpaper: data: blob:; font-src lumen-wallpaper: data:; media-src lumen-wallpaper: blob:; connect-src lumen-wallpaper:; form-action 'none'; base-uri 'none'; frame-src 'none'"

    init(file: URL?, root: URL?) throws {
        let base = URL(string: "lumen-wallpaper://local/")!
        if let file {
            let root = (root ?? file.deletingLastPathComponent()).standardizedFileURL
            let prefix = root.path + "/"
            guard file.isFileURL, root.isFileURL, root.path != "/", file.standardizedFileURL.path.hasPrefix(prefix),
                  ["html", "htm"].contains(file.pathExtension.lowercased()) else { throw LumenError("网页入口不在壁纸目录中。") }
            entry = base.appending(path: String(file.standardizedFileURL.path.dropFirst(prefix.count)), directoryHint: .notDirectory)
            guard let path = realpath(root.path, nil) else { throw LumenError("找不到网页壁纸目录。") }
            defer { free(path) }
            let resolved = String(cString: path)
            guard resolved != "/" else { throw LumenError("请选择单独的网页壁纸目录。") }
            self.root = resolved
        } else {
            entry = base.appending(path: "index.html")
            self.root = nil
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        if message.name == "lumenWebGL", !webGL, message.body as? Bool == true {
            webGL = true
            WallpaperWeb.syncTiming()
        } else if message.name == "lumenSpectrum", let active = message.body as? Bool {
            onSubscription?(active)
        } else if message.name == "lumenMediaDemand", let state = message.body as? [String: Bool],
                  let active = state["active"], let progress = state["progress"] {
            onMedia?(active, active && progress)
        }
    }

    nonisolated static func range(_ header: String, size: Int) -> Range<Int>? {
        guard size > 0, header.prefix(6).lowercased() == "bytes=" else { return nil }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        if parts[0].isEmpty {
            guard let length = Int(parts[1]), length > 0 else { return nil }
            return max(0, size - length)..<size
        }
        guard let first = Int(parts[0]), first < size else { return nil }
        if parts[1].isEmpty { return first..<size }
        guard let end = Int(parts[1]), end >= first else { return nil }
        return first..<(min(end, size - 1) + 1)
    }

    nonisolated static func openFile(_ url: URL, root: String, range header: String? = nil,
                                     limit: Int = 64 << 20, mappedName: String? = nil) throws -> (FileHandle, HTTPURLResponse) {
        let denied = URLError(.noPermissionsToReadFile)
        guard url.scheme == "lumen-wallpaper", url.host == "local",
              url.user == nil, url.password == nil, url.port == nil,
              let request = url.path(percentEncoded: true).removingPercentEncoding,
              request.hasPrefix("/"), !request.contains("\0"), !request.contains("\\"),
              request.split(separator: "/").allSatisfy({ !$0.hasPrefix(".") }) else { throw denied }
        let path = mappedName.map { "/" + $0 } ?? request
        if let mappedName, !request.hasSuffix(path) || mappedName.contains("/") { throw denied }
        let ext = (path as NSString).pathExtension.lowercased()
        let type: String
        switch ext {
        case "html", "htm": type = "text/html; charset=utf-8"
        case "js", "mjs": type = "text/javascript"
        case "css": type = "text/css"
        case "xml": type = "application/xml"
        case "txt": type = "text/plain; charset=utf-8"
        case "json", "glsl", "frag", "vert", "glb", "gltf", "woff", "woff2", "ttf", "otf", "wasm", "bin",
             "moc3", "atlas", "skel":
            type = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        default:
            guard let mime = WallpaperWebResources.mediaType(ext) else { throw denied }
            type = mime
        }
        let fd = open(root + path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw denied }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        let streamable = type.hasPrefix("video/") || type.hasPrefix("audio/") || ext == "glb" || ext == "bin"
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, limit > 0,
              info.st_size >= 0, info.st_size <= limit || streamable else { throw denied }
        let size = Int(info.st_size)
        let cacheable = header == nil && mappedName == nil && !streamable && !["html", "htm", "json", "xml", "txt"].contains(ext)
        var status = 200
        var headers = ["Content-Type": type, "Content-Length": String(size), "Accept-Ranges": "bytes",
                       "Cache-Control": cacheable ? "private, max-age=300" : "no-store",
                       "Content-Security-Policy": policy, "X-Content-Type-Options": "nosniff",
                       "Access-Control-Allow-Origin": "*"]
        if let header {
            if let requested = range(header, size: size) {
                let bytes = requested.prefix(limit)
                status = 206
                headers["Content-Range"] = "bytes \(bytes.lowerBound)-\(bytes.upperBound - 1)/\(size)"
                headers["Content-Length"] = String(bytes.count)
                try handle.seek(toOffset: UInt64(bytes.lowerBound))
            } else {
                status = 416
                headers["Content-Range"] = "bytes */\(size)"
                headers["Content-Length"] = "0"
            }
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)
        else { throw URLError(.badServerResponse) }
        return (handle, response)
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard requests.count + waiting.count < 256 else { task.didFailWithError(URLError(.resourceUnavailable)); return }
        waiting.append(task)
        pump()
    }

    // Four readers await delivery of each chunk. Small JS files are buffered for Live2D detection.
    private func pump() {
        while requests.count < 4, !waiting.isEmpty {
            let task = waiting.removeFirst()
            let id = ObjectIdentifier(task)
            requests[id] = Task { [weak self, root, entry, resources] in
                defer { self?.requests[id] = nil; self?.pump() }
                do {
                    try Task.checkCancellation()
                    let request = task.request
                    guard let url = request.url else { throw URLError(.badURL) }
                    if let root {
                        try await Self.stream(url, root: root, range: request.value(forHTTPHeaderField: "Range"),
                                              head: request.httpMethod == "HEAD", resources: resources,
                                              response: { task.didReceive($0) }, chunk: { task.didReceive($0) })
                    } else if url == entry {
                        let html = Data(WallpaperWeb.aurora.utf8)
                        let headers = ["Content-Type": "text/html; charset=utf-8", "Content-Length": String(html.count),
                                       "Content-Security-Policy": Self.policy]
                        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
                        else { throw URLError(.badServerResponse) }
                        task.didReceive(response)
                        if !Task.isCancelled { task.didReceive(html) }
                    } else { throw URLError(.fileDoesNotExist) }
                    if !Task.isCancelled { task.didFinish() }
                } catch {
                    if !Task.isCancelled { task.didFailWithError(error) }
                }
            }
        }
    }

    nonisolated static func stream(_ url: URL, root: String, range: String?, head: Bool,
                                   resources: WallpaperWebResources = .init(),
                                   response: @MainActor (HTTPURLResponse) -> Void,
                                   chunk: @MainActor (Data) -> Void) async throws {
        try Task.checkCancellation()
        let (file, headers) = try resources.open(url, root: root, range: range)
        defer { try? file.close() }
        let script: Data?, result: HTTPURLResponse
        if url.pathExtension.lowercased() == "js", range == nil, headers.expectedContentLength <= 4 << 20 {
            let bytes = try file.readWallpaperBytes(Int(headers.expectedContentLength))
            if let patched = WallpaperWebResources.adaptLive2D(bytes),
               var fields = headers.allHeaderFields as? [String: String] {
                fields["Content-Length"] = String(patched.count)
                guard let adapted = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: fields)
                else { throw URLError(.badServerResponse) }
                (script, result) = (patched, adapted)
            } else {
                (script, result) = (bytes, headers)
            }
        } else {
            (script, result) = (nil, headers)
        }
        // Deliver the headers and first chunk in one main-actor turn, including header-only replies.
        let size = head ? 0 : Int(result.expectedContentLength)
        var offset = 0
        repeat {
            try Task.checkCancellation()
            let count = min(size - offset, 256 << 10)
            let data: Data
            if count == 0 { data = Data() }
            else if let script { data = script[offset..<(offset + count)] }
            else { data = try file.readWallpaperBytes(count) }
            let first = offset == 0
            try await MainActor.run {
                try Task.checkCancellation()
                if first {
                    response(result)
                    try Task.checkCancellation()
                }
                if !data.isEmpty { chunk(data) }
            }
            offset += data.count
        } while offset < size
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        requests[ObjectIdentifier(task)]?.cancel()
        waiting.removeAll { $0 === task }
    }

    func cancel() {
        waiting.removeAll()
        for task in requests.values { task.cancel() }
    }
}

// WebKit has no public refresh-rate switch. Look up this per-view feature only when available.
@objc private protocol WebKitRefreshRate {
    @objc(_features) func renderingFeatures() -> [NSObject]
    @objc(key) func renderingFeatureKey() -> String
    @objc(_setEnabled:forFeature:) func setRenderingFeature(_ enabled: Bool, for feature: NSObject)
}

@MainActor
final class WallpaperWeb: NSObject, WallpaperPlayback, WallpaperAudioClient, WKNavigationDelegate, WKUIDelegate {
    private static let prefer60 = (WKPreferences.self as AnyObject).renderingFeatures?().first {
        ($0 as AnyObject).renderingFeatureKey?() == "PreferPageRenderingUpdatesNear60FPSEnabled"
    }

    private static func setHighRefresh(_ enabled: Bool, on preferences: WKPreferences) {
        guard let prefer60 else { return }
        (preferences as AnyObject).setRenderingFeature?(!enabled, for: prefer60)
    }

    private let window: NSWindow
    private var view: WKWebView? { window.contentView as? WKWebView }
    private var aurora: AuroraView? { window.contentView as? AuroraView }
    private let assets: WallpaperAssets
    private let widgets: Widgets
    private var spectrum: Bool
    private var options = WallpaperRenderOptions()
    private var media: Task<Void, Never>?
    private var mediaSubscribed = false
    private var mediaProgress = false
    private var properties = [String: WallpaperValue]()
    private var subscribed = false
    private let onFailure: @MainActor () -> Void
    private var ready = false
    private var loading: CheckedContinuation<Void, Never>?
    private var failed = false
    private var stopped = false
    private var paused = true
    private static var weather: Task<Void, Never>?
    private static let weatherClients = NSHashTable<WallpaperWeb>.weakObjects()
    private static let dataStores = NSMapTable<NSString, WKWebsiteDataStore>.strongToWeakObjects()
    private var weatherLabel = ""
    private static var offline: Task<WKContentRuleList, Error>?
    private var sent: [Float]?
    private var sentAt = ContinuousClock.now
    private var moveInterval = 1.0 / 24
    private var frameRateLimit = 0
    private var lastMove = -Double.infinity
    private var sendingAudio = false
    private var pendingAudio: [Float]?
    private var pressed = false

    private init(window: NSWindow, assets: WallpaperAssets, widgets: Widgets,
                 spectrum: Bool, onFailure: @escaping @MainActor () -> Void) {
        self.window = window
        self.assets = assets
        self.widgets = widgets
        self.spectrum = spectrum
        self.onFailure = onFailure
    }

    private static func offlineRules() async throws -> WKContentRuleList {
        if let offline { return try await offline.value }
        let task = Task {
            let rules = #"[{"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}},{"trigger":{"url-filter":"^wss?:"},"action":{"type":"block"}},{"trigger":{"url-filter":"^file:"},"action":{"type":"block"}}]"#
            let block = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "LumenWallpaperOffline", encodedContentRuleList: rules)
            guard let block else { throw LumenError("无法隔离网页壁纸的网络访问。") }
            return block
        }
        offline = task
        do { return try await task.value }
        catch { offline = nil; throw error }
    }

    static func start(file: URL?, root: URL?, screen: NSScreen, spectrum: Bool, widgets: Widgets,
                      frameRateLimit: Int, initiallyPaused: Bool = false,
                      properties: [String: WallpaperValue] = [:],
                      fields: [WallpaperProperty] = [], options: WallpaperRenderOptions = .init(),
                      syncAcrossDisplays: Bool = false,
                      onFailure: @escaping @MainActor () -> Void) async throws -> WallpaperWeb {
        let assets = try WallpaperAssets(file: file, root: root)
        let window = wallpaperWindow(on: screen)
        let fps = Int(AuroraView.frameRateRange(for: screen.maximumFramesPerSecond, limit: frameRateLimit).maximum)
        let player = WallpaperWeb(window: window, assets: assets, widgets: widgets, spectrum: spectrum, onFailure: onFailure)
        var started = false
        defer { if !started { player.stop() } }
        player.frameRateLimit = fps
        player.moveInterval = mouseInterval(fps: fps, native: false)
        if file != nil { assets.resources = try await .prepare(options, fields: fields, values: properties) }
        player.properties = assets.resources.properties
        player.options = options
        // Keep the original canvas as a fallback if Metal cannot prepare the first frame.
        if file == nil, let renderer = try? await AuroraRenderer() {
            try Task.checkCancellation()
            let native = AuroraView(screen: screen, renderer: renderer, syncAcrossDisplays: syncAcrossDisplays)
            native.setFrameRateLimit(frameRateLimit)
            window.contentView = native
            if await native.prepare() {
                try Task.checkCancellation()
                player.moveInterval = mouseInterval(fps: fps, native: true)
                window.orderFrontRegardless()
                player.setPaused(initiallyPaused)
                started = true
                return player
            }
        }
        let config = WKWebViewConfiguration()
        if let root = assets.root {
            let key = root as NSString
            if let existing = dataStores.object(forKey: key) {
                config.websiteDataStore = existing
            } else {
                let store = WKWebsiteDataStore.nonPersistent()
                dataStores.setObject(store, forKey: key)
                config.websiteDataStore = store
            }
        } else {
            config.websiteDataStore = .nonPersistent()
        }
        config.allowsAirPlayForMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        if fps > 60 { setHighRefresh(true, on: config.preferences) }
        config.setURLSchemeHandler(assets, forURLScheme: "lumen-wallpaper")
        let controller = config.userContentController
        assets.onSubscription = { [weak player] subscribed in
            guard let player, player.subscribed != subscribed else { return }
            player.subscribed = subscribed
            player.syncSpectrum()
        }
        controller.add(assets, name: "lumenSpectrum")
        controller.add(assets, name: "lumenWebGL")
        assets.onMedia = { [weak player] active, progress in
            guard let player, player.mediaSubscribed != active || player.mediaProgress != progress else { return }
            player.mediaSubscribed = active
            player.mediaProgress = progress
            if active && player.media != nil {
                WallpaperSceneMedia.syncTimeline(refresh: progress)
            } else {
                player.syncMedia()
            }
        }
        controller.add(assets, name: "lumenMediaDemand")
        let script = bridge(fps: fps, displayFPS: screen.maximumFramesPerSecond, initiallyPaused: initiallyPaused, volume: options.volume)
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if file != nil { controller.add(try await offlineRules()) }
        try Task.checkCancellation()
        let view = WKWebView(frame: NSRect(origin: .zero, size: screen.frame.size), configuration: config)
        view.navigationDelegate = player
        view.uiDelegate = player
        window.contentView = view
        if initiallyPaused { view.setAllMediaPlaybackSuspended(true, completionHandler: nil) }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            if player.loading != nil { player.fail() }
        }
        defer { timeout.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                player.loading = continuation
                if Task.isCancelled || view.load(URLRequest(url: assets.entry)) == nil { player.fail() }
            }
        } onCancel: {
            Task { @MainActor in player.finishLoading() }
        }
        try Task.checkCancellation()
        guard player.ready else { throw LumenError("网页壁纸加载失败，请检查本地文件。") }
        guard !player.failed else { throw LumenError("网页壁纸进程已结束。") }
        window.orderFrontRegardless()
        player.setPaused(initiallyPaused)
        started = true
        return player
    }

    func move(to screen: NSScreen) {
        if !stopped { window.setFrame(screen.frame, display: true) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        !ready && navigationAction.targetFrame?.isMainFrame == true && navigationAction.request.url == assets.entry ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !failed, !stopped else { return }
        ready = true
        if assets.root != nil {
            webView.callAsyncJavaScript("window.lumenDirectories(data)", arguments: ["data": assets.resources.directories],
                                        in: nil, in: .page, completionHandler: nil)
            render()
        }
        sendProperties(properties)
        finishLoading()
    }

    private func finishLoading() {
        loading?.resume()
        loading = nil
    }

    func setProperties(_ changes: [String: WallpaperValue]) {
        guard !stopped, !changes.isEmpty else { return }
        properties.merge(changes) { _, new in new }
        if ready { sendProperties(changes) }
    }

    private func sendProperties(_ values: [String: WallpaperValue]) {
        guard assets.root != nil else { return }
        view?.callAsyncJavaScript("return window.lumenProperties(values)", arguments: ["values": values.mapValues(\.raw)],
                                  in: nil, in: .page, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }
    private func fail() {
        guard !failed, !stopped else { return }
        failed = true
        finishLoading()
        if ready { onFailure() }
    }

    func stop() {
        guard !stopped else { return }
        setPaused(true)
        stopped = true
        finishLoading()
        media?.cancel(); media = nil
        view?.navigationDelegate = nil
        view?.uiDelegate = nil
        view?.configuration.userContentController.removeScriptMessageHandler(forName: "lumenSpectrum")
        view?.configuration.userContentController.removeScriptMessageHandler(forName: "lumenWebGL")
        view?.configuration.userContentController.removeScriptMessageHandler(forName: "lumenMediaDemand")
        assets.onSubscription = nil
        assets.onMedia = nil
        assets.cancel()
        view?.stopLoading()
        window.contentView = nil
        window.close()
    }

    func setPaused(_ value: Bool) {
        guard !stopped, value != paused else { return }
        paused = value
        syncMedia()
        aurora?.setPaused(value)
        syncSpectrum()
        view?.setAllMediaPlaybackSuspended(value, completionHandler: nil)
        view?.callAsyncJavaScript("window.lumenPause(value)", arguments: ["value": value], in: nil, in: .page, completionHandler: nil)
        if value { stopMouse() } else { startMouse() }
        if assets.root == nil { syncWeather() }
    }

    private func syncWeather() {
        if paused {
            Self.weatherClients.remove(self)
            if Self.weatherClients.allObjects.isEmpty { Self.weather?.cancel(); Self.weather = nil }
            return
        }
        Self.weatherClients.add(self)
        if Self.weather != nil {
            if let source = Self.weatherClients.allObjects.first(where: { $0 !== self }) { showWeather(source.weatherLabel) }
            return
        }
        Self.weather = Task { [widgets] in
            while !Task.isCancelled {
                if Self.weatherClients.allObjects.isEmpty { Self.weather = nil; break }
                var label = ""
                if widgets.layout.enabled.contains(.weather) {
                    _ = await widgets.refreshWeather()
                    if let w = widgets.weather {
                        let f = widgets.layout.fahrenheit
                        let degrees = WeatherReading.degrees(w.temperature, fahrenheit: f)
                        let age = Date.now.timeIntervalSince(w.updatedAt) >= 3600 ? "　" + w.updateLabel() : ""
                        label = "\(w.city)　\(w.condition.label)　\(degrees)°\(f ? "F" : "C")" + age
                    }
                }
                guard !Task.isCancelled else { return }
                for client in Self.weatherClients.allObjects { client.showWeather(label) }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func showWeather(_ label: String) {
        guard label != weatherLabel else { return }
        weatherLabel = label
        aurora?.weather = label
        view?.callAsyncJavaScript("document.getElementById('weather').textContent = label",
                                  arguments: ["label": label], in: nil, in: .page, completionHandler: nil)
    }

    func apply(_ options: WallpaperRenderOptions) {
        guard !stopped, assets.root != nil, options != self.options else { return }
        let old = self.options
        self.options = options
        if old.media != options.media { syncMedia() }
        setFrameRateLimit(options.fps)
        if old.volume != options.volume || old.speed != options.speed || old.brightness != options.brightness ||
            old.contrast != options.contrast || old.saturation != options.saturation { render() }
    }

    private func render() {
        let args = ["volume": options.volume, "brightness": options.brightness,
                    "contrast": options.contrast, "saturation": options.saturation, "speed": options.speed]
        view?.callAsyncJavaScript("window.lumenRender(options)", arguments: ["options": args],
                                  in: nil, in: .page, completionHandler: nil)
    }

    private func syncMedia() {
        guard !paused, options.media, mediaSubscribed else {
            if media != nil {
                media?.cancel(); media = nil
                view?.evaluateJavaScript("window.lumenMedia({state:0})")
            }
            return
        }
        guard media == nil else { return }
        media = Task { [weak self] in
            await WallpaperSceneMedia.observe(progress: { [weak self] in self?.mediaProgress == true }) { [weak self] data in
                guard let self, !self.paused, self.options.media, self.mediaSubscribed, !Task.isCancelled else { return }
                let safe = data.filter { !["artURL", "previousArtURL"].contains($0.key) }
                self.view?.callAsyncJavaScript("window.lumenMedia(data)", arguments: ["data": safe],
                                               in: nil, in: .page, completionHandler: nil)
            }
        }
    }

    func setSyncAcrossDisplays(_ enabled: Bool) {
        guard !stopped else { return }
        aurora?.setSyncAcrossDisplays(enabled)
    }

    func setFrameRateLimit(_ limit: Int) {
        guard !stopped else { return }
        let fps = Int(AuroraView.frameRateRange(for: window.screen?.maximumFramesPerSecond ?? 0, limit: limit).maximum)
        guard frameRateLimit != fps else { return }
        let wasHigh = frameRateLimit > 60
        frameRateLimit = fps
        moveInterval = Self.mouseInterval(fps: fps, native: aurora != nil)
        if !paused { Self.syncTiming() }
        if let aurora {
            aurora.setFrameRateLimit(limit)
        } else if let view {
            if wasHigh != (fps > 60) { Self.setHighRefresh(fps > 60, on: view.configuration.preferences) }
            view.callAsyncJavaScript("window.lumenFPS(fps)",
                                     arguments: ["fps": fps], in: nil, in: .page, completionHandler: nil)
        }
    }

    func setSpectrum(_ enabled: Bool) {
        guard !stopped, spectrum != enabled else { return }
        spectrum = enabled
        if !enabled {
            aurora?.clearAudio()
            view?.callAsyncJavaScript("window.lumenClearAudio(builtIn)", arguments: ["builtIn": assets.root == nil],
                                      in: nil, in: .page, completionHandler: nil)
        }
        syncSpectrum()
    }

    var monoSpectrum: Bool { aurora != nil }
    var spectrumInterval: Int {
        assets.root == nil && NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1000 : 45
    }

    private func syncSpectrum() {
        let enabled = !paused && !stopped && spectrum && (aurora != nil || subscribed)
        if !enabled { sent = nil; pendingAudio = nil }
        WallpaperAudio.shared.listen(self, enabled: enabled)
    }

    func sendAudio(_ bands: [Float]) {
        // The final silent frame may arrive while WebKit is busy. No polling follows it.
        if sendingAudio { pendingAudio = bands; return }
        guard bands != sent else { return }
        if let sent, spectrumInterval > 45, sentAt.duration(to: .now) < .milliseconds(spectrumInterval),
           sent.contains(where: { $0 != 0 }), bands.contains(where: { $0 != 0 }) { return }
        if let aurora {
            aurora.audio(bands)
        } else if let view {
            sendingAudio = true
            view.callAsyncJavaScript("window.lumenAudio(bands)", arguments: ["bands": bands], in: nil, in: .page) {
                [weak self] _ in
                guard let self else { return }
                self.sendingAudio = false
                if let latest = self.pendingAudio {
                    self.pendingAudio = nil
                    self.sendAudio(latest)
                }
            }
        } else { return }
        sent = bands
        sentAt = .now
    }

    func showAudioWarning(_ denied: Bool) {
        guard assets.root == nil else { return }
        aurora?.denied = denied
        view?.callAsyncJavaScript("document.getElementById('permission').hidden = !denied",
                                 arguments: ["denied": denied], in: nil, in: .page, completionHandler: nil)
    }

    private struct Pointer: Sendable {
        let type: NSEvent.EventType
        let timestamp: TimeInterval
        let point: CGPoint?
        let target: Int64
        var move: Bool { type == .mouseMoved || type == .leftMouseDragged }
    }

    struct Blocker: Sendable {
        let number: Int64
        let bounds: CGRect

        func matches(_ target: Int64, at point: CGPoint) -> Bool {
            target > 0 && target == number && bounds.contains(point)
        }
    }

    private static let mouseClients = NSHashTable<WallpaperWeb>.weakObjects()
    private static var monitor: Any?
    private static var releaseMonitor: Any?
    private static var pointerTask: Task<Void, Never>?
    private static var lastPointerMove = -Double.infinity
    private static var pointerInterval = 1.0 / 24
    private var listeningSince: TimeInterval = 0

    static func mouseInterval(fps: Int, native: Bool) -> TimeInterval {
        1.0 / Double(min(fps, native ? 60 : 24))
    }

    private static var frameObserver: CFRunLoopObserver?

    static func frameCommitOrder(fps: Int, primaryFPS: Int, webGL: Bool) -> CFIndex? {
        guard fps > 60, primaryFPS > 0 else { return nil }
        if primaryFPS < fps { return 0 }
        return fps == 120 && webGL ? .max : nil
    }

    static func syncTiming() {
        let clients = mouseClients.allObjects
        pointerInterval = clients.map(\.moveInterval).min() ?? 1.0 / 24
        // A flush covers all windows. The extra 120 Hz WebGL commit can slow down Canvas 2D.
        let pages = clients.filter { $0.view != nil }
        let order = frameCommitOrder(fps: pages.map(\.frameRateLimit).max() ?? 0,
                                     primaryFPS: NSScreen.screens.first?.maximumFramesPerSecond ?? 0,
                                     webGL: pages.allSatisfy { $0.frameRateLimit == 120 && $0.assets.webGL })
        if let frameObserver {
            if CFRunLoopObserverGetOrder(frameObserver) == order { return }
            CFRunLoopObserverInvalidate(frameObserver)
            Self.frameObserver = nil
        }
        guard let order else { return }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, order) { _, _ in
            CATransaction.flush()
        }
        if let observer {
            frameObserver = observer
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .defaultMode)
        }
    }

    private func startMouse() {
        listeningSince = ProcessInfo.processInfo.systemUptime
        Self.mouseClients.add(self)
        Self.syncTiming()
        guard Self.monitor == nil else { return }
        let (events, sender) = AsyncStream.makeStream(of: Pointer.self, bufferingPolicy: .bufferingNewest(64))
        Self.monitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged]) { event in
            if event.type == .mouseMoved || event.type == .leftMouseDragged {
                guard event.timestamp - Self.lastPointerMove + 0.0005 >= Self.pointerInterval else { return }
                Self.lastPointerMove = event.timestamp
            }
            let target = event.type == .mouseMoved
                ? event.cgEvent?.getIntegerValueField(.mouseEventWindowUnderMousePointer) ?? 0 : 0
            let sample = Pointer(type: event.type, timestamp: event.timestamp, point: NSEvent.mouseLocation, target: target)
            if case .dropped = sender.yield(sample) {
                for client in Self.mouseClients.allObjects {
                    client.listeningSince = event.timestamp
                    client.cancelPress()
                }
            }
        }
        Self.releaseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { event in
            sender.yield(Pointer(type: event.type, timestamp: event.timestamp, point: nil, target: 0))
            return event
        }
        // Process clicks in order even when WindowServer takes longer than one mouse event.
        Self.pointerTask = Task {
            var sampledAt = -Double.infinity
            var sampledTarget: Int64 = 0
            var blockers: [Blocker]?
            var top: CGFloat?
            for await event in events {
                guard let point = event.point else {
                    for client in Self.mouseClients.allObjects { client.cancelPress() }
                    continue
                }
                // Native Aurora only reacts to presses. Web clicks need a fresh obstruction check on release.
                if event.type == .leftMouseUp, !Self.mouseClients.allObjects.contains(where: {
                    $0.pressed && $0.aurora == nil && $0.window.frame.contains(point)
                }) {
                    for client in Self.mouseClients.allObjects { client.cancelPress() }
                    continue
                }
                let age = event.timestamp - sampledAt
                let changed = event.target != sampledTarget
                if !event.move || changed || age >= 0.15 {
                    if event.type == .mouseMoved {
                        let clients = Self.mouseClients.allObjects
                        for client in clients { client.cancelPress() }
                        guard clients.contains(where: { $0.window.frame.contains(point) }) else { continue }
                        // Reuse a blocked hit only when this event still identifies that window.
                        if !changed, age < 0.5, let top, event.target > 0,
                           blockers?.contains(where: {
                               $0.matches(event.target, at: CGPoint(x: point.x, y: top - point.y))
                           }) == true { continue }
                    }
                    sampledAt = event.timestamp
                    sampledTarget = event.target
                    top = NSScreen.screens.first?.frame.maxY
                    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let screens = Self.mouseClients.allObjects.map { client in
                        let r = client.window.frame
                        return CGRect(x: r.minX, y: (top ?? 0) - r.maxY, width: r.width, height: r.height)
                    }
                    if event.type == .mouseMoved, event.target > 0, let top,
                       let direct = await Self.windowBlocker(event.target, front: front, screens: screens),
                       direct.matches(event.target, at: CGPoint(x: point.x, y: top - point.y)) {
                        blockers = [direct]
                        continue
                    }
                    blockers = await Self.blockers(front: front, screens: screens)
                }
                guard !Task.isCancelled else { break }
                let pixel = CGPoint(x: point.x, y: (top ?? 0) - point.y)
                let visible = top != nil && blockers?.contains(where: { $0.bounds.contains(pixel) }) == false
                for client in Self.mouseClients.allObjects where event.timestamp >= client.listeningSince {
                    client.mouse(event, point: point, visible: visible)
                }
            }
        }
    }

    private func stopMouse() {
        cancelPress()
        Self.mouseClients.remove(self)
        Self.syncTiming()
        guard Self.mouseClients.allObjects.isEmpty else { return }
        if let monitor = Self.monitor { NSEvent.removeMonitor(monitor); Self.monitor = nil }
        if let monitor = Self.releaseMonitor { NSEvent.removeMonitor(monitor); Self.releaseMonitor = nil }
        Self.pointerTask?.cancel()
        Self.pointerTask = nil
    }

    private nonisolated static func makeBlocker(_ item: [String: Any], front: pid_t?, screens: [CGRect]) -> Blocker? {
        guard let level = item[kCGWindowLayer as String] as? Int, level >= 0,
              (item[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
              let bounds = item[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
        if !Wallpapers.acceptsWindow(layer: level, owner: item[kCGWindowOwnerPID as String] as? pid_t, front: front),
           screens.contains(where: { rect.contains($0) }) { return nil }
        return Blocker(number: item[kCGWindowNumber as String] as? Int64 ?? 0, bounds: rect)
    }

    private nonisolated static func windowBlocker(_ id: Int64, front: pid_t?, screens: [CGRect]) async -> Blocker? {
        guard id > 0, id <= Int64(UInt32.max),
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [[String: Any]],
              let item = list.first,
              (item[kCGWindowIsOnscreen as String] as? Bool) == true else { return nil }
        return makeBlocker(item, front: front, screens: screens)
    }

    private nonisolated static func blockers(front: pid_t?, screens: [CGRect]) async -> [Blocker]? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return (list as? [[String: Any]])?.compactMap { makeBlocker($0, front: front, screens: screens) }
    }

    private func cancelPress() {
        guard pressed else { return }
        pressed = false
        view?.callAsyncJavaScript("window.lumenMouse('cancel')", arguments: [:], in: nil, in: .page, completionHandler: nil)
    }

    private func mouse(_ event: Pointer, point: CGPoint, visible: Bool) {
        guard !paused, !stopped else { return }
        let frame = window.frame
        if event.type == .mouseMoved { cancelPress() }
        guard visible, frame.contains(point) else { cancelPress(); return }
        let move = event.move
        if move {
            guard event.timestamp - lastMove + 0.0005 >= moveInterval else { return }
            lastMove = event.timestamp
        }
        let up = event.type == .leftMouseUp
        defer { if up { pressed = false } }
        if event.type == .leftMouseDown { cancelPress(); pressed = true }
        guard pressed || event.type == .mouseMoved else { return }
        let x = (point.x - frame.minX) / frame.width, y = (frame.maxY - point.y) / frame.height
        if let aurora {
            if move { aurora.point(at: SIMD2(Float(x), Float(y))) }
            if event.type == .leftMouseDown { aurora.flash() }
            return
        }
        let args: [String: Any] = ["kind": move ? "mousemove" : up ? "mouseup" : "mousedown", "down": pressed && !up,
                                   "x": x, "y": y]
        view?.callAsyncJavaScript("window.lumenMouse(kind,x,y,down)", arguments: args, in: nil, in: .page, completionHandler: nil)
    }
}

extension WallpaperWeb {
    static func bridge(fps: Int, displayFPS: Int = 120, initiallyPaused: Bool = false, volume: Double = 0) -> String {
        #"""
        (() => {
          for (const key of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport'])
            Object.defineProperty(window, key, { value:undefined, configurable:false });
          // Observe the first attached canvas without requesting a context on the page's behalf.
          const canvas = window.HTMLCanvasElement?.prototype;
          const notifyGL = window.webkit?.messageHandlers?.lumenWebGL;
          if (\#(displayFPS >= 120) && canvas?.getContext && notifyGL &&
              (window.WebGLRenderingContext || window.WebGL2RenderingContext)) {
            const detect = new Proxy(canvas.getContext, {apply(fn, receiver, args) {
              const value = Reflect.apply(fn, receiver, args);
              if (value && canvas.getContext === detect) {
                const gl = args[0] === 'webgl2' || args[0] === 'webgl' || args[0] === 'experimental-webgl';
                const connected = () => {
                  if (!receiver.isConnected || canvas.getContext !== detect) return;
                  canvas.getContext = fn;
                  if (gl) notifyGL.postMessage(true);
                };
                if (receiver.isConnected) connected();
                else if (gl) queueMicrotask(connected);
              }
              return value;
            }});
            canvas.getContext = detect;
          }
          let paused = \#(initiallyPaused), audio, next = 0;
          window.wallpaperRegisterAudioListener = fn => {
            const active = typeof fn === 'function';
            if (active !== !!audio) window.webkit?.messageHandlers?.lumenSpectrum?.postMessage(active);
            audio = active ? fn : undefined;
          };
          window.lumenAudio = bands => { if (!paused && typeof audio === 'function') audio(bands) };
          window.lumenClearAudio = builtIn => { audio?.(builtIn ? [] : Array(128).fill(0)) };
          let fps = \#(fps), speed = 1, volume = \#(volume);
          let interval, deadline, lastEarly, waitForFrame;
          function resetPacing() {
            interval=1000/fps; deadline=lastEarly=-Infinity;
            waitForFrame=fps<60;
          }
          resetPacing();
          // Keep performance.now() and RAF timestamps on the same continuous clock.
          let frameTime = 0;
          const now = window.performance?.now?.bind(window.performance) ?? (() => frameTime);
          let origin = now(), elapsed = origin;
          const virtual = t => elapsed + (paused ? 0 : Math.max(0, t-origin)*speed);
          function checkpoint() { const t=now(); elapsed=virtual(t); origin=t }
          if (window.performance) {
            try { Object.defineProperty(performance,'now',{configurable:true,value:()=>virtual(now())}) } catch {}
          }
          window.lumenFPS = n => {
            // A new timeline client makes WebKit reconsider its refresh rate without starting an effect.
            if (fps<=60 && n>60) { try { new Animation() } catch {} }
            fps=n; resetPacing();
            unschedule(); pump();
            window.wallpaperPropertyListener?.applyGeneralProperties?.({fps});
          };
          const listeners = {}, mediaEvents = {};
          let mediaActive=false, progress=false;
          for (const name of ['Properties','Playback','Thumbnail','Timeline'])
            window['wallpaperRegisterMedia'+name+'Listener'] = fn => {
              listeners[name]=typeof fn==='function' ? fn : undefined;
              const active=Object.values(listeners).some(Boolean), next=!!listeners.Timeline;
              if (mediaActive!==active || progress!==next) {
                mediaActive=active; progress=next;
                if (!progress) delete mediaEvents.Timeline;
                if (!active) for (const key of Object.keys(mediaEvents)) delete mediaEvents[key];
                window.webkit?.messageHandlers?.lumenMediaDemand?.postMessage({active,progress});
              }
              if (mediaEvents[name]) listeners[name]?.({...mediaEvents[name]});
            };
          function emitMedia(name, event) {
            mediaEvents[name]=mediaActive && (name!=='Timeline' || progress) ? event : undefined;
            listeners[name]?.({...event});
          }
          window.wallpaperMediaIntegration = {PLAYBACK_STOPPED:0, PLAYBACK_PLAYING:1, PLAYBACK_PAUSED:2};
          window.lumenMedia = data => {
            if ('state' in data) {
              emitMedia('Properties',{title:data.title||'',artist:data.artist||'',albumTitle:data.album||'',albumArtist:data.albumArtist||''});
              emitMedia('Playback',{state:data.state});
              if ('thumbnail' in data || !data.state) emitMedia('Thumbnail',{...data,thumbnail:data.thumbnail||''});
            }
            emitMedia('Timeline',{position:data.position||0,duration:data.duration||0});
          };
          let listener, pendingProperties, directories, pendingDirectories, loaded=false;
          function announcePlayback() {
            if (paused) listener?.setPaused?.(true);
            listener?.applyGeneralProperties?.({fps});
          }
          function flushProperties() {
            if (pendingProperties && listener?.applyUserProperties) {
              const props=pendingProperties;
              pendingProperties=undefined;
              listener.applyUserProperties(props);
            }
            if (pendingDirectories && listener?.userDirectoryFilesAddedOrChanged) {
              pendingDirectories=false;
              for (const [key,files] of Object.entries(directories))
                listener.userDirectoryFilesAddedOrChanged(key,files);
            }
          }
          Object.defineProperty(window,'wallpaperPropertyListener',{
            configurable:true, enumerable:true, get:()=>listener,
            set(value){
              listener=value;
              if (loaded) Promise.resolve().then(()=>{ if (listener===value) announcePlayback() });
              Promise.resolve().then(flushProperties);
            }
          });
          const directoryRequests = [];
          window.wallpaperRequestRandomFileForProperty = (name,fn) => {
            if (!directories) { directoryRequests.push([name,fn]); return }
            const list=directories[name]||[];
            fn(name,list[Math.floor(Math.random()*list.length)]||'');
          };
          window.lumenDirectories = data => {
            directories=data;
            pendingDirectories=true;
            flushProperties();
            for (const args of directoryRequests.splice(0)) window.wallpaperRequestRandomFileForProperty(...args);
          };
          const gainNodes = new Set(), suspended = new WeakSet();
          function syncContext(ctx) {
            if (paused && ctx.state==='running' && !suspended.has(ctx)) {
              suspended.add(ctx);
              ctx.suspend().catch(()=>suspended.delete(ctx));
            } else if (!paused && suspended.delete(ctx) && ctx.state!=='closed') {
              ctx.resume().catch(()=>{});
            }
          }
          if (window.AudioContext && window.AudioNode) {
            const {connect, disconnect} = AudioNode.prototype, outputs = new WeakMap();
            AudioNode.prototype.connect = function(dest,...args) {
              const ctx=this.context;
              if (dest === ctx.destination && ctx instanceof AudioContext) {
                // WebKit can collect the destination wrapper while the context is still live.
                if (!outputs.has(ctx)) {
                  const gain = ctx.createGain();
                  gain.gain.value = volume;
                  connect.call(gain,dest);
                  outputs.set(ctx,gain);
                  gainNodes.add(new WeakRef(gain));
                  // A context can start asynchronously. Leave author-suspended contexts alone.
                  ctx.addEventListener('statechange',e=>syncContext(e.target));
                  syncContext(ctx);
                }
                connect.call(this,outputs.get(ctx),...args);
                return dest;
              }
              return connect.call(this,dest,...args);
            };
            AudioNode.prototype.disconnect = function(...args) {
              if (args[0]===this.context.destination && outputs.has(this.context)) args[0]=outputs.get(this.context);
              return disconnect.apply(this,args);
            };
          }
          const levels = new WeakMap(), media = new Set(), tracked = new WeakSet();
          function updateMedia(el) {
            if (!tracked.has(el)) {tracked.add(el); media.add(new WeakRef(el))}
            el.volume=el.volume;
            el.playbackRate=speed;
          }
          window.wallpaperRegisterAudioStream = el => { if (el) updateMedia(el); return el };
          if (window.HTMLMediaElement) {
            const proto = HTMLMediaElement.prototype;
            const desc = Object.getOwnPropertyDescriptor(proto,'volume');
            if (desc?.configurable) Object.defineProperty(proto,'volume',{
              configurable:true, get(){return levels.get(this) ?? 1},
              set(v){desc.set.call(this,Number(v)*volume); levels.set(this,Number(v))}
            });
            const play = proto.play;
            proto.play = function(){ updateMedia(this); return play.call(this) };
            document.addEventListener('play',e=>{
              if (e.target instanceof HTMLMediaElement) updateMedia(e.target);
            },true);
          }
          window.lumenRender = opts => {
            volume=opts.volume;
            if (opts.speed!==speed) {
              checkpoint(); speed=opts.speed;
              for (const a of document.getAnimations()) a.updatePlaybackRate(speed);
            }
            for (const ref of gainNodes) {
              const gain=ref.deref();
              if (gain) gain.gain.value=volume; else gainNodes.delete(ref);
            }
            for (const ref of media) {
              const el=ref.deref();
              if (el) updateMedia(el); else media.delete(ref);
            }
            for (const el of document.querySelectorAll('video,audio')) if (!tracked.has(el)) updateMedia(el);
            const style=document.documentElement.style;
            if (opts.brightness===1 && opts.contrast===1 && opts.saturation===1) style.removeProperty('filter');
            else style.filter='brightness('+opts.brightness+') contrast('+opts.contrast+') saturate('+opts.saturation+')';
          };
          const schedule = window.setTimeout, clear = window.clearTimeout, evaluate = window.eval, timers = new Map();
          const raf = requestAnimationFrame.bind(window), cancel = window.cancelAnimationFrame?.bind(window);
          const frames = new Map();
          let pending, wake, lead=0;
          function unschedule() {
            lead=0;
            if (wake !== undefined) { clear(wake); wake=undefined }
            if (pending !== undefined && cancel) { cancel(pending); pending=undefined }
          }
          function pump() {
            if (paused || pending !== undefined || wake !== undefined || !frames.size) return;
            // Sleep between frames only when WebKit can run faster than the target.
            const wait = waitForFrame ? deadline-now()-1-lead : 0;
            if (wait>3) {
              wake=schedule(()=>{ wake=undefined; pending=raf(draw) },wait);
            } else pending=raf(draw);
          }
          function draw(time) {
            pending=undefined;
            if (paused || !frames.size) return;
            if (fps < \#(displayFPS > 0 ? displayFPS : 120)) {
              if (time+2+lead<deadline) {
                // A single early callback can be jitter. At 120 Hz, 90 FPS skips every fourth tick.
                if (time-lastEarly<4*interval) waitForFrame=true;
                lastEarly=time; pump(); return;
              }
              deadline=(time-deadline<interval ? deadline : time)+interval;
            }
            lead=0; frameTime=time;
            const timestamp=virtual(time);
            const end=next;
            for (const [id, fn] of frames) {
              if (id>end) break;
              frames.delete(id);
              try { fn(timestamp) } catch {}
            }
          }
          window.requestAnimationFrame = fn => { frames.set(++next, fn); pump(); return next };
          window.cancelAnimationFrame = id => { if (frames.delete(id) && !frames.size) unschedule() };
          const arm = (id,t) => {
            if (paused) return;
            t.end=now()+t.wait;
            t.native=schedule(() => {
              if (t.repeat) { t.wait=t.ms; arm(id,t) } else timers.delete(id);
              t.fn.apply(window,t.args);
            },t.wait);
          };
          const add = (repeat,fn,ms=0,...args) => {
            const delay = Math.max(0,Number(ms)||0);
            if (typeof fn !== 'function') { const code=String(fn); fn=()=>evaluate(code) }
            const id=++next,t={fn,repeat,args,ms:delay,wait:delay};
            timers.set(id,t); arm(id,t); return id;
          };
          window.setTimeout=add.bind(null,false);
          window.setInterval=add.bind(null,true);
          window.clearTimeout=window.clearInterval=id=>{ const t=timers.get(id); if (t) clear(t.native); timers.delete(id) };
          function syncAnimation(a) {
            if (paused && a.playState === 'running') { a.pause(); a.lumenPaused = true }
            else if (!paused && a.lumenPaused) { a.play(); delete a.lumenPaused }
          }
          // Effects created by property changes can start after the pause snapshot.
          function newAnimation(a) {
            if (speed!==1) a.updatePlaybackRate(speed);
            if (paused) syncAnimation(a);
          }
          for (const event of ['animationstart','transitionrun']) addEventListener(event,e=>{
            if (!paused && speed===1) return;
            for (const a of e.target.getAnimations?.() ?? []) {
              if (a.animationName===e.animationName && a.transitionProperty===e.propertyName) newAnimation(a);
            }
          },true);
          if (window.Element?.prototype.animate) {
            const animate = Element.prototype.animate;
            Element.prototype.animate = function(...args) {
              const a=animate.apply(this,args);
              newAnimation(a);
              return a;
            };
          }
          window.lumenPause = value => {
            if (paused===value) return;
            checkpoint();
            paused = value; resetPacing();
            if (paused) unschedule(); else pump();
            for (const ref of gainNodes) {
              const gain=ref.deref();
              if (gain) syncContext(gain.context); else gainNodes.delete(ref);
            }
            for (const [id,t] of timers) {
              if (paused) { clear(t.native); t.wait=Math.max(0,t.end-now()) }
              else arm(id,t);
            }
            for (const a of document.getAnimations()) syncAnimation(a);
            window.wallpaperPropertyListener?.setPaused?.(value);
          };
          let held;
          window.lumenMouse = (kind,u,v,down) => {
            let x = u*innerWidth, y = v*innerHeight, el;
            const cancel = kind === 'cancel';
            if (cancel) {
              if (!held) return;
              ({x,y,el}=held);
              kind = 'mouseup';
            } else el = document.elementFromPoint(x,y) || document.body;
            const click = kind === 'mouseup' && !cancel && held?.el === el;
            if (kind === 'mousedown') held = {x,y,el};
            if (kind === 'mouseup') held = undefined;
            const data = {clientX:x,clientY:y,buttons:down?1:0,view:window,bubbles:true,cancelable:true};
            el.dispatchEvent(new PointerEvent(kind.replace('mouse','pointer'), {...data,pointerType:'mouse',isPrimary:true}));
            el.dispatchEvent(new MouseEvent(kind,data));
            if (click) el.dispatchEvent(new MouseEvent('click',data));
            if (wake!==undefined && !lead && !cancel && kind!=='mousemove') {
              // Leave room for a quick release so the press cannot force a frame between the two calls.
              const advance=Math.min(fps<20 ? 3 : 150/fps,deadline-now()-6);
              if (advance<=0) return;
              unschedule();
              lead=advance;
              pump();
            }
          };
          // Share the first read so edits during loading cannot be overwritten by late defaults.
          let definitions;
          window.lumenProperties = async values => {
            const initial = !definitions;
            definitions ??= fetch('/project.json').then(r => r.json()).then(p => p.general?.properties || {}).catch(() => ({}));
            const declared = await definitions;
            const edits = Object.fromEntries(Object.entries(values)
              .filter(([key]) => Object.hasOwn(declared, key))
              .map(([key,value]) => [key, {...declared[key], value}]));
            if (initial || Object.keys(edits).length) {
              pendingProperties = {...pendingProperties, ...(initial ? declared : {}), ...edits};
              flushProperties();
            }
          };
          addEventListener('load', () => {
            loaded=true;
            if (paused) for (const a of document.getAnimations()) syncAnimation(a);
            announcePlayback();
          });
        })()
        """#
    }

    static let aurora = #"""
    <!doctype html><html lang="zh-CN"><meta charset="utf-8">
    <style>
    *{margin:0}body{overflow:hidden;color:#efffff;font-family:-apple-system,sans-serif;
      background:radial-gradient(ellipse 70% 80% at 62% 80%,#427684 0%,#1e3855 38%,#081630 76%,#050d1d 100%)}
    canvas{width:100vw;height:100vh;display:block}
    section{pointer-events:none;position:fixed;top:24%;width:100%;text-align:center;text-shadow:0 1px 32px #06162f9a}
    time{display:block;font-size:clamp(78px,14vmin,216px);font-weight:200;font-variant-numeric:tabular-nums;letter-spacing:-.05em}
    p{font-size:clamp(14px,1.75vmin,27px);letter-spacing:.19em;font-weight:500}
    #weather{letter-spacing:.08em;font-size:clamp(13px,1.55vmin,23px);font-weight:400;opacity:.87;margin-top:1.8vmin}
    </style>
    <canvas></canvas><section><p id="date"></p><time></time><p id="weather"></p>
    <small id="permission" hidden>请允许 Lumen 采集系统音频，或关闭音乐频谱</small></section>
    <script>
    const canvas = document.querySelector('canvas'), ctx = canvas.getContext('2d');
    const date = document.querySelector('#date'), clock = document.querySelector('time');
    const fmt = new Intl.DateTimeFormat('zh-CN',{month:'long',day:'numeric',weekday:'long'});
    const still = matchMedia('(prefers-reduced-motion: reduce)');
    const stars = Array.from({length:260},()=>[Math.random(),Math.random()*.78,Math.random()**2]);
    const ribbons=['30,226,169','43,153,247','139,72,247'].map(rgb=>{
      const strip=document.createElement('canvas'), c=strip.getContext('2d');
      strip.width=1; strip.height=256;
      const gradient=c.createLinearGradient(0,0,0,256);
      for(const [p,a] of [[0,0],[.48,.13],[.7,.45],[.79,.91],[.81,.42],[.87,.08],[1,0]])
        gradient.addColorStop(p,'rgba('+rgb+','+a+')');
      c.fillStyle=gradient;c.fillRect(0,0,1,256);return strip;
    });
    let w,h,prev,phase=0,minute=-1,px=.5,py=.5,mx=.5,my=.5,pulse=0,levels=[];
    window.wallpaperPropertyListener = { setPaused: () => { prev=undefined } };
    function resize(){
      const scale=Math.min(1.5,devicePixelRatio,1920/innerWidth);
      w=canvas.width=Math.round(innerWidth*scale); h=canvas.height=Math.round(innerHeight*scale);
    }
    resize(); onresize=resize;
    onmousemove=e=>{mx=e.clientX/innerWidth;my=e.clientY/innerHeight};
    onmousedown=()=>pulse=1;
    wallpaperRegisterAudioListener(a=>levels=a.length ? Array.from({length:64},(_,i)=>(a[i]+a[64+i])*.5) : []);
    function paint(ms){
      if (still.matches) setTimeout(()=>paint(performance.now()),1000);
      else requestAnimationFrame(paint); // The host already limits animation frames.
      const dt=ms-(prev??ms), steps=still.matches?1:dt/50, ease=1-.91**steps;
      prev=ms;
      if (!still.matches) phase+=dt/4100;
      const t=phase, d=new Date();
      if (minute!==Math.floor(d/60000)) {
        minute=Math.floor(d/60000);date.textContent=fmt.format(d).replace('星期','　星期');
        clock.textContent=[d.getHours(),d.getMinutes()].map(v=>('0'+v).slice(-2)).join(':');
      }
      px+=(mx-px)*ease;py+=(my-py)*ease;pulse*=.92**steps;
      ctx.clearRect(0,0,w,h);
      ctx.fillStyle='#defaff';
      for (const [x,y,r] of stars){
        ctx.globalAlpha=(.3+r*.46)*(.77+.23*Math.sin(x*128+t*3));
        ctx.fillRect(w*x,h*y,1+r*1.6,1+r*1.6);
      }
      ctx.globalCompositeOperation='lighter';
      for(let k=0;k<3;k++){
        for(let j=0;j<w;j+=2){
          const u=j/w,s=u*6+t*.42+k*1.2+px;
          const ripple=.062*Math.cos(s*2.1+t)+.024*Math.sin(s*4+py*3+t);
          const a=levels[Math.min(63,Math.floor(Math.abs(2*u-1)*64))]||0;
          const y=.57+.052*k+.087*Math.sin(s)+ripple-.022*a+.1*(py-.5);
          const height=h*(.42+.11*Math.sin(s*3)+.025*Math.sin(s*46)+.15*a);
          const ray=.76+.12*Math.sin(s*30+t)+.1*Math.cos(s*81+t);
          ctx.globalAlpha=ray*(.39+.22*Math.sin(s*2-t)+pulse*.32);
          ctx.drawImage(ribbons[k],j,y*h-.8*height,2,height);
        }
      }
      ctx.globalCompositeOperation='source-over';ctx.globalAlpha=1;
      for(let k=0;k<3;k++){
        ctx.fillStyle=['#112b43','#0b1b32','#050f21'][k];ctx.beginPath();ctx.moveTo(0,h);
        for(let j=0;j<=420;j++){
          const x=j/420,s=x*12+k*5+(px-.5)*(k+1)*.12;
          const edge=.78+k*.075+.055*Math.sin(s)+.024*Math.sin(s*2.22)+.011*Math.cos(s*5.4)+.004*Math.sin(27*s);
          ctx.lineTo(x*w,h*edge);
        }
        ctx.lineTo(w,h);ctx.fill();
      }
      if(levels.length){
        ctx.fillStyle='#a4fff1';
        levels.forEach((v,i)=>ctx.fillRect(w*.5+(i-32)*h*.006,h*.922,h*.002,-h*(.002+v*.058)));
      }
    }
    paint(0);
    </script></html>
    """#
}
