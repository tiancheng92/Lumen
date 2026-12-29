import CoreAudio
import Foundation
import JavaScriptCore

@MainActor func wallpaperWebTests() async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
    let project = folder.appending(path: "网页 壁纸")
    try files.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: folder) }
    let entry = project.appending(path: "入口 文件.html")
    let outside = folder.appending(path: "private.html")
    let page = Data("<html>test</html>".utf8)
    try page.write(to: entry)
    try page.write(to: outside)
    try files.createSymbolicLink(at: project.appending(path: "link.js"), withDestinationURL: outside)
    let assets = try WallpaperAssets(file: entry, root: project)
    let root = assets.root!
    let (file, response) = try WallpaperAssets.openFile(assets.entry, root: root)
    let content = try file.readToEnd()
    precondition(content == page && response.statusCode == 200 && response.mimeType == "text/html")
    let empty = try file.readWallpaperBytes(0)
    precondition(empty.isEmpty)
    do { _ = try file.readWallpaperBytes(1); preconditionFailure("Unexpected bytes past EOF") }
    catch CocoaError.fileReadCorruptFile {}
    precondition(response.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    precondition((try? WallpaperAssets(file: outside, root: project)) == nil)
    precondition((try? WallpaperAssets.openFile(entry, root: root)) == nil)
    precondition((try? WallpaperAssets.openFile(assets.entry, root: root, limit: page.count - 1)) == nil)
    for path in ["link.js", "%2e%2e/private.html", "%2E%2E%2fprivate.html", "x%00.js", ".config.js"] {
        let url = URL(string: "lumen-wallpaper://local/" + path)!
        precondition((try? WallpaperAssets.openFile(url, root: root)) == nil)
    }
    for (header, bytes) in [("bytes=0-1", 0..<2), ("bytes=6-", 6..<page.count),
                            ("bytes=-3", (page.count - 3)..<page.count), ("bytes=6-500", 6..<page.count)] {
        let (part, headers) = try WallpaperAssets.openFile(assets.entry, root: root, range: header)
        let data = try part.read(upToCount: Int(headers.expectedContentLength))
        precondition(headers.statusCode == 206 && data == page[bytes])
        precondition(headers.value(forHTTPHeaderField: "Content-Range") == "bytes \(bytes.lowerBound)-\(bytes.upperBound - 1)/\(page.count)")
    }
    for header in ["bytes=99-", "bytes=-0", "bytes=5-3", "bytes=0-0,5-", "bytes=0-9999999999999999999999999"] {
        let (_, headers) = try WallpaperAssets.openFile(assets.entry, root: root, range: header)
        precondition(headers.statusCode == 416 && headers.expectedContentLength == 0)
        precondition(headers.value(forHTTPHeaderField: "Content-Range") == "bytes */\(page.count)")
    }
    let fixture = project.appending(path: "texture.bin")
    try Data(repeating: 42, count: (512 << 10) + 7).write(to: fixture)
    let source = assets.entry.deletingLastPathComponent().appending(path: "texture.bin")
    var sizes: [Int] = []
    try await WallpaperAssets.stream(source, root: root, range: nil, head: false,
                                      response: { precondition($0.statusCode == 200) }, chunk: { sizes.append($0.count) })
    precondition(sizes == [256 << 10, 256 << 10, 7])
    let cancelled = Task {
        try await WallpaperAssets.stream(source, root: root, range: nil, head: false, response: { _ in }, chunk: { data in
            sizes.append(data.count)
            withUnsafeCurrentTask { $0?.cancel() }
        })
    }
    do { try await cancelled.value; preconditionFailure("读取应在首块后取消") } catch is CancellationError {}
    precondition(sizes.count == 4)
    let script = source.deletingLastPathComponent().appending(path: "plain.js")
    try files.copyItem(at: fixture, to: project.appending(path: "plain.js"))
    sizes.removeAll()
    try await WallpaperAssets.stream(script, root: root, range: nil, head: false,
                                     response: { precondition($0.expectedContentLength == (512 << 10) + 7) },
                                     chunk: { sizes.append($0.count) })
    precondition(sizes == [256 << 10, 256 << 10, 7])
    try await WallpaperAssets.stream(script, root: root, range: nil, head: true,
                                     response: { precondition($0.expectedContentLength == (512 << 10) + 7) },
                                     chunk: { _ in preconditionFailure("HEAD must not return script bytes") })
    for url in [script, source] {
        let stopped = Task {
            try await WallpaperAssets.stream(url, root: root, range: nil, head: false, response: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }, chunk: { _ in preconditionFailure("Cancelled while receiving headers") })
        }
        do { try await stopped.value; preconditionFailure("Expected cancellation") } catch is CancellationError {}
    }
    var replies = [Int]()
    for range in ["bytes=262142-262149", "bytes=999999-"] {
        try await WallpaperAssets.stream(source, root: root, range: range, head: false, response: { replies.append($0.statusCode) },
                                          chunk: { replies.append($0.count) })
    }
    precondition(replies == [206, 8, 416])
    for ext in ["ogg", "webm", "hdr", "ktx2", "moc3", "atlas", "skel", "xml", "txt", "dds", "glb", "bin"] {
        let name = "asset." + ext
        try page.write(to: project.appending(path: name))
        let url = assets.entry.deletingLastPathComponent().appending(path: name)
        let (_, full) = try WallpaperAssets.openFile(url, root: root)
        precondition(full.statusCode == 200 && full.mimeType != nil)
        if ext == "dds" { precondition(full.value(forHTTPHeaderField: "Cache-Control") == "private, max-age=300") }
        if ["ogg", "webm", "glb", "bin"].contains(ext) {
            let (_, streamed) = try WallpaperAssets.openFile(url, root: root, limit: 4)
            precondition(streamed.statusCode == 200 && streamed.expectedContentLength == page.count)
            precondition(streamed.value(forHTTPHeaderField: "Cache-Control") == "no-store")
            let (media, headers) = try WallpaperAssets.openFile(url, root: root, range: "bytes=6-", limit: 4)
            let bytes = try media.read(upToCount: Int(headers.expectedContentLength))
            precondition(headers.statusCode == 206 && headers.expectedContentLength == 4 && bytes == page[6..<10])
            precondition(headers.value(forHTTPHeaderField: "Content-Range") == "bytes 6-9/\(page.count)")
        } else {
            precondition((try? WallpaperAssets.openFile(url, root: root, limit: 4)) == nil)
            precondition((try? WallpaperAssets.openFile(url, root: root, range: "bytes=0-1", limit: 4)) == nil)
        }
    }
    try await webResources(folder.resolvingSymlinksInPath(), entry: assets.entry, root: root, page: page)
    webPlayback()
    precondition(WallpaperWeb.mouseInterval(fps: 120, native: true) == 1.0 / 60)
    precondition(WallpaperWeb.mouseInterval(fps: 30, native: true) == 1.0 / 30)
    precondition(WallpaperWeb.mouseInterval(fps: 120, native: false) == 1.0 / 24)
    precondition(WallpaperWeb.frameCommitOrder(fps: 120, primaryFPS: 60, webGL: false) == 0)
    precondition(WallpaperWeb.frameCommitOrder(fps: 90, primaryFPS: 60, webGL: true) == 0)
    precondition(WallpaperWeb.frameCommitOrder(fps: 60, primaryFPS: 60, webGL: true) == nil)
    precondition(WallpaperWeb.frameCommitOrder(fps: 120, primaryFPS: 120, webGL: false) == nil)
    precondition(WallpaperWeb.frameCommitOrder(fps: 120, primaryFPS: 0, webGL: true) == nil)
    precondition(WallpaperWeb.frameCommitOrder(fps: 90, primaryFPS: 120, webGL: true) == nil)
    precondition(WallpaperWeb.frameCommitOrder(fps: 120, primaryFPS: 120, webGL: true) == .max)
    for (kind, screen, attachLater, expected) in [("webgl2", 120, false, 1), ("webgl", 120, false, 1),
                                                  ("experimental-webgl", 120, false, 1), ("2d", 120, false, 0),
                                                  ("webgl2", 60, false, 0), ("webgl", 120, true, 1)] {
        let page = JSContext()!
        page.evaluateScript("""
            var window=this, document={getAnimations:()=>[]}, requestAnimationFrame=fn=>1, addEventListener=()=>{};
            var reports=0, webkit={messageHandlers:{lumenWebGL:{postMessage:flag=>{if(flag)reports++}}}};
            var pending, queueMicrotask=fn=>{pending=fn};
            function HTMLCanvasElement() {}
            function WebGL2RenderingContext() {}
            const attributes={}, output={}, view=new HTMLCanvasElement();
            const original=HTMLCanvasElement.prototype.getContext=function(type,options) {
              if (this!==view || options!==attributes) throw Error();
              return type==='unsupported' ? null : output;
            };
            """)
        page.evaluateScript(WallpaperWeb.bridge(fps: 60, displayFPS: screen))
        let detected = page.evaluateScript("""
            view.getContext('webgl2',attributes);
            pending?.();
            pending=undefined;
            view.isConnected=!\(attachLater);
            const ok=view.getContext('unsupported',attributes)===null && reports===0 &&
              view.getContext('\(kind)',attributes)===output;
            view.isConnected=true;
            pending?.();
            ok && view.getContext===original && view.getContext('webgl2',attributes)===output && reports===\(expected)
            """)
        precondition(page.exception == nil && detected?.toBool() == true)
    }
    let blocker = WallpaperWeb.Blocker(number: 8, bounds: CGRect(x: 10, y: 10, width: 60, height: 50))
    precondition(blocker.matches(8, at: CGPoint(x: 40, y: 25)))
    precondition(!blocker.matches(0, at: CGPoint(x: 40, y: 25)))
    precondition(!blocker.matches(9, at: CGPoint(x: 40, y: 25)))
    precondition(!blocker.matches(8, at: CGPoint(x: 75, y: 25)))

    let context = JSContext()!
    context.evaluateScript("var window=this, document={getAnimations:()=>[]}, requestAnimationFrame=fn=>1, addEventListener=(key,fn)=>window[key]=fn")
    context.evaluateScript("const changes=[]; window.webkit={messageHandlers:{lumenSpectrum:{postMessage: b=>changes.push(b)}}}")
    context.evaluateScript(WallpaperWeb.bridge(fps: 120))
    precondition(context.exception == nil)
    let fps = context.evaluateScript("let hz; window.wallpaperPropertyListener={applyGeneralProperties:p=>hz=p.fps}; load(); hz")
    precondition(fps?.toInt32() == 120 && context.exception == nil)
    let saved: [String: WallpaperValue] = ["wind": .number(0.5), "rain": .bool(false), "title": .string("a'b"), "stale": .bool(true)]
    context.setObject(saved.mapValues(\.raw), forKeyedSubscript: "saved" as NSString)
    context.evaluateScript("""
        const updates = [];
        let finish, reads = 0;
        window.fetch = () => new Promise(resolve => { reads++; finish = resolve });
        wallpaperPropertyListener.applyUserProperties = props => updates.push(props);
        lumenProperties(saved);
        lumenProperties({wind: 0});
        finish({json: () => ({general: {properties: {
          wind: {type:'slider', value:1, min:0}, rain: {value:true}, title: {value:''}, untouched: {value:42}
        }}})});
        """)
    context.evaluateScript("lumenProperties({wind: 1})")
    let applied = context.evaluateScript("""
        reads === 1 && updates.length === 3 &&
        updates[0].wind.value === 0.5 && updates[0].wind.min === 0 &&
        updates[0].rain.value === false && updates[0].title.value === "a'b" &&
        updates[0].untouched.value === 42 && !('stale' in updates[0]) &&
        Object.keys(updates[1]).join() === 'wind' && updates[1].wind.value === 0 &&
        updates[2].wind.type === 'slider' && updates[2].wind.value === 1
        """)
    precondition(applied?.toBool() == true && context.exception == nil)
    let count = context.evaluateScript("""
        let sum=0;
        wallpaperRegisterAudioListener(a=>sum+=a[0]);
        lumenAudio([1]); lumenPause(true); lumenAudio([4]); lumenPause(false); lumenAudio([2]);
        sum
        """)
    precondition(count?.toInt32() == 3 && context.exception == nil)
    let register = WallpaperWeb.aurora.split(separator: "\n").first { $0.contains("wallpaperRegisterAudioListener") }!
    let frame = context.evaluateScript("""
        let levels = []; \(register)
        lumenAudio(Array(64).fill(1).concat(Array(64).fill(0)));
        levels.length === 64 && levels.every(v => v === 0.5)
        """)
    precondition(frame?.toBool() == true && context.exception == nil)
    let toggled = context.evaluateScript("""
        lumenClearAudio(true);
        wallpaperRegisterAudioListener(null);
        wallpaperRegisterAudioListener(a=>sum=a.length);
        lumenClearAudio(false);
        levels.length === 0 && sum === 128 && changes.join(',') === 'true,false,true'
        """)
    precondition(toggled?.toBool() == true && context.exception == nil)

    let released = context.evaluateScript("""
        const events=[];
        class MouseEvent { constructor(type,init){ this.type=type; this.buttons=init.buttons } }
        class PointerEvent extends MouseEvent {}
        const target={dispatchEvent:e=>events.push(e.type+e.buttons)};
        document.elementFromPoint=()=>target;
        window.innerWidth=100; window.innerHeight=100;
        lumenMouse('mousedown',0.4,0.4,true); lumenMouse('cancel'); lumenMouse('cancel');
        lumenMouse('mousedown',0.2,0.2,true); lumenMouse('mouseup',0.2,0.2,false);
        events.join(',') === 'pointerdown1,mousedown1,pointerup0,mouseup0,pointerdown1,mousedown1,pointerup0,mouseup0,click0'
        """)
    precondition(released?.toBool() == true && context.exception == nil)
    let paused = JSContext()!
    paused.evaluateScript("""
        var calls=0, window=this, document={getAnimations:()=>[]}, addEventListener=()=>{};
        var requestAnimationFrame=()=>++calls, setTimeout=()=>++calls, clearTimeout=()=>{};
        """)
    paused.evaluateScript(WallpaperWeb.bridge(fps: 60, initiallyPaused: true))
    paused.evaluateScript("requestAnimationFrame(()=>{}); setTimeout(()=>{},50)")
    precondition(paused.evaluateScript("calls")?.toInt32() == 0 && paused.exception == nil)
    precondition(paused.evaluateScript("lumenPause(false); calls")?.toInt32() == 2 && paused.exception == nil)

    var buffers = SpectrumInput.Buffers(), captured = SpectrumInput.Samples()
    let now = ContinuousClock.now
    buffers.latest.left[0] = 1
    buffers.updated = now
    precondition(buffers.read(into: &captured, since: nil, now: now) == now && captured.left[0] == 1)
    precondition(buffers.read(into: &captured, since: now, now: now) == now && captured.left[0] == 1)
    buffers.latest.left[0] = 2
    for _ in 0..<3 {
        precondition(buffers.read(into: &captured, since: nil, now: now + .milliseconds(200)) == nil)
        precondition(captured.left[0] == 1 && buffers.latest.left[0] == 2)
    }

    buffers.writing.count = 42
    precondition(!buffers.arm(after: nil, now: now))
    precondition(buffers.arm(after: now, now: now))
    buffers.reset()
    precondition(!buffers.waiting && buffers.writing.count == 0 && buffers.read(into: &captured, since: nil, now: now) == nil)
    let input = SpectrumInput()
    func push(right: Float) {
        var data = [Float](repeating: 0, count: 2048)
        data[1] = right
        data.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            input.push(&list)
        }
    }
    precondition(input.samples.withLock { $0.arm(after: nil) })
    push(right: 0)
    push(right: 0)
    precondition(input.samples.withLock { $0.waiting && $0.updated != nil })
    push(right: 0.5)
    precondition(input.samples.withLock { $0.waiting })
    push(right: 0)
    precondition(input.samples.withLock { !$0.waiting && $0.latest.right[0] == 0.5 })
    // Re-arm on the very next silent window, even during the device's one-second grace period.
    push(right: 0)
    push(right: 0)
    let quietStamp = input.samples.withLock { $0.updated }
    precondition(input.samples.withLock { $0.arm(after: quietStamp) })
    push(right: 0)
    push(right: 0.25)
    precondition(input.samples.withLock { !$0.waiting && !$0.arm(after: quietStamp) })
    if #available(macOS 14.2, *) {
        var retry = WallpaperSpectrum.FilterRetry()
        var attempt = now
        for delay in [1, 2, 4, 8, 16, 30, 30] {
            retry.failed(for: [2], retainingTap: false, now: attempt)
            attempt += .seconds(delay)
            precondition(retry.unavailable == (delay > 1))
            precondition(!retry.ready(for: [2], now: attempt - .milliseconds(1)))
            precondition(retry.ready(for: [2], now: attempt))
        }
        precondition(retry.ready(for: [3], now: attempt - .seconds(15)))
        retry.failed(for: [3], retainingTap: false, now: attempt)
        precondition(retry.deadline == attempt + .seconds(1) && retry.unavailable)
        retry = .init()
        for _ in 0..<2 { retry.failed(for: [], retainingTap: true, now: attempt) }
        precondition(!retry.unavailable)
        let zero = [Float](repeating: 0, count: 2048)
        let signal = (0..<2048).map { Float(0.5 * sin(Double($0) * .pi * 200 / 2048)) }
        let spectrum = WallpaperSpectrum.shared
        WallpaperSpectrum.excludeScenes([60004])
        WallpaperSpectrum.excludeScenes([])
        WallpaperSpectrum.excludeScenes([0, -1, getpid(), 60001, 60002, 60003])
        let ids = WallpaperSpectrum.sceneObjects { pid in
            precondition(pid > 0 && pid != getpid())
            return pid == 60001 ? 0 : UInt32(pid - 60000)
        }
        precondition(ids == [2, 3])
        WallpaperSpectrum.excludeScenes([])
        precondition(WallpaperSpectrum.sceneObjects { _ in 1 }.isEmpty)
        let bands = await spectrum.stereo(signal, zero)
        precondition(bands.count == 128 && abs((bands.max() ?? 0) - 0.89966) < 0.001)
        precondition(bands.suffix(64).allSatisfy { $0 == 0 })
        let swapped = await spectrum.stereo(zero, signal)
        precondition(bands.prefix(64).elementsEqual(swapped.suffix(64)))
        let silent = await spectrum.stereo(zero, zero)
        precondition(silent.count == 128 && silent.allSatisfy { $0 == 0 })
        let mono = await spectrum.stereo(signal, signal, mono: true)
        let inverted = await spectrum.stereo(signal, signal.map { -$0 }, mono: true)
        let nearlyInverted = await spectrum.stereo(signal, signal.map { 1.5e-6 - $0 }, mono: true)
        precondition(bands.prefix(64).elementsEqual(mono) && mono == inverted && mono == nearlyInverted)
        let quiet = await spectrum.stereo(zero, zero, mono: true)
        let invalid = await spectrum.stereo([], signal, mono: true)
        precondition(quiet == Array(repeating: 0, count: 64) && invalid == quiet)
        await spectrum.end()
    }
}

@MainActor private func webResources(_ folder: URL, entry: URL, root: String, page: Data) async throws {
    let fm = FileManager.default
    let overlay = folder.appending(path: "overlay"), media = folder.appending(path: "media")
    for dir in [overlay, media] { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
    let alias = folder.appending(path: "alias")
    try fm.createSymbolicLink(at: alias, withDestinationURL: overlay)
    let invalid = WallpaperRenderOptions(overlays: ["/", "relative", alias.path, overlay.path, overlay.path])
    precondition(invalid.overlayRoots.map { URL(fileURLWithPath: $0).standardizedFileURL.path } == [overlay.path])
    let rejected = try? await WallpaperWebResources.prepare(invalid, fields: [], values: [:])
    precondition(rejected == nil)
    let unknown = Data("""
        /* different runtime */
          const WL = window.WallpaperLayout;
            app = new Application({
              view: document.getElementById("canvas"),
              transparent: true,
              autoStart: true,
              resizeTo: window,
              antialias: true
            });
        """.utf8)
    precondition(WallpaperWebResources.adaptLive2D(unknown) == nil)
    try unknown.write(to: overlay.appending(path: "main.js"))
    try unknown.write(to: overlay.appending(path: entry.lastPathComponent))
    try unknown.write(to: overlay.appending(path: "project.json"))
    let picture = folder.appending(path: "选中的 #1.png")
    try page.write(to: picture)
    try page.write(to: folder.appending(path: "private.png"))
    try page.write(to: media.appending(path: "sample.mp3"))
    try page.write(to: media.appending(path: ".hidden.png"))
    try page.write(to: media.appending(path: "blocked.js"))
    try fm.createSymbolicLink(at: media.appending(path: "alias.png"), withDestinationURL: picture)
    let properties = WallpaperProperty.parse(Data(#"""
        {"general":{"properties":{"file":{"type":"file"},"dir":{"type":"directory"},"app":{"type":"usershortcut","value":"/bad"},
        "bad":{"type":"scenetexture","value":"..\\hidden.png"},
        "tint":{"type":"color","value":"1 0 0","condition":"!(quiet || level.value < 2) && (type == 'a b' || active)"}}}}
        """#.utf8))
    precondition(properties.count == 4 && properties.first { $0.id == "app" }?.initial == .string(""))
    let tint = properties.first { $0.id == "tint" }!
    var values: [String: WallpaperValue] = ["level": .number(2), "type": .string("a b"), "quiet": .bool(false), "active": .bool(false)]
    precondition(tint.visible(in: values))
    values["level"] = .number(1)
    precondition(!tint.visible(in: values))
    let resources = try await WallpaperWebResources.prepare(.init(overlays: [overlay.path]), fields: properties,
        values: ["file": .string(picture.path), "dir": .string(media.path), "app": .string(picture.path)])
    guard case .string(let mapped) = resources.properties["file"], let link = URL(string: mapped),
          let files = resources.directories["dir"] else { preconditionFailure("Missing media mapping") }
    precondition(!mapped.contains(folder.lastPathComponent) && link.lastPathComponent == picture.lastPathComponent)
    precondition(resources.properties["app"] == nil && files.count == 1 && files[0].hasSuffix("/sample.mp3"))
    let base = entry.deletingLastPathComponent()
    precondition((try? resources.open(base.appending(path: "project.json"), root: root, range: nil)) == nil)
    for url in [entry, link, URL(string: files[0])!] {
        let (file, response) = try resources.open(url, root: root, range: nil)
        let bytes = try file.readToEnd()
        precondition(bytes == page && response.url == url)
    }
    for blocked in [link.deletingLastPathComponent().appending(path: "private.png"),
                    URL(string: mapped.replacingOccurrences(of: "://local", with: "://other"))!, picture] {
        precondition((try? resources.open(blocked, root: root, range: nil)) == nil)
    }
    try fm.removeItem(at: picture)
    try fm.createSymbolicLink(at: picture, withDestinationURL: folder.appending(path: "private.png"))
    precondition((try? resources.open(link, root: root, range: nil)) == nil)
    var result = Data()
    try await WallpaperAssets.stream(base.appending(path: "main.js"), root: root, range: nil, head: false,
        resources: resources, response: { precondition($0.expectedContentLength == unknown.count) },
        chunk: { result.append($0) })
    precondition(result == unknown)
}

@MainActor private func webPlayback() {
    let setup = """
        var window=this, clock=0, performance={now:()=>clock}, queue=new Map(), rafID=0;
        var requestAnimationFrame=fn=>{queue.set(++rafID,fn);return rafID}, cancelAnimationFrame=id=>queue.delete(id);
        var addEventListener=(key,fn)=>window[key]=fn, document={getAnimations:()=>[],querySelectorAll:()=>[],addEventListener:()=>{},
            documentElement:{style:{removeProperty(){}}}};
        var Effect=class {playState='running';pause(){this.playState='paused'} play(){this.playState='running'}
            updatePlaybackRate(rate){this.rate=rate}};
        var Element=class {animate(){return new Effect()}};
        var fetch=async()=>({json:()=>({general:{properties:{size:{value:1},color:{value:'cyan'}}}})});
        var HTMLMediaElement=class {set volume(v){this.actual=v} get volume(){return this.actual} play(){}};
        var AudioNode=class {constructor(context){this.context=context} connect(d){this.link=d;return d}
            disconnect(d){if(this.link!==d)throw Error('wrong output');this.link=null}};
        var AudioContext=class {destination={};state='running';resumes=0;
            addEventListener(name,fn){this[name]=fn}
            async suspend(){this.state='suspended'} async resume(){this.resumes++;this.state='running'}
            createGain(){return Object.assign(new AudioNode(this),{gain:{}})}};
        var timers=new Map(), nextTimer=0, delay, due;
        var setTimeout=(fn,ms)=>{delay=ms;due=clock+ms;timers.set(++nextTimer,fn);return nextTimer}, clearTimeout=id=>timers.delete(id);
        """
    let initial = JSContext()!
    initial.evaluateScript(setup)
    initial.evaluateScript(WallpaperWeb.bridge(fps: 60, initiallyPaused: true))
    initial.evaluateScript("""
        lumenFPS(24); load();
        const events=[];
        wallpaperPropertyListener={applyGeneralProperties:p=>events.push(p.fps),setPaused:v=>events.push(v)};
        lumenRender({speed:2,volume:0,brightness:1,contrast:1,saturation:1});
        const css=new Effect(), transition=new Effect(), manual=new Effect(), web=new Element().animate();
        css.animationName=manual.animationName='pulse'; transition.transitionProperty='opacity';
        manual.pause();
        animationstart({animationName:'pulse',target:{getAnimations:()=>[css,manual]}});
        transitionrun({propertyName:'opacity',target:{getAnimations:()=>[transition]}});
        document.getAnimations=()=>[css,transition,manual,web];
        """)
    precondition(initial.evaluateScript("""
        events.join() === 'true,24' && document.getAnimations().every(a=>a.playState==='paused' && a.rate===2)
        """)?.toBool() == true && initial.exception == nil)
    let starting = initial.evaluateScript("""
        const ctx=new AudioContext(); ctx.state='suspended';
        const first=new AudioNode(ctx), second=new AudioNode(ctx);
        first.connect(ctx.destination);
        ctx.destination={}; second.connect(ctx.destination);
        ctx.state='running'; ctx.statechange({target:ctx});
        const quiet=ctx.state==='suspended';
        lumenPause(false);
        first.link===second.link && quiet && ctx.state==='running' && ctx.resumes===1 &&
        events.join()==='true,24,false' && manual.playState==='paused' &&
        [css,transition,web].every(a=>a.playState==='running')
        """)
    precondition(starting?.toBool() == true && initial.exception == nil)
    precondition(initial.evaluateScript("""
        web.updatePlaybackRate(0.5);
        animationstart({animationName:'pulse',target:{getAnimations:()=>[css,web]}});
        lumenRender({speed:2,volume:0,brightness:1.2,contrast:1,saturation:1});
        web.rate===0.5
        """)?.toBool() == true && initial.exception == nil)
    precondition(initial.evaluateScript("""
        Date.now=()=>0; setTimeout(()=>{},100);
        clock=35; Date.now=()=>60000; lumenPause(true);
        clock=900; lumenPause(false);
        delay===65 && timers.size===1
        """)?.toBool() == true && initial.exception == nil)
    let js = JSContext()!
    js.evaluateScript(setup)
    js.evaluateScript(WallpaperWeb.bridge(fps: 30, volume: 0.5))
    js.evaluateScript("""
        let props, dir, random;
        wallpaperRequestRandomFileForProperty('slides',(name,file)=>random=file);
        lumenDirectories({slides:['one']});
        lumenProperties({size:2}); lumenProperties({size:3});
        """)
    js.evaluateScript("""
        wallpaperPropertyListener={applyUserProperties:p=>props=p,userDirectoryFilesAddedOrChanged:(name,list)=>dir=list[0]};
        """)
    precondition(js.evaluateScript("props.size.value===3 && props.color.value==='cyan' && dir==='one' && random==='one'")?.toBool() == true)
    let playback = js.evaluateScript("""
        const frames=[], audio=new HTMLMediaElement(), ac=new AudioContext(), node=new AudioNode(ac);
        audio.volume=0.4; audio.play();
        const original=node.connect(ac.destination)===ac.destination, output=node.link;
        const opts={speed:2,volume:0.25,brightness:1,contrast:1,saturation:1};
        lumenRender(opts);
        function callback(t){frames.push([t,performance.now()]);requestAnimationFrame(callback)}
        function tick(t){
          clock=t;
          if (timers.size && t>=due) fire();
          const scheduled=[...queue.values()];
          queue.clear();
          for(const fn of scheduled) fn(t);
        }
        function fire(){ const [id,fn]=timers.entries().next().value;timers.delete(id);fn() }
        cancelAnimationFrame(requestAnimationFrame(()=>frames.push('cancelled')));
        requestAnimationFrame(callback); tick(0); tick(16); tick(34);
        lumenPause(true); tick(1000); const frozen=performance.now();
        lumenPause(false); tick(1010); lumenRender({...opts,speed:0.5}); tick(1050);
        node.disconnect(ac.destination);
        original && node.link===null && output.gain.value===0.25 &&
        audio.volume===0.4 && audio.actual===0.1 && audio.playbackRate===0.5 &&
        frozen===68 && JSON.stringify(frames)==='[[0,0],[68,68],[88,88],[108,108]]'
        """)
    precondition(playback?.toBool() == true && js.exception == nil)
    let sleep = js.evaluateScript("""
        lumenFPS(10); frames.length=0;
        const immediate=queue.size===1 && timers.size===0;
        tick(1060);
        const waiting=queue.size===0 && timers.size===1 && delay>90 && delay<100;
        tick(1100); tick(1150);
        const asleep=frames.length===1 && queue.size===0;
        lumenPause(true);
        const stopped=timers.size===0 && queue.size===0;
        lumenPause(false); tick(1151);
        immediate && waiting && asleep && stopped && frames.length===2 && timers.size===1 && queue.size===0
        """)
    precondition(sleep?.toBool() == true && js.exception == nil)
    let pacing = js.evaluateScript("""
        lumenFPS(120);frames.length=0;
        const resumed=timers.size===0 && queue.size===1;
        for(const t of [1160,1168.1,1176.2,1184.3,1192.4]) tick(t);
        const fast=frames.length;
        lumenFPS(60);frames.length=0;
        for(let i=0;i<120;i++) tick(1200+i*1000/120);
        resumed && fast===5 && frames.length===60 && queue.size===0 && timers.size===1
        """)
    precondition(pacing?.toBool() == true && js.exception == nil)
    let cadence = js.evaluateScript("""
        let refreshes=0;
        window.Animation=class {constructor(){refreshes++}};
        lumenFPS(45);frames.length=0;tick(2200);
        const paced=queue.size===0 && timers.size===1 && delay>21 && delay<22;
        tick(2217);tick(2222);
        const count45=frames.length;
        lumenFPS(60);frames.length=0;
        for(const t of [2230,2247,2255,2263]) tick(t);
        const native60=frames.length===3 && queue.size===1 && timers.size===0;
        lumenFPS(90);lumenFPS(120);frames.length=0;
        let order=[], second;
        requestAnimationFrame(()=>{order.push(1);cancelAnimationFrame(second);requestAnimationFrame(()=>order.push(3))});
        second=requestAnimationFrame(()=>order.push(2));
        tick(2271);
        const deferred=order.join()==='1' && queue.size===1;
        tick(2280);
        paced && count45===2 && native60 && refreshes===1 && deferred && order.join()==='1,3' && frames.length===2
        """)
    precondition(cadence?.toBool() == true && js.exception == nil)
    let pause = js.evaluateScript("""
        const resumes=ac.resumes, manual=new AudioContext();manual.state='suspended';
        new AudioNode(manual).connect(manual.destination);
        window.test=0;
        const timer=setInterval('window.test++',10);
        const single=timers.size===1;
        fire();
        lumenPause(true);
        const later=new AudioContext();new AudioNode(later).connect(later.destination);
        const quiet=ac.state==='suspended' && later.state==='suspended' && timers.size===0;
        lumenPause(false);
        const active=ac.state==='running' && later.state==='running' && timers.size===1;
        fire();
        clearInterval(timer);
        single && quiet && active && window.test===2 && timers.size===0 && manual.resumes===0 &&
          resumes===2 && ac.resumes===resumes+1
        """)
    precondition(pause?.toBool() == true && js.exception == nil)
    let input = js.evaluateScript("""
        const target={dispatchEvent(){}};
        class MouseEvent {}
        class PointerEvent extends MouseEvent {}
        document.elementFromPoint=()=>target;
        window.innerWidth=100; window.innerHeight=100;
        lumenFPS(10); frames.length=0; tick(2300);
        lumenMouse('mousedown',0.5,0.5,true); lumenMouse('mouseup',0.5,0.5,false);
        const early=timers.size===1 && delay===96;
        tick(2397);
        const steady=frames.length===2 && timers.size===1 && due===2499;
        lumenPause(true); lumenPause(false); tick(2500);
        tick(2592);
        lumenMouse('mousedown',0.5,0.5,true);
        const pending=queue.size===0 && timers.size===1 && due===2597;
        tick(2594); lumenMouse('mouseup',0.5,0.5,false);
        tick(2598);
        const settled=frames.length===4 && due===2699;
        lumenFPS(20); tick(2700);
        lumenMouse('mousedown',0.5,0.5,true);
        early && steady && pending && settled && delay===41.5
        """)
    precondition(input?.toBool() == true && js.exception == nil)
    precondition(js.evaluateScript("""
        lumenFPS(60);
        for (const t of [2800,2808,2817,2825,2834]) tick(t);
        const throttled=timers.size===1;
        lumenPause(true); lumenPause(false); frames.length=0;
        tick(5000); tick(5017);
        throttled && frames.length===2 && queue.size===1 && timers.size===0
        """)?.toBool() == true && js.exception == nil)
    let cancellation = JSContext()!
    cancellation.evaluateScript(setup)
    cancellation.evaluateScript(WallpaperWeb.bridge(fps: 20))
    precondition(cancellation.evaluateScript("""
        let id;
        requestAnimationFrame(()=>{ id=requestAnimationFrame(()=>{}) });
        queue.get(1)(0); queue.delete(1);
        const delayed=timers.size===1 && queue.size===0;
        cancelAnimationFrame(id);
        delayed && timers.size===0 && queue.size===0
        """)?.toBool() == true && cancellation.exception == nil)
    let fallback = JSContext()!
    fallback.evaluateScript(setup)
    fallback.evaluateScript(WallpaperWeb.bridge(fps: 60))
    let paint = WallpaperWeb.aurora.components(separatedBy: "<script>")[1].components(separatedBy: "</script>")[0]
    precondition(fallback.evaluateScript("""
        let draws=0, innerWidth=8, innerHeight=8, devicePixelRatio=1, matchMedia=()=>({matches:false});
        const surface={clearRect(){draws++},fillRect(){},drawImage(){},beginPath(){},moveTo(){},lineTo(){},fill(){},
            createLinearGradient:()=>({addColorStop(){}})};
        document.querySelector=document.createElement=()=>({getContext:()=>surface});
        (()=>{ \(paint) })();
        load();
        for (const t of [0,15,33]) {
          clock=t;
          const [id,fn]=queue.entries().next().value;
          queue.delete(id); fn(t);
        }
        draws===4
        """)?.toBool() == true && fallback.exception == nil)
    let media = js.evaluateScript("""
        let track,state,cover,progress;
        const demand=[];
        window.webkit={messageHandlers:{lumenMediaDemand:{postMessage: m=>demand.push([m.active,m.progress])}}};
        wallpaperRegisterMediaPropertiesListener(p=>track=p.title+p.albumTitle);
        wallpaperRegisterMediaPlaybackListener(p=>state=p.state);
        wallpaperRegisterMediaThumbnailListener(p=>cover=p.thumbnail);
        wallpaperRegisterMediaTimelineListener(p=>progress=p.position/p.duration);
        lumenMedia({title:'A',album:'B',state:1,thumbnail:'image',duration:8,position:2});
        track==='AB' && state===wallpaperMediaIntegration.PLAYBACK_PLAYING && cover==='image' && progress===0.25
        """)
    precondition(media?.toBool() == true && js.exception == nil)
    let timeline = js.evaluateScript("""
        let covers=0,playingEvents=0;
        wallpaperRegisterMediaThumbnailListener(p=>{covers++;cover=p.thumbnail});
        wallpaperRegisterMediaPlaybackListener(p=>{playingEvents++;state=p.state});
        lumenMedia({position:4,duration:8});
        const intact=covers===1 && playingEvents===1 && cover==='image' && state===1 && track==='AB' && progress===0.5;
        lumenMedia({title:'A',album:'B',state:2,duration:8,position:4});
        const unchanged=covers===1 && state===2;
        lumenMedia({state:0});
        intact && unchanged && cover==='' && covers===2 && state===0
        """)
    precondition(timeline?.toBool() == true && js.exception == nil)
    let demand = js.evaluateScript("""
        wallpaperRegisterMediaTimelineListener(null);
        wallpaperRegisterMediaThumbnailListener(null);
        lumenMedia({state:1,title:'Later',position:2,duration:10});
        let late;
        wallpaperRegisterMediaTimelineListener(p=>late=p.position);
        const noStale=late===undefined;
        lumenMedia({position:7,duration:10});
        wallpaperRegisterMediaPropertiesListener(null);
        wallpaperRegisterMediaPlaybackListener(null);
        wallpaperRegisterMediaTimelineListener(null);
        noStale && late===7 && JSON.stringify(demand)===
          '[[true,false],[true,true],[true,false],[true,true],[false,false]]'
        """)
    precondition(demand?.toBool() == true && js.exception == nil)
}
