import SwiftUI

struct WallpaperWorkshopPage: Codable, Sendable {
    struct Item: Identifiable, Codable, Sendable {
        let id: String
        let title: String
        let kind: String
        let size: Int64
        let preview: URL?
        let updated: TimeInterval?
        var coverKey: String? { preview.map { "\($0.absoluteString)#\(updated?.description ?? "")" } }
        func hasUpdate(since date: Date?) -> Bool {
            guard let date, let updated else { return false }
            return updated > date.timeIntervalSince1970
        }
        var link: URL { URL(string: "https://steamcommunity.com/sharedfiles/filedetails/?id=\(id)")! }
        var validCachedItem: Bool {
            guard let number = UInt64(id), number > 0, String(number) == id,
                  !title.isEmpty, title.count <= 180, ["Scene", "Video", "Web"].contains(kind),
                  size >= 0 else { return false }
            return preview == Self.thumbnail(preview?.absoluteString)
        }

        init?(_ row: [String: Any]) {
            guard row["consumer_appid"] as? Int == 431960, row["file_type"] as? Int == 0,
                  row["banned"] as? Bool == false,
                  let id = row["publishedfileid"] as? String, let number = UInt64(id), number > 0, String(number) == id,
                  let title = row["title"] as? String, !title.isEmpty,
                  let tags = row["tags"] as? [[String: Any]] else { return nil }
            let names = Set(tags.compactMap { $0["tag"] as? String })
            guard names.contains("Everyone"), names.isDisjoint(with: ["Mature", "Questionable"]),
                  let kind = ["Scene", "Video", "Web"].first(where: names.contains) else { return nil }
            self.id = id
            self.title = String(title.prefix(180))
            self.kind = kind
            size = max(0, Int64(row["file_size"] as? String ?? "") ?? 0)
            preview = Self.thumbnail(row["preview_url"] as? String)
            updated = row["time_updated"] as? Double
        }

        private static func thumbnail(_ raw: String?) -> URL? {
            guard let raw, raw.utf8.count <= 1024, var url = URLComponents(string: raw),
                  url.scheme == "https", url.host == "images.steamusercontent.com",
                  url.port == nil, url.user == nil, url.password == nil, url.fragment == nil,
                  url.percentEncodedPath.hasPrefix("/ugc/"),
                  url.percentEncodedPath.utf8.allSatisfy({ $0 == 47 || (48...57).contains($0)
                      || (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
            url.query = "ima=fit&impolicy=Letterbox&imw=320&imh=180"
            return url.url
        }
    }

    let items: [Item]
    let pages: Int
    static let kinds = ["": "全部类型", "Scene": "场景", "Video": "视频", "Web": "网页"]

    @MainActor final class Cache {
        struct Entry: Codable {
            let page: WallpaperWorkshopPage
            let date: Date
        }
        private let home = WallpaperWorkshopPage.url(text: "", kind: "", page: 1)
        private let store: Store
        private var entries: [URL: Entry] = [:]

        init(store: Store) { self.store = store }

        func entry(for url: URL, now: Date = .now) -> Entry? {
            if url == home, entries[url] == nil, let raw = try? store.get("steam_workshop_home"),
               !raw.isEmpty, raw.utf8.count <= 512 * 1024,
               let entry = try? JSONDecoder().decode(Entry.self, from: Data(raw.utf8)),
               (1...1000).contains(entry.page.pages), entry.page.items.count <= 100,
               Set(entry.page.items.map(\.id)).count == entry.page.items.count,
               entry.page.items.allSatisfy(\.validCachedItem) {
                entries[url] = entry
            }
            guard let entry = entries[url], (0...86_400).contains(now.timeIntervalSince(entry.date)) else { return nil }
            return entry
        }

        func save(_ page: WallpaperWorkshopPage, for url: URL, now: Date = .now) {
            if entries[url] == nil, entries.count >= 24, let oldest = entries.min(by: { $0.value.date < $1.value.date }) {
                entries[oldest.key] = nil
            }
            let entry = Entry(page: page, date: now)
            entries[url] = entry
            // Only persist the public home page. Searches and detail queries stay in memory.
            if url == home, let data = try? JSONEncoder().encode(entry) {
                try? store.set("steam_workshop_home", String(decoding: data, as: UTF8.self))
            }
        }
    }
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 35
        return URLSession(configuration: config)
    }()

    private static func workshopID(_ text: String) -> String? {
        if (7...20).contains(text.utf8.count), let number = UInt64(text), String(number) == text { return text }
        guard text.utf8.count <= 2048, let link = URLComponents(string: text), link.scheme == "https",
              link.host == "steamcommunity.com", link.user == nil, link.password == nil, link.port == nil,
              ["/sharedfiles/filedetails", "/sharedfiles/filedetails/"].contains(link.path),
              let id = link.queryItems?.first(where: { $0.name == "id" })?.value,
              let number = UInt64(id), number > 0, String(number) == id else { return nil }
        return id
    }

    static func url(text: String, kind: String, page: Int) -> URL {
        if let id = workshopID(text) { return URL(string: "https://steamcommunity.com/sharedfiles/filedetails/?id=\(id)")! }
        var url = URLComponents(string: "https://steamcommunity.com/workshop/browse/")!
        var query = [URLQueryItem(name: "appid", value: "431960"), .init(name: "browsesort", value: "trend"),
                     .init(name: "section", value: "readytouseitems"), .init(name: "l", value: "schinese"),
                     .init(name: "searchtext", value: String(text.prefix(100))),
                     .init(name: "requiredtags[]", value: "Everyone")]
        if !kind.isEmpty { query.append(.init(name: "requiredtags[]", value: kind)) }
        query.append(.init(name: "p", value: String(page)))
        url.queryItems = query
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url.url!
    }

    enum Failure: Error {
        case http(Int), format, network

        var message: String {
            switch self {
            case .http(429): "Steam 请求过于频繁，请稍后重试"
            case .http(let code): "Steam 暂时无法提供作品列表（HTTP \(code)）"
            case .format: "Steam 返回的页面缺少有效的作品列表"
            case .network: "暂时无法连接 Steam 创意工坊，请检查网络"
            }
        }
    }

    typealias Send = @Sendable (URLRequest, Int) async throws -> (Data, Int)
    static func load(_ url: URL, send: Send = { try await ModelClient.send($0, session: session, limit: $1) }) async throws -> Self {
        for attempt in 0...1 {
            try Task.checkCancellation()
            do {
                return try await fetch(url, send: send)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                let failure = error as? Failure ?? (error is LumenError ? .network : .format)
                if case .http(let status) = failure, status != 408 && !(500...599).contains(status) { throw failure }
                guard attempt == 0, !(error is ModelClient.ResponseTooLarge) else { throw failure }
                try await Task.sleep(for: .milliseconds(650))
            }
        }
        throw Failure.network
    }

    private static func fetch(_ url: URL, send: Send) async throws -> Self {
        if let id = workshopID(url.absoluteString) {
            var request = URLRequest(url: URL(string: "https://api.steampowered.com/ISteamRemoteStorage/GetPublishedFileDetails/v1/")!)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("itemcount=1&publishedfileids%5B0%5D=\(id)".utf8)
            let (data, status) = try await send(request, 512 * 1024)
            guard status == 200 else { throw Failure.http(status) }
            guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let response = envelope["response"] as? [String: Any],
                  let rows = response["publishedfiledetails"] as? [[String: Any]] else { throw URLError(.badServerResponse) }
            guard var row = rows.first, row["result"] as? Int == 1, row["publishedfileid"] as? String == id,
                  row["banned"] as? Int == 0 else { return Self(items: [], pages: 1) }
            row["consumer_appid"] = row["consumer_app_id"]
            row["file_type"] = 0
            row["banned"] = false
            return Self(items: [row].compactMap(Item.init), pages: 1)
        }
        let (data, status) = try await send(URLRequest(url: url), 4 * 1024 * 1024)
        guard status == 200 else { throw Failure.http(status) }
        return try parse(data)
    }

    final class Cover: Sendable {
        let still: CGImage
        let animation: Data?
        init(still: CGImage, animation: Data?) {
            self.still = still
            self.animation = animation
        }
    }

    @MainActor private static let covers: NSCache<NSString, Cover> = {
        let cache = NSCache<NSString, Cover>()
        cache.countLimit = 80
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    @MainActor static func cover(_ item: Item) async -> Cover? {
        guard let url = item.preview, let key = item.coverKey else { return nil }
        if let cached = covers.object(forKey: key as NSString) { return cached }
        guard let cover = await loadCover(url), !Task.isCancelled else { return nil }
        let cost = cover.still.bytesPerRow * cover.still.height + (cover.animation?.count ?? 0)
        covers.setObject(cover, forKey: key as NSString, cost: cost)
        return cover
    }

    private static func loadCover(_ url: URL) async -> Cover? {
        guard let (data, status) = try? await ModelClient.send(
            URLRequest(url: url), session: session, limit: 4 * 1024 * 1024
        ), status == 200, !Task.isCancelled else { return nil }
        return decodeCover(data)
    }

    static func decodeCover(_ data: Data) -> Cover? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 400, kCGImageSourceShouldCacheImmediately: true]
        guard let still = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let count = CGImageSourceGetCount(source)
        var animation: Data?
        if CGImageSourceGetType(source) as String? == "com.compuserve.gif", (2...300).contains(count),
           let props = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
           let canvas = props[kCGImagePropertyGIFDictionary] as? [CFString: Any],
           let width = canvas[kCGImagePropertyGIFCanvasPixelWidth] as? Int,
           let height = canvas[kCGImagePropertyGIFCanvasPixelHeight] as? Int,
           (1...800).contains(width), (1...800).contains(height), width * height * count <= 16_000_000 {
            animation = data
        }
        return Cover(still: still, animation: animation)
    }

    // Steam embeds its public search results as JSON inside a second, serialized query cache.
    static func parse(_ data: Data) throws -> Self {
        let html = String(decoding: data, as: UTF8.self)
        guard let marker = html.range(of: #"id="valve-ssr-data""#),
              let start = html[marker.upperBound...].firstIndex(of: ">"),
              let end = html[start...].range(of: "</script>"),
              let root = try JSONSerialization.jsonObject(with: Data(html[html.index(after: start)..<end.lowerBound].utf8)) as? [String: Any],
              let context = root["renderContext"] as? [String: Any], let raw = context["queryData"] as? String,
              let cache = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let queries = cache["queries"] as? [[String: Any]],
              let result = queries.first(where: { ($0["queryKey"] as? [Any])?.first as? String == "workshop_browse" }),
              let state = result["state"] as? [String: Any], let page = state["data"] as? [String: Any],
              page["eresult"] as? Int == 1 else { throw URLError(.cannotParseResponse) }
        if page["total_count"] as? Int == 0 { return Self(items: [], pages: 1) }
        guard let rows = page["results"] as? [[String: Any]], let pages = page["total_pages"] as? Int else {
            throw URLError(.cannotParseResponse)
        }
        var seen = Set<String>()
        return Self(items: rows.prefix(100).compactMap(Item.init).filter { seen.insert($0.id).inserted },
                    pages: min(1000, max(1, pages)))
    }
}

struct WallpaperWorkshop: View {
    let steam: WallpaperSteam
    let library: [WallpaperItem]
    let importing: Bool
    let activeIDs: Set<String>
    let onImport: @MainActor (URL) -> Void
    @State private var search = ""
    @State private var term = ""
    @State private var kind = ""
    @State private var page = 1
    @State private var result: WallpaperWorkshopPage?
    @State private var failure: String?
    @State private var retry = 0
    @State private var pendingTrash: WallpaperDownloads.Backup?
    @State private var confirmTrashUnused = false
    private var url: URL { WallpaperWorkshopPage.url(text: term, kind: kind, page: page) }
    private var items: [WallpaperWorkshopPage.Item] { result?.items ?? [] }
    private var unusedBackupCount: Int {
        steam.backups.count { !$0.inUse(library: library, activeIDs: activeIDs) }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                TextField("搜索壁纸，或粘贴 Steam 作品链接、ID", text: $search)
                    .textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 30).lumenField()
                    .onSubmit(searchItems)
                Button("搜索", action: searchItems)
                Picker("类型", selection: $kind) {
                    ForEach(["", "Scene", "Video", "Web"], id: \.self) { key in
                        Text(WallpaperWorkshopPage.kinds[key]!).tag(key)
                    }
                }.labelsHidden().frame(width: 96).onChange(of: kind) { page = 1 }
                if !steam.backups.isEmpty {
                    Menu("旧版 \(steam.backups.count)") {
                        backupActions(steam.backups)
                        if unusedBackupCount >= 2 {
                            Divider()
                            Button("清理全部未使用旧版（\(unusedBackupCount)）…", role: .destructive) {
                                confirmTrashUnused = true
                            }.disabled(importing || steam.managingBackup)
                        }
                    }
                    .fixedSize().help("查看、入库或清理工坊旧版")
                }
                if !steam.loggedIn && !steam.signingIn {
                    Button(steam.hasSession ? "重试登录" : "扫码登录 Steam") { steam.login() }
                }
                if steam.loggedIn || steam.hasSession {
                    Button("退出 Steam") { steam.logout() }.disabled(steam.current != nil)
                }
            }
            if let failure, result != nil, steam.code == nil {
                HStack {
                    Text(failure).foregroundStyle(.secondary)
                    Button("重试") { retry += 1 }
                }.font(.system(size: 12))
            }
            Group {
                if let code = steam.code {
                    VStack(spacing: 10) {
                        Image(decorative: code, scale: 1).interpolation(.none).resizable()
                            .frame(width: 168, height: 168).padding(14).background(.white, in: LumenStyle.card)
                            .accessibilityLabel("Steam 登录二维码")
                        Text("使用 Steam 手机应用扫码确认").fontWeight(.medium)
                        Text("登录状态将加密保存在本机，退出 Steam 即可清除").foregroundStyle(.secondary)
                    }
                } else if let failure, result == nil {
                    VStack {
                        Text(failure).foregroundStyle(.secondary)
                        Button("重试") { retry += 1 }
                    }
                } else if let result {
                    if result.items.isEmpty {
                        Text("当前页没有可用的壁纸").foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 175), spacing: 10)], spacing: 10) {
                                ForEach(result.items) { item in card(item) }
                            }
                        }.id(url)
                    }
                } else {
                    ProgressView("正在加载创意工坊…")
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                if steam.signingIn || (steam.current != nil && steam.progress == nil) {
                    ProgressView().controlSize(.small)
                } else if let value = steam.progress {
                    ProgressView(value: value).frame(width: 78)
                    Text(value, format: .percent).monospacedDigit()
                }
                Text(steam.message ?? "仅展示全年龄作品。下载需要有权限的 Steam 账号。")
                    .lineLimit(1).foregroundStyle(.secondary).help(steam.message ?? "")
                if steam.signingIn { Button("取消") { steam.stop() } }
                if let current = steam.current {
                    Button("取消下载") { steam.cancel(current) }.disabled(steam.cancelling || steam.finishing)
                }
                if !steam.queued.isEmpty || !steam.failed.isEmpty {
                    Menu("排队 \(steam.queued.count) · 失败 \(steam.failed.count)") {
                        ForEach(steam.queued) { item in Button("取消 · \(item.title)") { steam.cancel(item) } }
                        ForEach(steam.failed) { item in
                            Button("重试 · \(item.title)") { steam.download(item, onImport: onImport) }
                            Button("移除 · \(item.title)") { steam.cancel(item) }
                        }
                    }.fixedSize()
                }
                Spacer()
                Link("Steam 网页", destination: url)
                Button("上一页") { page -= 1 }.disabled(page == 1)
                Text("\(page) / \(result?.pages ?? page)").monospacedDigit()
                Button("下一页") { page += 1 }.disabled(page >= (result?.pages ?? page))
            }.font(.system(size: 12)).controlSize(.small)
        }
        .buttonStyle(LumenButton(.secondary))
        .alert("将这个旧版移到废纸篓？", isPresented: Binding(
            get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }
        ), presenting: pendingTrash) { backup in
            Button("取消", role: .cancel) {}
            Button("移到废纸篓", role: .destructive) {
                steam.startTrashBackup(backup, library: library, activeIDs: activeIDs)
            }
        } message: { backup in
            Text("\(backupLabel(backup))\n仅移动所选的旧版目录，保留当前版本及其他旧版。")
        }
        .alert("清理全部未使用的旧版？", isPresented: $confirmTrashUnused) {
            Button("取消", role: .cancel) {}
            Button("全部移到废纸篓", role: .destructive) {
                steam.startTrashUnusedBackups(library: library, activeIDs: activeIDs)
            }
        } message: {
            Text("将把 \(unusedBackupCount) 个未入库且未使用的旧版移到废纸篓。当前版本和已入库旧版不受影响。")
        }
        .onAppear { steam.login(onlyIfSaved: true) }
        .task(id: "\(url.absoluteString)#\(retry)") { await load(url) }
        .task(id: items.map(\.id) + [steam.loggedIn ? "online" : "offline"]) {
            await steam.inspect(items, library: library)
        }
        .onChange(of: steam.loggedIn) { _, active in if active { steam.check(items) } }
        .onDisappear { steam.stop() }
    }

    private func backupLabel(_ backup: WallpaperDownloads.Backup) -> String {
        let id = backup.workshopID
        let title = items.first { $0.id == id }?.title ?? library.first { $0.directory.lastPathComponent == id }?.title
        return "\(title.map { "\($0) · " } ?? "")\(id) · \(backup.modified.formatted(date: .numeric, time: .standard))"
    }

    private func backupActions(_ versions: [WallpaperDownloads.Backup]) -> some View {
        ForEach(versions) { backup in
            let inUse = backup.inUse(library: library, activeIDs: activeIDs)
            let disabled = inUse || importing || steam.managingBackup
            Menu(backupLabel(backup)) {
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([backup.directory]) }
                Button(inUse ? "已入库或正在使用" : "作为独立壁纸入库") {
                    steam.startImportBackup(backup, onImport: onImport)
                }.disabled(disabled)
                Button("移到废纸篓…", role: .destructive) { pendingTrash = backup }
                    .disabled(disabled)
            }
        }
    }

    private func searchItems() {
        term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        page = 1
        retry += 1
    }

    private func load(_ url: URL) async {
        guard !Task.isCancelled, url == self.url else { return }
        let cached = steam.pages.entry(for: url)
        result = cached?.page
        failure = nil
        if let cached {
            steam.check(cached.page.items)
            if Date.now.timeIntervalSince(cached.date) < 120 { return }
        }
        do {
            let value = try await WallpaperWorkshopPage.load(url)
            guard !Task.isCancelled, url == self.url else { return }
            steam.pages.save(value, for: url)
            result = value
            steam.check(value.items)
        } catch {
            guard !Task.isCancelled, url == self.url else { return }
            let reason = (error as? WallpaperWorkshopPage.Failure)?.message ?? "无法读取 Steam 创意工坊"
            failure = reason + (cached.map { "，显示 \($0.date.formatted(date: .abbreviated, time: .shortened)) 的缓存" } ?? "")
        }
    }

    private func card(_ item: WallpaperWorkshopPage.Item) -> some View {
        let local = steam.local[item.id]
        let active = activeIDs.contains { path in
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
            return dir.lastPathComponent == item.id && dir.deletingLastPathComponent().lastPathComponent == "431960"
        }
        let subscribed = steam.subscribed.contains(item.id)
        return VStack(alignment: .leading, spacing: 6) {
            Link(destination: item.link) {
                ZStack(alignment: .bottomLeading) {
                    WorkshopCover(item: item)
                    Text(WallpaperWorkshopPage.kinds[item.kind] ?? item.kind)
                        .font(.caption).foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.6), in: Capsule()).padding(6)
                }.frame(height: 100).clipShape(LumenStyle.control)
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 5) {
                        if active { Text("使用中") }
                        if let local {
                            Text(local.damaged ? "待修复" : local.newer ? "可更新" : "已下载")
                        }
                    }.font(.caption).foregroundStyle(.white).padding(5)
                        .background(active || local != nil ? .black.opacity(0.72) : .clear, in: Capsule()).padding(5)
                }
                .contentShape(Rectangle())
            }.buttonStyle(.plain).help("在 Steam 查看作品").accessibilityLabel(item.title)
            HStack(spacing: 5) {
                Text(verbatim: item.title).fontWeight(.medium).lineLimit(1).help(item.title)
                Spacer(minLength: 0)
                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary).fixedSize()
            }
            HStack(spacing: 5) {
                let pending = steam.subscribing?.item.id == item.id
                let downloading = steam.current?.id == item.id
                let queued = steam.queued.contains { $0.id == item.id }
                if subscribed {
                    Text("已订阅").font(.caption).foregroundStyle(LumenStyle.mint)
                } else if pending {
                    Text(steam.current == nil ? "订阅中…" : "等待订阅…").foregroundStyle(.secondary)
                } else if !downloading && !queued {
                    Button(local == nil ? "订阅并下载" : "订阅") { steam.subscribe(item, onImport: onImport) }
                        .buttonStyle(LumenButton(local == nil ? .primary : .secondary))
                        .disabled(steam.subscribing != nil)
                }
                Spacer(minLength: 0)
                if downloading {
                    Button("取消") { steam.cancel(item) }.disabled(steam.cancelling || steam.finishing)
                } else if queued {
                    Button("排队中") { steam.cancel(item) }.help("取消排队")
                } else if pending {
                    ProgressView().controlSize(.small).frame(height: 25)
                } else if let local, !local.damaged && !local.newer {
                    Button("入库") { onImport(local.directory) }
                } else {
                    let retry = steam.failed.contains { $0.id == item.id }
                    let action = local?.damaged == true ? "修复" : local?.newer == true ? "更新" : subscribed ? "下载" : "仅下载"
                    Button(retry ? "重试" : action) {
                        steam.download(item, onImport: onImport)
                    }.buttonStyle(LumenButton(subscribed || local != nil ? .primary : .secondary))
                }
                let versions = steam.backups.filter { $0.workshopID == item.id }
                if !versions.isEmpty {
                    Menu { backupActions(versions) } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("管理旧版").accessibilityLabel("管理 \(versions.count) 个旧版")
                }
            }.controlSize(.small)
        }.padding(7).lumenCard().accessibilityElement(children: .contain)
    }
}

private struct WorkshopCover: View {
    let item: WallpaperWorkshopPage.Item
    @State private var cover: WallpaperWorkshopPage.Cover?
    @State private var frame: CGImage?
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        Color.primary.opacity(0.06).overlay {
            if let cover {
                Image(decorative: frame ?? cover.still, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }.clipped().onHover { hovering = $0 }
        .task(id: item.coverKey) {
            cover = nil
            let loaded = await WallpaperWorkshopPage.cover(item)
            if !Task.isCancelled { cover = loaded }
        }
        .task(id: hovering && !reduced && cover?.animation != nil ? item.coverKey : nil) {
            frame = nil
            guard hovering, !reduced, let data = cover?.animation else { return }
            await WallpaperPreview.animate({ CGImageSourceCreateWithData(data as CFData, nil) }) { image in
                if !Task.isCancelled { frame = image }
            }
        }
    }
}
