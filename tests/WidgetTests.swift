import SwiftUI

@MainActor func testWidgets() async throws {
    try testMediaCard()
    try testCodexUsage()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir)
    let saved = try store.get("widget_layout")
    let legacy = #"{"manage":{"alias":"ww","enabled":true,"hotkey":"4:6144"},"toggle":{},"# + saved.dropFirst()
    try store.set("widget_layout", legacy)
    let widgets = try Widgets(store: store)
    let original = widgets.layout
    var calls: [String] = []
    func check(_ active: Bool) {
        widgets.checkStartupAccess(active: active, calendar: { calls.append("calendar") }, media: { calls.append("media") })
    }
    check(false)
    precondition(widgets.startupAccess == nil)
    check(true)
    let delayed = widgets.startupAccess
    check(false)
    await delayed?.value
    precondition(calls.isEmpty)
    widgets.checkStartupAccess(active: true, calendar: {
        calls.append("paused")
        check(false)
    }, media: { preconditionFailure("Media check ran after suspension") })
    await widgets.startupAccess?.value
    try widgets.save { $0.items.removeAll { $0.kind == .nextEvent } }
    check(true)
    check(true)
    await widgets.startupAccess?.value
    check(false)
    check(true)
    precondition(widgets.startupAccess == nil && calls == ["paused", "media"])
    try widgets.save { $0 = original }
    precondition(original.visible && original.items.map(\.kind) == [.weather, .nextEvent, .playing])
    precondition(original.enabled == [.weather, .nextEvent, .playing] && original.scrollStops.isEmpty)
    var strip = original
    strip.items.append(WidgetItem(kind: .codex))
    precondition(strip.scrollStops == [.weather, .nextEvent])
    strip.items[1].size = .wide
    precondition(strip.scrollStops == [.weather, .nextEvent, .playing])
    strip.items = WidgetKind.allCases.map { WidgetItem(kind: $0, size: .small) }
    precondition(strip.scrollStops == Array(WidgetKind.allCases.dropLast(3)))
    try widgets.save {
        $0.move(.playing, to: .weather)
        $0.items[0].size = .wide
        $0.items.removeLast()
        $0.items.append(WidgetItem(kind: .codex))
        $0.visible = false
        $0.city = "杭州"
        $0.fahrenheit = true
    }
    precondition(widgets.layout.enabled.isEmpty)
    let reopened = try Widgets(store: Store(directory: dir))
    precondition(reopened.layout == widgets.layout && reopened.error == nil)
    reopened.update { $0.visible = true }
    precondition(reopened.layout.items.map(\.kind) == [.playing, .weather, .codex] && reopened.layout.items.first?.size == .wide)
    precondition(reopened.layout.visible && reopened.layout.city == "杭州" && reopened.layout.fahrenheit)

    let old = """
    {"visible":true,"city":"深圳","fahrenheit":true,"focusMinutes":35,"focusEnd":100,"items":[
      {"kind":"notes","size":3},{"kind":"cpu","size":4},{"kind":"focus","size":2},{"kind":"weather","size":2}]}
    """
    try store.set("widget_layout", old)
    let migrated = try Widgets(store: store)
    precondition(migrated.error == nil && migrated.layout.visible && migrated.layout.city == "深圳" && migrated.layout.fahrenheit)
    precondition(migrated.layout.items == [WidgetItem(kind: .cpu, size: .small), WidgetItem(kind: .weather, size: .wide)])
    try store.set("widget_layout", old.replacingOccurrences(of: "notes", with: "unknown"))
    let unknown = try Widgets(store: store)
    precondition(!unknown.layout.visible && unknown.error != nil)
    let row = ProcessStat("   876  31.5  98304  Google Chrome Helper")
    precondition(row?.pid == 876 && row?.name == "Google Chrome Helper" && row?.cpu == 31.5 && row?.kilobytes == 98304)
    precondition(ProcessStat("bad") == nil && ProcessStat("1 nan 10 bad") == nil)
    let sample = ["1 2 8 A", "2 1 9 B", "3 1 10 C", "4 5 7 D", "5 1 8 E"].compactMap { ProcessStat($0[...]) }
    let leaders = ProcessStat.widgetLeaders(in: sample)
    precondition(leaders[.cpu]?.map(\.pid) == [4, 1, 2] && leaders[.memory]?.map(\.pid) == [3, 2, 1])
    precondition(ProcessStat.widgetLeaders(in: [])[.cpu]?.isEmpty == true)
    try store.set("widget_layout", "broken")
    let incomplete = try Widgets(store: store)
    precondition(!incomplete.layout.visible && incomplete.error != nil)
    print("Widget layout migration, visibility, Codex and process data OK")
}

@MainActor private func testCodexUsage() throws {
    func decode(_ result: String) throws -> [CodexWindow] {
        let reply = #"{"id":2,"result":\#(result)}"#
        return try JSONDecoder().decode(CodexReply.self, from: Data(reply.utf8)).windows
    }
    let weekly = try decode(#"{"rateLimits":{"primary":{"usedPercent":15,"windowDurationMins":10080,"resetsAt":1798333297},"secondary":null}}"#)
    precondition(weekly.count == 1 && weekly[0].period == "每周" && weekly[0].remaining == 85)
    precondition(weekly[0].reset?.timeIntervalSince1970 == 1798333297)
    let pair = try decode("""
    {"rateLimits":{"primary":{"usedPercent":12}},"rateLimitsByLimitId":{"codex":{
      "primary":{"usedPercent":0,"windowDurationMins":300},
      "secondary":{"usedPercent":101,"windowDurationMins":10080}}}}
    """)
    precondition(pair.map(\.remaining) == [100, 0] && pair[0].period == "5 小时" && pair[0].reset == nil)
    for result in [#"{"rateLimits":{"primary":{"usedPercent":null}}}"#, #"{"rateLimits":{"limitId":"other","primary":{"usedPercent":3}}}"#, "{}"] {
        let windows = try decode(result)
        precondition(windows.isEmpty)
    }
    for windows in [weekly, pair] {
        for width: CGFloat in [166, 239, 363] {
            let card = CodexCard(windows: windows).widgetRow().frame(width: width, height: 64)
            precondition(ImageRenderer(content: card).nsImage?.size == NSSize(width: width, height: 64))
        }
    }
}

@MainActor func testCodexCache() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir)
    let usage = try Widgets(store: store).codex
    precondition(usage.windows.isEmpty)
    let reset = Date.now.addingTimeInterval(3600)
    await usage.refresh {
        [CodexWindow(remaining: 12, minutes: 300, reset: .now.addingTimeInterval(-1)),
         CodexWindow(remaining: 78, minutes: 10080, reset: reset)]
    }
    let saved = try store.get("codex_usage_cache")
    let restored = try Widgets(store: Store(directory: dir)).codex
    precondition(restored.windows.map(\.remaining) == [78] && restored.windows.first?.reset == reset)
    precondition(restored.nextRefresh <= .now)
    await restored.refresh { throw URLError(.notConnectedToInternet) }
    let afterFailure = try store.get("codex_usage_cache")
    precondition(restored.error != nil && restored.windows.first?.remaining == 78 && afterFailure == saved)
    await restored.refresh { preconditionFailure("Repeated display should use the current result") }
    await restored.refresh(force: true) {
        [CodexWindow(remaining: 0, minutes: 300, reset: .now.addingTimeInterval(-1))]
    }
    let afterReset = try store.get("codex_usage_cache")
    precondition(restored.error != nil && restored.windows.first?.remaining == 78 && afterReset == saved)
    await restored.refresh(force: true) {
        await MainActor.run {
            precondition(restored.windows.first?.remaining == 78 && restored.help.contains("正在后台刷新"))
        }
        return [CodexWindow(remaining: 65, minutes: 10080, reset: reset)]
    }
    let updated = try Widgets(store: Store(directory: dir)).codex
    precondition(restored.error == nil && updated.windows.first?.remaining == 65)
    for invalid in ["invalid", #"{"updatedAt":10,"windows":[{"remaining":101}]}"#,
                   #"{"updatedAt":10,"windows":[{"remaining":60,"reset":20}]}"#] {
        try store.set("codex_usage_cache", invalid)
        let damaged = try Widgets(store: store)
        precondition(damaged.codex.windows.isEmpty && damaged.layout.visible)
    }
    print("Codex quota cache, restart, expiry, offline fallback and refresh OK")
}

func testCodexPipe() async throws {
    let media = Pipe()
    // Occupy Foundation's serial reader on purpose to catch any regression to bytes.lines.
    let listener = Task {
        var lines = media.fileHandleForReading.bytes.lines.makeAsyncIterator()
        return try await lines.next()
    }
    // Release the idle media reader even if the quota request regresses and stalls.
    let watchdog = Task {
        try await Task.sleep(for: .seconds(5))
        try media.fileHandleForWriting.close()
    }
    defer {
        watchdog.cancel()
        try? media.fileHandleForWriting.close()
    }
    let cli = Process()
    cli.executableURL = URL(fileURLWithPath: "/bin/sh")
    cli.arguments = ["-c", #"""
    read -r init || exit 1
    echo '{"id":1,"method":"example/request","params":{}}'
    echo '{"id":1,"result":{}}'
    echo '{"id":71,"method":"example/request","params":{}}'
    read -r ready && read -r request || exit 1
    case "$request" in *account/rateLimits/read*) ;; *) exit 1 ;; esac
    echo '{"method":"notification"}'
    echo '{"id":2,"method":"example/request","params":{}}'
    echo '{"id":99,"result":{}}'
    printf '%s' '{"id":2,"result":{"rateLimits":'
    echo '{"primary":{"usedPercent":23}}}}'
    read -r eof
    """#]
    let windows = try await CodexReply.readLimits(using: cli)
    precondition(windows.map(\.remaining) == [77])
    try media.fileHandleForWriting.write(contentsOf: Data("media\n".utf8))
    let line = try await listener.value
    precondition(line == "media")
}

@MainActor private func testMediaCard() throws {
    let art = ImageRenderer(content: Color.blue.frame(width: 480, height: 270)).cgImage!
    let png = NSBitmapImageRep(cgImage: art).representation(using: .png, properties: [:])!
    let payload: [String: Any] = [
        "bundleIdentifier": "com.example.helper", "parentApplicationBundleIdentifier": "com.example.player",
        "title": "  视频示例  ", "playing": false, "artworkData": png.base64EncodedString()
    ]
    let data = try JSONSerialization.data(withJSONObject: ["payload": payload])
    let paused = NowPlayingSession.decode(data, stream: true)!
    precondition(!paused.playing && paused.title == "视频示例" && paused.appID == "com.example.player")
    precondition(paused.artwork?.width == 192 && paused.artwork?.height == 108)
    let repeated = NowPlayingSession.decode(data, stream: true, reusing: paused)
    precondition(repeated?.artwork === paused.artwork)
    let live = NowPlayingSession.decode(Data(#"{"bundleIdentifier":"com.google.Chrome","title":"直播","playing":true,"artworkData":"?"}"#.utf8))
    precondition(live?.playing == true && live?.artwork == nil)
    precondition(NowPlayingSession.decode(Data("null".utf8)) == nil)
    precondition(NowPlayingSession.decode(Data(#"{"payload":{}}"#.utf8), stream: true) == nil)
    for width: CGFloat in [166, 177, 239, 363] {
        let idle = NowPlayingWidget(preview: false).environment(\.searchPaused, true).frame(width: width, height: 64)
        let bitmap = NSBitmapImageRep(cgImage: ImageRenderer(content: idle).cgImage!)
        // The idle card keeps the source, title and full-size placeholder cover.
        let coverX = bitmap.pixelsWide - 32
        precondition(bitmap.colorAt(x: coverX, y: 12)!.alphaComponent > 0.5)
        precondition(bitmap.colorAt(x: coverX, y: 51)!.alphaComponent > 0.5)
        let textRows = (0..<bitmap.pixelsHigh).filter { y in
            (44..<(bitmap.pixelsWide - 62)).contains { x in bitmap.colorAt(x: x, y: y)!.alphaComponent > 0.12 }
        }
        precondition(textRows.contains { $0 < 25 } && textRows.contains { $0 > 38 })
        let card = MediaCard(name: "Google Chrome", title: paused.title, playing: false, artwork: paused.artwork, icon: nil)
        let image = ImageRenderer(content: card.frame(width: width, height: 64)).nsImage
        precondition(image?.size == NSSize(width: width, height: 64))
    }
}
