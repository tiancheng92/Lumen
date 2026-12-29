import AppKit
import Observation
import os

struct WallpaperSteamSession: Codable, Equatable {
    let username: String
    let refreshToken: String
    let loginId: UInt32

    var valid: Bool {
        loginId != 0 && (1...256).contains(username.utf8.count) && (1...16_384).contains(refreshToken.utf8.count)
            && username.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
            && refreshToken.utf8.allSatisfy { (33...126).contains($0) }
    }
}

struct WallpaperSteamEvent: Decodable, Sendable {
    let type: String
    let state: String?
    let success: Bool?
    let requestId: String?
    let taskId: String?
    let challengeUrl: String?
    let receivedBytes: Int64?
    let totalBytes: Int64?
    let errorCode: String?
    let accountName: String?
    let refreshToken: String?
    let message: String?
    let data: Reply?
    struct Reply: Decodable {
        let items: [Subscription]?
        let subscribed: Bool?
        let workshopId: String?
    }
    struct Subscription: Decodable {
        let workshopId: String
        let subscribed: Bool
    }

    var challenge: URL? {
        guard state == "qr", let raw = challengeUrl, raw.utf8.count < 1024,
              let url = URL(string: raw), url.scheme == "https", url.host == "s.team", url.path.hasPrefix("/q/"),
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        return url
    }

    var downloadFailure: String {
        switch errorCode {
        case "CONTENT_ACCESS_DENIED", "APP_INFO_UNAVAILABLE", "MANIFEST_ACCESS_DENIED":
            "Steam 未授予下载权限，请确认当前账号拥有 Wallpaper Engine。"
        case "WORKSHOP_DETAILS_UNAVAILABLE", "CONTENT_MANIFEST_MISSING":
            "Steam 未提供作品或下载清单，请检查作品是否仍可用。"
        case "NO_CONTENT_SERVER", "MANIFEST_DOWNLOAD_FAILED":
            "无法从 Steam 下载节点获取清单，请稍后重试。"
        case "CHUNK_DOWNLOAD_FAILED", "DOWNLOAD_INTERRUPTED":
            "文件传输中断，请检查网络后重试。"
        case "VALIDATION_FAILED", "PROJECT_JSON_MISSING":
            "下载的壁纸文件不完整，请重试。"
        default: "下载失败，请检查网络和 Steam 授权。"
        }
    }
}

@MainActor @Observable final class WallpaperSteam {
    typealias Item = WallpaperWorkshopPage.Item
    private(set) var loggedIn = false
    private(set) var hasSession = false
    private(set) var code: CGImage?
    private(set) var message: String?
    private(set) var queued: [Item] = []
    private(set) var failed: [Item] = []
    private(set) var current: Item?
    private(set) var progress: Double?
    private(set) var cancelling = false
    private(set) var finishing = false
    private(set) var subscribed = Set<String>()
    private(set) var subscribing: (item: Item, onImport: (@MainActor (URL) -> Void)?)?
    private(set) var backups: [WallpaperDownloads.Backup] = []
    private(set) var managingBackup = false
    @ObservationIgnored private var backupScan = UUID()
    @ObservationIgnored private var backupTask: Task<Void, Never>?
    private(set) var local: [String: WallpaperDownloads.Local] = [:]
    private var task: Task<Void, Never>?
    var signingIn: Bool { !loggedIn && task != nil }

    private enum Signal { case response(WallpaperSteamEvent), cancel, timeout }
    @ObservationIgnored private var transfer: AsyncStream<Signal>.Continuation?
    @ObservationIgnored private var session: ProcessSession<WallpaperSteamEvent>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var toCheck = [String]()
    @ObservationIgnored private var onImport: (@MainActor (URL) -> Void)?
    private let files: WallpaperDownloads
    private let store: Store
    let pages: WallpaperWorkshopPage.Cache
    private let makeProcess: @MainActor () async throws -> Process

    init(store: Store, root: URL = WallpaperDownloads.defaultRoot,
         makeProcess: @escaping @MainActor () async throws -> Process = {
             let process = Process()
             process.executableURL = try await WallpaperRuntime.steamExecutable()
             process.currentDirectoryURL = URL(fileURLWithPath: "/")
             return process
         }) {
        self.store = store
        pages = WallpaperWorkshopPage.Cache(store: store)
        files = WallpaperDownloads(root: root)
        self.makeProcess = makeProcess
    }

    func logout() {
        stop()
        do {
            try store.saveSteamSession(nil)
            hasSession = false
        } catch {
            message = "无法清除 Steam 登录状态，请重试。"
        }
    }

    func stop() {
        generation = UUID()
        task?.cancel()
        task = nil
        backupTask?.cancel()
        backupTask = nil
        managingBackup = false
        transfer?.finish()
        transfer = nil
        session?.stop()
        session = nil
        code = nil
        loggedIn = false
        message = nil
        subscribing = nil
        subscribed.removeAll()
        toCheck.removeAll()
        onImport = nil
        current = nil
        queued.removeAll()
        failed.removeAll()
        backups.removeAll()
        local.removeAll()
        progress = nil
        cancelling = false
        finishing = false
    }

    func inspect(_ items: [Item], library: [WallpaperItem]) async {
        let token = generation
        let status = await files.inspect(items, library: library)
        guard !Task.isCancelled, token == generation else { return }
        local = status
        await refreshBackups()
    }

    private func refreshBackups() async {
        let token = generation, scan = UUID()
        backupScan = scan
        do {
            let versions = try await files.previousVersions()
            guard !Task.isCancelled, token == generation, scan == backupScan else { return }
            backups = versions
        } catch {
            guard !Task.isCancelled, token == generation, scan == backupScan else { return }
            message = "无法读取工坊旧版，请检查目录权限。"
        }
    }

    func startImportBackup(_ backup: WallpaperDownloads.Backup, onImport: @escaping @MainActor (URL) -> Void) {
        guard !managingBackup else { return }
        backupTask = Task { [weak self] in
            await self?.importBackup(backup, onImport: onImport)
        }
    }

    func importBackup(_ backup: WallpaperDownloads.Backup, onImport: @MainActor (URL) -> Void) async {
        guard !managingBackup, backups.contains(backup), SessionActivity.current.active else { return }
        managingBackup = true
        defer { managingBackup = false }
        let token = generation
        let valid = await files.canImport(backup)
        guard !Task.isCancelled, token == generation, backups.contains(backup), SessionActivity.current.active else { return }
        guard valid else {
            message = "旧版已更改或入口无效，请在访达中检查。"
            await refreshBackups()
            return
        }
        onImport(backup.directory)
    }

    func startTrashBackup(_ backup: WallpaperDownloads.Backup, library: [WallpaperItem], activeIDs: Set<String>) {
        guard !managingBackup else { return }
        backupTask = Task { [weak self] in
            await self?.trashBackup(backup, library: library, activeIDs: activeIDs)
        }
    }

    func trashBackup(_ backup: WallpaperDownloads.Backup, library: [WallpaperItem], activeIDs: Set<String>) async {
        guard !managingBackup, backups.contains(backup), SessionActivity.current.active else { return }
        managingBackup = true
        defer { managingBackup = false }
        let token = generation
        do {
            try await files.trash(backup, library: library, activeIDs: activeIDs)
            guard !Task.isCancelled, token == generation else { return }
            message = "已将所选旧版移到废纸篓。"
        } catch {
            guard !Task.isCancelled, token == generation else { return }
            message = (error as? LumenError)?.message ?? "无法将旧版移到废纸篓，请检查目录权限。"
        }
        await refreshBackups()
    }

    func startTrashUnusedBackups(library: [WallpaperItem], activeIDs: Set<String>) {
        guard !managingBackup else { return }
        backupTask = Task { [weak self] in
            await self?.trashUnusedBackups(library: library, activeIDs: activeIDs)
        }
    }

    func trashUnusedBackups(library: [WallpaperItem], activeIDs: Set<String>,
                            move: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) async {
        let targets = backups.filter { !$0.inUse(library: library, activeIDs: activeIDs) }
        guard !managingBackup, !targets.isEmpty, SessionActivity.current.active else { return }
        managingBackup = true
        defer { managingBackup = false }
        let token = generation
        var removed = 0, failedCount = 0
        for backup in targets {
            guard !Task.isCancelled, token == generation, SessionActivity.current.active else { return }
            do {
                try await files.trash(backup, library: library, activeIDs: activeIDs, move: move)
                removed += 1
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                failedCount += 1
            }
        }
        guard !Task.isCancelled, token == generation else { return }
        if failedCount == 0 {
            message = "已将 \(removed) 个未使用的旧版移到废纸篓。"
        } else if removed == 0 {
            message = "无法将未使用的旧版移到废纸篓，请检查目录权限或使用状态。"
        } else {
            message = "已移到废纸篓 \(removed) 个旧版，另有 \(failedCount) 个未能移除。"
        }
        await refreshBackups()
    }

    func check(_ items: [Item]) {
        guard loggedIn else { return }
        toCheck = items.map(\.id)
        pump()
    }

    func login(onlyIfSaved: Bool = false) {
        guard task == nil, !loggedIn, SessionActivity.current.active else { return }
        let saved: WallpaperSteamSession?
        do {
            saved = try store.steamSession()
            hasSession = saved != nil
        } catch {
            hasSession = true
            message = "无法读取登录状态，请退出 Steam 后重新扫码。"
            return
        }
        guard saved != nil || !onlyIfSaved else { return }
        let command = saved == nil ? "loginQr" : "restoreSession"
        let loginId = saved?.loginId ?? UInt32.random(in: 1...UInt32.max)
        message = saved == nil ? "正在启动 Steam 服务…" : "正在恢复 Steam 登录…"
        task = Task { [self] in
            do {
                let process = try await makeProcess()
                try Task.checkCancellation()
                guard SessionActivity.current.active else { throw CancellationError() }
                process.environment = ["DOTNET_EnableDiagnostics": "0", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
                let token = generation
                // After a download acknowledgement no request is waiting to observe EOF.
                process.terminationHandler = { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, token == self.generation, self.loggedIn, !self.finishing else { return }
                        self.disconnect()
                    }
                }
                let awaitingLogin = OSAllocatedUnfairLock(initialState: true)
                session = try ProcessSession(process, limit: 64 * 1024) { [weak self] data in
                    let event = try JSONDecoder().decode(WallpaperSteamEvent.self, from: data)
                    if event.type == "response" {
                        return event.requestId == command && event.success == true ? nil : event
                    }
                    // Only the first login notification is a request reply.
                    if event.type == "authState", event.state == "loggedIn" {
                        return awaitingLogin.withLock { waiting in
                            defer { waiting = false }
                            return waiting ? event : nil
                        }
                    }
                    Task { @MainActor [weak self] in
                        guard let self, token == self.generation else { return }
                        self.update(event)
                    }
                    return nil
                }
                if saved == nil { message = "正在获取登录二维码…" }
                let event = try await request(command, saved: saved, loginId: loginId, timeout: .seconds(saved == nil ? 150 : 90))
                guard event.type == "authState", event.state == "loggedIn" else {
                    disconnect(event)
                    return
                }
                if let saved, let name = event.accountName, name.caseInsensitiveCompare(saved.username) != .orderedSame {
                    disconnect()
                    return
                }
                loggedIn = true
                message = "Steam 已登录。"
                // A successful restore usually omits the existing refresh token.
                if let name = event.accountName ?? saved?.username, let token = event.refreshToken, !token.isEmpty {
                    do {
                        try store.saveSteamSession(.init(username: name, refreshToken: token, loginId: loginId))
                        hasSession = true
                    } catch {
                        message = "Steam 已登录，但无法保存登录状态。"
                    }
                } else if saved == nil {
                    message = "Steam 已登录，本次会话无法保存。"
                }
                code = nil
                task = nil
                pump()
            } catch {
                guard !Task.isCancelled else { return }
                disconnect()
            }
        }
    }

    private func disconnect(_ event: WallpaperSteamEvent? = nil) {
        // Mirage also reports transient Steam failures as AUTH_FAILED.
        if event?.errorCode == "NO_SAVED_SESSION" || (event?.errorCode == "AUTH_FAILED"
            && ["Expired", "Revoked", "InvalidPassword", "InvalidSignature"].contains(event?.message)) {
            logout()
            if !hasSession { message = "Steam 登录已失效，请重新扫码。" }
            return
        }
        let pending = failed + (cancelling ? [] : [current].compactMap { $0 }) + queued
        let cached = local, previous = backups
        stop()
        failed = pending
        local = cached
        backups = previous
        message = hasSession ? "Steam 连接失败，可重试登录或退出后重新扫码。" : "Steam 服务已断开，请重新扫码登录。"
    }

    func subscribe(_ item: Item, onImport: @escaping @MainActor (URL) -> Void) {
        guard loggedIn else { message = "请先登录 Steam，再订阅作品。"; return }
        guard subscribing == nil, !subscribed.contains(item.id), current?.id != item.id,
              !queued.contains(where: { $0.id == item.id }) else { return }
        subscribing = (item, local[item.id] == nil ? onImport : nil)
        pump()
    }

    func download(_ item: Item, onImport: @escaping @MainActor (URL) -> Void) {
        guard loggedIn else { message = "请先登录有下载权限的 Steam 账号。"; return }
        guard subscribing?.item.id != item.id, current?.id != item.id,
              !queued.contains(where: { $0.id == item.id }) else { return }
        self.onImport = onImport
        failed.removeAll { $0.id == item.id }
        queued.append(item)
        pump()
    }

    func cancel(_ item: Item) {
        if current?.id == item.id, !cancelling, !finishing {
            cancelling = true
            transfer?.yield(.cancel)
        } else {
            queued.removeAll { $0.id == item.id }
            failed.removeAll { $0.id == item.id }
        }
    }

    // ProcessSession serializes requests. A download acknowledges immediately, then reports by task ID.
    private func pump() {
        guard loggedIn, task == nil else { return }
        task = Task {
            do {
                while !Task.isCancelled {
                    guard session?.process.isRunning == true else { disconnect(); return }
                    if let (item, afterDownload) = subscribing {
                        message = "正在订阅…"
                        let reply = try await request("subscribe", id: item.id)
                        subscribing = nil
                        guard reply.success == true, reply.data?.subscribed == true, reply.data?.workshopId == item.id else {
                            message = "订阅失败，请检查 Steam 账号权限。"
                            continue
                        }
                        subscribed.insert(item.id)
                        if let afterDownload, local[item.id] == nil {
                            download(item, onImport: afterDownload)
                            message = "已订阅，已加入下载队列。"
                        } else { message = "已订阅该作品。" }
                    } else if !queued.isEmpty {
                        let item = queued.removeFirst()
                        current = item
                        try await downloadNext(item)
                        try Task.checkCancellation()
                        current = nil
                        cancelling = false
                    } else if !toCheck.isEmpty {
                        let ids = toCheck
                        toCheck = []
                        let reply = try await request("checkSubscriptionStates", ids: ids)
                        if reply.success == true, let states = reply.data?.items {
                            for state in states where ids.contains(state.workshopId) {
                                if state.subscribed { subscribed.insert(state.workshopId) }
                                else { subscribed.remove(state.workshopId) }
                            }
                        } else { message = "暂时无法同步订阅状态。" }
                    } else {
                        task = nil
                        return
                    }
                }
            } catch {
                if !Task.isCancelled { disconnect() }
            }
        }
    }

    private func downloadNext(_ item: Item) async throws {
        let stream = AsyncStream<Signal>.makeStream()
        transfer = stream.continuation
        let taskID = UUID().uuidString
        downloadID = taskID
        var timer = Task {
            try await Task.sleep(for: .seconds(1800))
            stream.continuation.yield(.timeout)
        }
        defer {
            timer.cancel()
            stream.continuation.finish()
            if taskID == downloadID {
                transfer = nil
                progress = nil
                finishing = false
            }
        }
        message = "正在获取下载清单…"
        do {
            let scratch = try await files.stage()
            defer { Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: scratch) } }
            try Task.checkCancellation()
            guard !cancelling else { message = "已取消下载。"; return }
            let ack = try await request("download", id: item.id, taskID: taskID, root: scratch.path)
            guard ack.success == true else { throw LumenError(ack.downloadFailure) }
            for await signal in stream.stream {
                try Task.checkCancellation()
                switch signal {
                case .timeout: throw URLError(.timedOut)
                case .cancel:
                    _ = try await request("cancelDownload", taskID: taskID)
                    timer.cancel()
                    timer = Task {
                        try await Task.sleep(for: .seconds(15))
                        stream.continuation.yield(.timeout)
                    }
                case .response(let event):
                    if cancelling || event.state == "cancelled" { message = "已取消下载。"; return }
                    guard event.state == "completed" else { throw LumenError(event.downloadFailure) }
                    finishing = true
                    message = "正在校验作品…"
                    let (destination, backup) = try await files.install(item, from: scratch)
                    try Task.checkCancellation()
                    local[item.id] = .init(directory: destination, damaged: false, newer: false)
                    message = backup == nil ? "已下载 \(item.title)" : "已更新并保留旧版。"
                    onImport?(destination)
                    if backup != nil { await refreshBackups() }
                    return
                }
            }
        } catch {
            if Task.isCancelled || error is URLError || error is CancellationError || error is POSIXError { throw error }
            if cancelling { message = "已取消下载。"; return }
            failed.append(item)
            message = (error as? LumenError)?.message ?? "校验或安装失败，请检查目录与磁盘空间。"
        }
    }

    @ObservationIgnored private var downloadID = ""

    private func request(_ command: String, id: String? = nil, ids: [String]? = nil, taskID: String? = nil,
                         root: String? = nil, saved: WallpaperSteamSession? = nil, loginId: UInt32? = nil,
                         timeout: Duration = .seconds(45)) async throws -> WallpaperSteamEvent {
        guard let session else { throw URLError(.notConnectedToInternet) }
        var body: [String: Any] = ["command": command, "requestId": command]
        body["workshopId"] = id
        body["workshopIds"] = ids
        body["taskId"] = taskID
        body["outputRoot"] = root
        body["loginId"] = loginId
        body["username"] = saved?.username
        body["refreshToken"] = saved?.refreshToken
        var bytes = try JSONSerialization.data(withJSONObject: body)
        bytes.append(10)
        let event = try await session.request(bytes, timeout: timeout)
        try Task.checkCancellation()
        guard SessionActivity.current.active, event.errorCode != "NOT_AUTHENTICATED",
              event.requestId == command || (loginId != nil && event.state == "loggedIn") else {
            throw URLError(.userAuthenticationRequired)
        }
        return event
    }

    private func update(_ event: WallpaperSteamEvent) {
        if event.type == "authState" {
            if let url = event.challenge, !loggedIn {
                code = LumenStyle.qrCode(url)
                message = "等待 Steam 手机应用确认…"
            } else if ["failed", "loggedOut", "reconnecting"].contains(event.state) { disconnect(event) }
        } else if event.type == "downloadState", event.taskId == downloadID, let transfer, !finishing {
            if ["completed", "failed", "cancelled"].contains(event.state) {
                transfer.yield(.response(event))
            } else if !cancelling, let total = event.totalBytes, total > 0, let bytes = event.receivedBytes {
                progress = Double(min(total, max(0, bytes))) / Double(total)
                message = event.state == "validating" ? "正在校验作品…" : "正在下载 \(current?.title ?? "")"
            }
        }
    }
}
