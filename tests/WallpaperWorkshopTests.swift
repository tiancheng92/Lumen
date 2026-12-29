import Foundation
import os

@MainActor func wallpaperWorkshopTests() async throws {
    let url = WallpaperWorkshopPage.url(text: "a+b&appid=1", kind: "Video", page: 2)
    let params = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
    precondition(params.filter { $0.name == "appid" }.map(\.value) == ["431960"])
    precondition(params.filter { $0.name == "requiredtags[]" }.map(\.value) == ["Everyone", "Video"])
    precondition(url.absoluteString.contains("a%2Bb%26appid"))
    let link = "https://steamcommunity.com/sharedfiles/filedetails/?id=1234567890"
    precondition(WallpaperWorkshopPage.url(text: link + "&foo=1", kind: "", page: 1).absoluteString == link)
    precondition(WallpaperWorkshopPage.url(text: "1234567890", kind: "", page: 1).absoluteString == link)

    let good: [String: Any] = [
        "publishedfileid": "18446744073709551614", "consumer_appid": 431960, "file_type": 0, "banned": false,
        "title": "山水", "tags": [["tag": "Everyone"], ["tag": "Scene"]], "file_size": "2468", "time_updated": 120,
        "preview_url": "https://images.steamusercontent.com/ugc/123/123ABC/"
    ]
    let rows = [good, good, good.merging(["publishedfileid": "../bad"]) { $1 },
                good.merging(["consumer_appid": 1, "publishedfileid": "43"]) { $1 }]
    let page: [String: Any] = ["eresult": 1, "results": rows, "total_pages": 10]
    let cache = ["queries": [["queryKey": ["workshop_browse"], "state": ["data": page]] as [String: Any]]]
    let query = String(decoding: try JSONSerialization.data(withJSONObject: cache), as: UTF8.self)
    let ssr = try JSONSerialization.data(withJSONObject: ["renderContext": ["queryData": query]])
    let html = Data(#"<script type="application/json" id="valve-ssr-data">"#.utf8) + ssr + Data("</script>".utf8)
    let result = try WallpaperWorkshopPage.parse(html)
    precondition(result.items.count == 1 && result.pages == 10)
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let reloaded = try await WallpaperWorkshopPage.load(url) { request, _ in
        precondition(request.url == url)
        let count = attempts.withLock { $0 += 1; return $0 }
        return count == 1 ? (Data(), 503) : (html, 200)
    }
    precondition(reloaded.items.count == 1 && attempts.withLock { $0 } == 2)
    do {
        _ = try await WallpaperWorkshopPage.load(url) { _, _ in
            attempts.withLock { $0 += 1 }
            return (Data(), 429)
        }
        preconditionFailure("Rate limit ignored")
    } catch WallpaperWorkshopPage.Failure.http(429) {}
    precondition(attempts.withLock { $0 } == 3)
    precondition(result.items[0].id == "18446744073709551614" && result.items[0].size == 2468)
    precondition(result.items[0].preview?.host == "images.steamusercontent.com")
    let updated = WallpaperWorkshopPage.Item(good.merging(["time_updated": 121.0]) { $1 })
    precondition(updated?.preview == result.items[0].preview && updated?.coverKey != result.items[0].coverKey)
    let invalid = good.merging(["preview_url": "https://images.steamusercontent.com@invalid.test/ugc/a"]) { $1 }
    precondition(WallpaperWorkshopPage.Item(invalid)?.preview == nil)
    precondition(WallpaperWorkshopPage.Item(good.merging(["banned": true]) { $1 }) == nil)
    precondition(WallpaperWorkshopPage.Item(good.merging(["tags": [["tag": "Video"], ["tag": "Mature"]]]) { $1 }) == nil)
    precondition((try? WallpaperWorkshopPage.parse(Data("<html>".utf8))) == nil)

    // Two 1×1 frames on a 2×1 canvas. Keep the thumbnail when the canvas exceeds the animation budget.
    var gif = Data(base64Encoded: "R0lGODlhAgABAIAAAAAAAP///yH5BAAKAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAQAAAAEAAQAAAgJMAQA7")!
    precondition(WallpaperWorkshopPage.decodeCover(gif)?.animation == gif)
    gif[6] = 0x21
    gif[7] = 0x03 // 801 pixels wide
    let large = WallpaperWorkshopPage.decodeCover(gif)
    precondition(large != nil && large?.animation == nil)

    func event(_ json: String) throws -> WallpaperSteamEvent {
        try JSONDecoder().decode(WallpaperSteamEvent.self, from: Data(json.utf8))
    }
    let ack = try event(#"{"type":"response","requestId":"download","success":true}"#)
    let done = try event(#"{"type":"downloadState","state":"completed","taskId":"9"}"#)
    let foreign = try event(#"{"type":"authState","state":"qr","challengeUrl":"https://invalid.test/q/1/2"}"#)
    precondition(ack.requestId == "download" && done.state == "completed" && done.taskId == "9")
    precondition(foreign.challenge == nil)
    let subscribed = try event(#"{"type":"response","success":true,"data":{"items":[{"workshopId":"9","subscribed":true}]}}"#)
    precondition(subscribed.data?.items?.first?.subscribed == true)
    precondition(result.items[0].hasUpdate(since: Date(timeIntervalSince1970: 119)))
    precondition(!result.items[0].hasUpdate(since: Date(timeIntervalSince1970: 121)))

    let fm = FileManager.default
    let folder = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let project = folder.appending(path: "project.json")
    try Data("{}".utf8).write(to: project)
    precondition(WallpaperDownloads.checked(folder) == nil)
    try Data(#"{"type":"scene","file":"scene.pkg"}"#.utf8).write(to: project)
    precondition(WallpaperDownloads.checked(folder) == nil)
    try Data("PKGV0001".utf8).write(to: folder.appending(path: "scene.pkg"))
    precondition(WallpaperDownloads.checked(folder) != nil)
    let alias = folder.appending(path: "alias")
    try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
    precondition(WallpaperDownloads.checked(alias) == nil)

    let files = WallpaperDownloads(root: folder)
    let item = result.items[0]
    let destination = folder.appending(path: item.id)
    try fm.createDirectory(at: destination, withIntermediateDirectories: false)
    for name in ["project.json", "scene.pkg"] {
        let entry = destination.appending(path: name)
        try fm.copyItem(at: folder.appending(path: name), to: entry)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 119)], ofItemAtPath: entry.path)
    }
    try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 119)], ofItemAtPath: destination.path)
    let old = await files.inspect([item], library: [])
    precondition(old[item.id]?.newer == true)
    try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 121)], ofItemAtPath: destination.appending(path: "scene.pkg").path)
    let current = await files.inspect([item], library: [])
    precondition(current[item.id]?.newer == false)

    let installer = WallpaperRuntime.Installer()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<8 {
            group.addTask {
                try await installer.run {
                    calls.withLock { $0 += 1 }
                    try await Task.sleep(for: .milliseconds(150))
                }
            }
        }
        try await group.waitForAll()
    }
    precondition(calls.withLock { $0 } == 1)
    let existing = WallpaperWorkshopPage.Item(good.merging(["publishedfileid": "1234567890"]) { $1 })!
    try await wallpaperSteamTests(in: folder.appending(path: "steam"), fresh: item, existing: existing)
    let db = folder.appending(path: "pages")
    let store = try Store(directory: db)
    try await workshopBackupTests(store: store, root: folder.appending(path: "versions"), item: item, source: destination)
    let pages = WallpaperWorkshopPage.Cache(store: store)
    let home = WallpaperWorkshopPage.url(text: "", kind: "", page: 1)
    let now = Date.now
    pages.save(result, for: home, now: now)
    pages.save(result, for: url, now: now)
    precondition(pages.entry(for: url)?.page.items.first?.id == item.id)
    precondition(pages.entry(for: WallpaperWorkshopPage.url(text: "", kind: "", page: 2)) == nil)
    let reopened = WallpaperWorkshopPage.Cache(store: try Store(directory: db))
    precondition(reopened.entry(for: url) == nil)
    precondition(reopened.entry(for: home, now: now.addingTimeInterval(300))?.page.items.first?.preview == item.preview)
    precondition(reopened.entry(for: home, now: now.addingTimeInterval(86_401)) == nil)
    let saved = try store.get("steam_workshop_home")
    try store.set("steam_workshop_home", saved.replacingOccurrences(of: item.id, with: "../bad"))
    precondition(WallpaperWorkshopPage.Cache(store: store).entry(for: home) == nil)
}

@MainActor private func workshopBackupTests(store: Store, root: URL, item: WallpaperSteam.Item, source: URL) async throws {
    let fm = FileManager.default
    let files = WallpaperDownloads(root: root)
    let steam = WallpaperSteam(store: store, root: root)
    await steam.inspect([], library: [])
    precondition(steam.backups.isEmpty && steam.message == nil)
    var expected = Set<String>()
    for version in 1...4 {
        let scratch = try await files.stage()
        let staged = scratch.appending(path: item.id)
        try fm.copyItem(at: source, to: staged)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(version))], ofItemAtPath: staged.path)
        let (_, old) = try await files.install(item, from: scratch)
        if let old { expected.insert(old.standardizedFileURL.path) }
        try fm.removeItem(at: scratch)
    }
    let current = root.appending(path: item.id)
    let prefix = ".previous-\(item.id)-"
    try fm.createSymbolicLink(at: root.appending(path: prefix + UUID().uuidString), withDestinationURL: current)
    try Data().write(to: root.appending(path: prefix + UUID().uuidString))
    for invalid in [prefix + "invalid", ".previous-001-\(UUID())", ".download-\(UUID())"] {
        try fm.createDirectory(at: root.appending(path: invalid), withIntermediateDirectories: false)
    }
    await steam.inspect([item], library: [])
    precondition(steam.local[item.id]?.damaged == false && steam.backups.count == 3)
    steam.stop()
    await steam.inspect([], library: [])
    precondition(Set(steam.backups.map { $0.directory.standardizedFileURL.path }) == expected)
    expectEqual(steam.backups.map { $0.modified.timeIntervalSince1970 }, [3, 2, 1])
    let selected = steam.backups[1]
    // Inspecting a backup folder in Finder creates .DS_Store and changes directory mtime without changing inode.
    try Data([0]).write(to: selected.directory.appending(path: ".DS_Store"))
    var imported: URL?
    await steam.importBackup(selected) { imported = $0 }
    precondition(imported == selected.directory)
    let entry = try WallpaperItem.read(selected.directory)
    for (library, active) in [([entry], Set<String>()), ([], Set([entry.id]))] {
        do {
            try await files.trash(selected, library: library, activeIDs: active) { _ in
                preconditionFailure("Moved a referenced backup")
            }
            preconditionFailure("Accepted an in-use backup")
        } catch is LumenError {}
    }
    let trash = root.appending(path: "mock-trash")
    try await files.trash(selected, library: [], activeIDs: []) { try FileManager.default.moveItem(at: $0, to: trash) }
    await steam.inspect([], library: [])
    precondition(steam.backups.count == 2 && WallpaperDownloads.checked(current) != nil)
    try fm.copyItem(at: trash, to: selected.directory)
    do {
        try await files.trash(selected, library: [], activeIDs: []) { _ in preconditionFailure("Moved a replacement") }
        preconditionFailure("Accepted a stale backup")
    } catch is LumenError {}
    // External removal refreshes the backup list when import fails.
    await steam.inspect([], library: [])
    precondition(steam.backups.count == 3)
    let vanished = steam.backups[0]
    try fm.removeItem(at: vanished.directory)
    imported = nil
    await steam.importBackup(vanished) { imported = $0 }
    precondition(imported == nil && steam.backups.count == 2)
    // Bulk cleanup removes unused backups while preserving in-use entries.
    let kept = try WallpaperItem.read(steam.backups[0].directory)
    let trashedCount = OSAllocatedUnfairLock(initialState: 0)
    await steam.trashUnusedBackups(library: [kept], activeIDs: []) { url in
        trashedCount.withLock { $0 += 1 }
        try FileManager.default.removeItem(at: url)
    }
    precondition(trashedCount.withLock { $0 } == 1 && steam.backups.count == 1
                 && steam.backups[0].directory.standardizedFileURL.path == kept.directory.standardizedFileURL.path)
    // Abandoned download staging folders are cleaned up without touching valid entries or symlinks.
    let abandoned = root.appending(path: ".download-\(UUID())")
    try fm.createDirectory(at: abandoned, withIntermediateDirectories: false)
    let symlinkedDownload = root.appending(path: ".download-\(UUID())")
    try fm.createSymbolicLink(at: symlinkedDownload, withDestinationURL: current)
    WallpaperDownloads.removeAbandoned(in: root)
    precondition(!fm.fileExists(atPath: abandoned.path) && fm.fileExists(atPath: current.path))
    precondition((try? fm.attributesOfItem(atPath: symlinkedDownload.path)[.type] as? FileAttributeType) == .typeSymbolicLink)
    precondition(WallpaperDownloads.checked(current) != nil)
}

@MainActor private func wallpaperSteamTests(in directory: URL, fresh: WallpaperSteam.Item, existing: WallpaperSteam.Item) async throws {
    func waitUntil(line: UInt = #line, _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !done(), .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        precondition(done(), "Steam mock timed out at line \(line)")
    }

    func login(_ store: Store, _ replies: String, commands: String = "") async throws -> WallpaperSteam {
        let saved = try store.steamSession()
        let command = saved == nil ? "loginQr" : "restoreSession"
        let steam = WallpaperSteam(store: store, root: directory) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.currentDirectoryURL = directory
            process.arguments = ["-c", """
                IFS= read -r request || exit 1
                printf '%s' "$request" > mock-request || exit 1
                echo '\(replies)'
                \(commands)
                read -r next
                """]
            return process
        }
        if saved == nil {
            steam.login(onlyIfSaved: true)
            precondition(!steam.signingIn && !steam.hasSession)
        }
        steam.login(onlyIfSaved: saved != nil)
        precondition(steam.signingIn)
        try await waitUntil { !steam.signingIn }
        let url = directory.appending(path: "mock-request")
        let body = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        try FileManager.default.removeItem(at: url)
        precondition(body["command"] as? String == command && body["requestId"] as? String == command)
        precondition(body["username"] as? String == saved?.username && body["refreshToken"] as? String == saved?.refreshToken)
        let expected = try saved ?? store.steamSession()
        precondition(body["loginId"] as? UInt32 == expected?.loginId)
        return steam
    }

    let store = try Store(directory: directory)
    expectEqual(try store.get("steam_session"), "")
    let qr = try await login(store, """
        {"type":"response","requestId":"loginQr","success":true}
        {"type":"authState","state":"loggedIn","accountName":"mock-user","refreshToken":"mock-refresh"}
        """)
    precondition(qr.loggedIn && qr.hasSession)
    qr.stop()
    guard let session = try store.steamSession() else { preconditionFailure() }
    precondition(session.username == "mock-user" && session.refreshToken == "mock-refresh" && session.loginId != 0)
    let encrypted = try store.get("steam_session")
    guard let payload = Data(base64Encoded: encrypted), !payload.isEmpty else { preconditionFailure() }
    precondition(payload.range(of: Data(session.refreshToken.utf8)) == nil)
    precondition(payload.range(of: Data(session.username.utf8)) == nil)

    let reopened = try Store(directory: directory)
    let ack = #"{"type":"response","requestId":"restoreSession","success":true}"#
    let restored = try await login(reopened, ack + "\n" + #"{"type":"authState","state":"loggedIn"}"#, commands: #"""
        set -e
        echo '{"type":"authState","state":"loggedIn"}'
        field() { printf '%s' "$request" | /usr/bin/plutil -extract "$1" raw -; }
        expect() {
            IFS= read -r request
            [ "$(field command)" = "$1" ]
            [ "$(field "${3:-workshopId}")" = "$2" ]
        }
        subscribe() {
            expect subscribe \#(fresh.id)
            printf '{"type":"response","requestId":"subscribe","success":%s,"data":{"workshopId":"%s","subscribed":true}}\n' "$1" "$2"
        }
        download() {
            expect download "$1"
            task=$(field taskId)
            echo '{"type":"response","requestId":"download","success":true}'
            if [ "$2" = failed ]; then
                printf '{"type":"downloadState","taskId":"%s","state":"failed","errorCode":"CONTENT_ACCESS_DENIED"}\n' "$task"
                return
            fi
            root=$(field outputRoot)
            [ "$root/.." -ef . ] && [ ! -L "$root" ] || exit 1
            case "$root" in */.download-*) ;; *) exit 1 ;; esac
            /bin/mkdir "$root/$1"
            echo '{"type":"scene","file":"scene.pkg"}' > "$root/$1/project.json"
            echo 'PKGV0001' > "$root/$1/scene.pkg"
            printf '{"type":"downloadState","taskId":"%s","state":"completed"}\n' "$task"
        }
        expect checkSubscriptionStates \#(existing.id) workshopIds.0
        echo '{"type":"authState","state":"loggedIn"}'
        echo '{"type":"response","requestId":"checkSubscriptionStates","success":true,"data":{"items":[{"workshopId":"\#(existing.id)","subscribed":true}]}}'
        subscribe false \#(fresh.id)
        subscribe true \#(existing.id)
        subscribe true \#(fresh.id)
        download \#(fresh.id) completed
        expect checkSubscriptionStates \#(fresh.id) workshopIds.0
        echo '{"type":"response","requestId":"checkSubscriptionStates","success":true,"data":{"items":[{"workshopId":"\#(fresh.id)","subscribed":false}]}}'
        subscribe true \#(fresh.id)
        download \#(existing.id) failed
        download \#(existing.id) completed
        expect download \#(fresh.id)
        task=$(field taskId)
        echo '{"type":"response","requestId":"download","success":true}'
        printf '{"type":"downloadState","taskId":"%s","state":"downloading","receivedBytes":1,"totalBytes":4}\n' "$task"
        expect cancelDownload "$task" taskId
        echo '{"type":"response","requestId":"cancelDownload","success":true}'
        printf '{"type":"downloadState","taskId":"%s","state":"cancelled"}\n' "$task"
        expect checkSubscriptionStates \#(fresh.id) workshopIds.0
        printf '{"type":"downloadState","taskId":"%s","state":"downloading","receivedBytes":2,"totalBytes":4}\n' "$task"
        echo '{"type":"response","requestId":"checkSubscriptionStates","success":true,"data":{"items":[{"workshopId":"\#(fresh.id)","subscribed":false}]}}'
        expect download \#(existing.id)
        echo '{"type":"response","requestId":"download","success":true}'
        exit 1
        """#)
    precondition(restored.loggedIn && restored.hasSession)
    let retained = try reopened.steamSession()
    precondition(retained == session)
    var imports = [String]()
    let onImport: @MainActor (URL) -> Void = { imports.append($0.lastPathComponent) }
    restored.check([existing])
    try await waitUntil { restored.subscribed.contains(existing.id) }
    // Failed and mismatched replies must not begin a transfer.
    for _ in 0..<2 {
        restored.subscribe(fresh, onImport: onImport)
        try await waitUntil { restored.subscribing == nil }
        precondition(restored.loggedIn && restored.subscribed == [existing.id] && restored.current == nil && restored.queued.isEmpty)
    }
    restored.subscribe(fresh, onImport: onImport)
    try await waitUntil { imports == [fresh.id] }
    precondition(restored.subscribed.contains(fresh.id) && restored.local[fresh.id]?.damaged == false)
    restored.check([fresh])
    try await waitUntil { !restored.subscribed.contains(fresh.id) }
    restored.subscribe(fresh, onImport: onImport)
    try await waitUntil { restored.subscribed.contains(fresh.id) }
    precondition(restored.current == nil && restored.queued.isEmpty && imports == [fresh.id])
    restored.download(existing, onImport: onImport)
    try await waitUntil { restored.failed.first?.id == existing.id }
    precondition(restored.message?.contains("Wallpaper Engine") == true && imports == [fresh.id])
    restored.download(existing, onImport: onImport)
    try await waitUntil { imports == [fresh.id, existing.id] }
    precondition(restored.failed.isEmpty && restored.local[existing.id]?.damaged == false && restored.backups.isEmpty)
    restored.download(fresh, onImport: onImport)
    try await waitUntil { restored.progress == 0.25 }
    restored.cancel(fresh)
    try await waitUntil { restored.current == nil }
    restored.check([fresh])
    try await waitUntil { !restored.subscribed.contains(fresh.id) }
    precondition(restored.progress == nil && restored.failed.isEmpty)
    restored.download(existing, onImport: onImport)
    restored.download(fresh, onImport: onImport)
    try await waitUntil { !restored.loggedIn }
    precondition(restored.current == nil && restored.failed.map(\.id) == [existing.id, fresh.id])
    precondition(restored.hasSession && imports == [fresh.id, existing.id])
    let interrupted = try await login(reopened, ack + "\n" + #"{"type":"authState","state":"loggedIn"}"#, commands: #"""
        IFS= read -r request
        task=$(printf '%s' "$request" | /usr/bin/plutil -extract taskId raw -)
        echo '{"type":"response","requestId":"download","success":true}'
        printf '{"type":"downloadState","taskId":"%s","state":"downloading","receivedBytes":1,"totalBytes":2}\n' "$task"
        IFS= read -r cancel
        exit 1
        """#)
    interrupted.download(fresh, onImport: onImport)
    try await waitUntil { interrupted.progress == 0.5 }
    interrupted.cancel(fresh)
    try await waitUntil { !interrupted.loggedIn }
    precondition(interrupted.failed.isEmpty && interrupted.current == nil && !interrupted.cancelling)
    print("Steam subscription, download, retry, cancellation and helper exit OK")
    restored.logout()
    precondition(!restored.loggedIn && !restored.hasSession)
    expectEqual(try reopened.get("steam_session"), "")

    // Logout removes the key too. Replaying the old ciphertext must fail.
    try reopened.set("steam_session", encrypted)
    do { _ = try reopened.steamSession(); preconditionFailure() } catch is LumenError {}
    try reopened.saveSteamSession(session)
    let temporary = try await login(reopened,
        #"{"type":"response","requestId":"restoreSession","success":false,"errorCode":"AUTH_SERVICE_TEMPORARY"}"#)
    precondition(!temporary.loggedIn && temporary.hasSession && temporary.message != nil)
    let retry = try reopened.steamSession()
    precondition(retry == session)
    let expired = try await login(reopened, ack + "\n" +
        #"{"type":"authState","state":"failed","errorCode":"AUTH_FAILED","message":"Expired"}"#)
    precondition(!expired.loggedIn && !expired.hasSession && expired.message != nil)
    expectEqual(try reopened.get("steam_session"), "")

    try reopened.saveSteamSession(session)
    var pending: CheckedContinuation<Void, Never>?
    let delayed = WallpaperSteam(store: reopened, root: directory) {
        await withCheckedContinuation { pending = $0 }
        pending = nil
        throw URLError(.networkConnectionLost)
    }
    delayed.login(onlyIfSaved: true)
    try await waitUntil { pending != nil }
    delayed.logout()
    pending!.resume()
    try await waitUntil { pending == nil }
    precondition(!delayed.signingIn && !delayed.hasSession && delayed.message == nil)
    expectEqual(try store.get("steam_session"), "")
}
