import Foundation

struct CloudSong: Identifiable, Equatable, Sendable {
    let id: Int64
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let artwork: URL?

    init(id: Int64, title: String, artist: String, album: String, duration: TimeInterval, artwork: URL?) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.artwork = artwork
    }
}

enum CloudMusicCatalog {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config)
    }()

    static func request(_ path: String, form: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://music.163.com/api/")!.appending(path: path),
                                 timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.httpBody = Data(form.utf8)
        return request
    }

    static func searchRequest(_ query: String) throws -> URLRequest? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return nil }
        guard term.utf8.count <= 1024, let encoded = term.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw LumenError("请缩短网易云音乐搜索词。")
        }
        return request("search/get/web", form: "s=\(encoded)&type=1&limit=30&offset=0&total=true", timeout: 8)
    }

    static func send(_ request: URLRequest, session: URLSession = session, limit: Int = 1024 * 1024) async throws -> Data {
        let response: (data: Data, status: Int)
        do {
            response = try await ModelClient.send(request, session: session, limit: limit)
        } catch is CancellationError {
            throw CancellationError()
        } catch is ModelClient.ResponseTooLarge {
            throw LumenError("网易云音乐返回的数据过大。")
        } catch {
            throw LumenError("无法连接网易云音乐，请检查网络后重试。")
        }
        guard response.status == 200 else { throw LumenError("网易云音乐请求失败（HTTP \(response.status)）。") }
        return response.data
    }

    static func search(_ query: String, account: (any CloudMusicSession)?,
                       session: URLSession = session) async throws -> [CloudSong] {
        try Task.checkCancellation()
        guard try searchRequest(query) != nil else { return [] }
        guard let account else { return [] }
        guard let matches = try await account.search(query) else {
            throw LumenError("无法识别网易云音乐的搜索结果。")
        }
        let playable = Array(matches.filter { $0.playable && $0.id > 0 }.prefix(30))
        guard !playable.isEmpty else { return [] }
        try Task.checkCancellation()
        let detail = await fetchMissingArtwork(for: playable, session: session)
        return merge(playable, detail: detail)
    }

    static func recommendations(account: any CloudMusicSession,
                                session: URLSession = session) async throws -> [CloudSong] {
        try Task.checkCancellation()
        let matches = try await account.recommendations()
        let playable = matches.filter { $0.playable && $0.id > 0 }
        guard !playable.isEmpty else { return [] }
        try Task.checkCancellation()
        let detail = await fetchMissingArtwork(for: playable, session: session)
        return merge(playable, detail: detail, limit: nil)
    }

    static func playlistTracks(_ playlistID: String, offset: Int, limit: Int = 50,
                               account: any CloudMusicSession,
                               session: URLSession = session) async throws -> (songs: [CloudSong], nextOffset: Int, hasMore: Bool) {
        var currentOffset = max(0, offset)
        var collected: [CloudMusicSearchMatch] = []
        var hasMore = false
        // Advance past up to 3 consecutive pages if every track on a page is unplayable.
        for _ in 0..<3 {
            try Task.checkCancellation()
            let page = try await account.playlistTracks(playlistID, offset: currentOffset, limit: limit)
            currentOffset += page.rawCount
            hasMore = page.hasMore && page.rawCount > 0
            let playable = page.matches.filter { $0.playable && $0.id > 0 }
            collected.append(contentsOf: playable)
            if !collected.isEmpty || !hasMore { break }
        }
        guard !collected.isEmpty else { return ([], currentOffset, hasMore) }
        try Task.checkCancellation()
        let detail = await fetchMissingArtwork(for: collected, session: session)
        return (merge(collected, detail: detail, limit: nil), currentOffset, hasMore)
    }

    private static func fetchMissingArtwork(for matches: [CloudMusicSearchMatch], session: URLSession) async -> Data? {
        let missingArtworkIDs = matches.compactMap { match -> Int64? in
            match.artwork == nil && match.id > 0 ? match.id : nil
        }
        guard !missingArtworkIDs.isEmpty else { return nil }
        do {
            return try await send(detailRequest(missingArtworkIDs), session: session)
        } catch {
            return nil
        }
    }

    static func merge(_ matches: [CloudMusicSearchMatch], detail: Data?, limit: Int? = 30) -> [CloudSong] {
        var detailed = [Int64: CloudSong]()
        if let detail, let parsed = try? parse(detail) {
            for song in addingArtwork(to: parsed, detail: detail) { detailed[song.id] = song }
        }
        let playable = matches.filter { $0.playable && $0.id > 0 }
        let slice = limit.map { Array(playable.prefix($0)) } ?? playable
        return slice.compactMap { match in
            if let song = detailed[match.id] {
                return CloudSong(id: song.id, title: song.title, artist: song.artist, album: song.album,
                                 duration: song.duration, artwork: song.artwork ?? match.artwork)
            }
            guard !match.title.isEmpty else { return nil }
            return CloudSong(id: match.id, title: match.title, artist: match.artist, album: match.album,
                             duration: match.duration, artwork: match.artwork)
        }
    }

    private static func detailRequest(_ ids: [Int64]) -> URLRequest {
        request("song/detail", form: "ids=%5B\(ids.map(String.init).joined(separator: ","))%5D", timeout: 3)
    }

    static func parse(_ data: Data) throws -> [CloudSong] {
        struct Name: Decodable { let name: String }
        struct Row: Decodable {
            let id: Int64
            let name: String
            let artists: [Name]
            let album: Name
            let duration: Int
        }
        struct Result: Decodable { let songCount: Int?; let songs: [Row]? }
        struct Reply: Decodable { let code: Int; let result: Result?; let songs: [Row]? }
        let invalid = LumenError("无法识别网易云音乐的搜索结果。")
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw invalid }
        guard reply.code == 200 else { throw LumenError("网易云音乐搜索失败（\(reply.code)），请稍后重试。") }
        let rows = reply.result?.songs ?? reply.songs
        guard rows != nil || reply.result?.songCount == 0 else { throw invalid }
        var seen = Set<Int64>()
        return (rows ?? []).prefix(30).compactMap { row in
            guard row.id > 0, !row.name.isEmpty, row.duration >= 0, seen.insert(row.id).inserted else { return nil }
            return CloudSong(id: row.id, title: row.name, artist: row.artists.map(\.name).joined(separator: " / "),
                             album: row.album.name, duration: Double(row.duration) / 1000, artwork: nil)
        }
    }

    static func cdn(_ raw: String?) -> URLComponents? {
        guard let raw, var url = URLComponents(string: raw, encodingInvalidCharacters: false),
              let host = url.percentEncodedHost?.lowercased(), host.hasSuffix(".music.126.net"),
              !host.hasPrefix("."), !host.contains("%"), !host.contains(".."),
              url.scheme == "http" || url.scheme == "https",
              url.user == nil, url.password == nil, url.port == nil, !url.path.isEmpty else { return nil }
        url.scheme = "https"
        url.fragment = nil
        return url
    }

    static func artwork(_ raw: String?) -> URL? {
        guard var url = cdn(raw) else { return nil }
        url.query = "param=256y256"
        return url.url
    }

    static func addingArtwork(to songs: [CloudSong], detail: Data) -> [CloudSong] {
        struct Album: Decodable { let picUrl: String? }
        struct Row: Decodable { let id: Int64; let album: Album? }
        struct Reply: Decodable { let code: Int; let songs: [Row] }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: detail), reply.code == 200 else { return songs }
        var covers = [Int64: URL]()
        for row in reply.songs {
            if let cover = artwork(row.album?.picUrl) { covers[row.id] = cover }
        }
        return songs.map { song in
            guard let cover = covers[song.id] else { return song }
            return CloudSong(id: song.id, title: song.title, artist: song.artist, album: song.album,
                             duration: song.duration, artwork: cover)
        }
    }
}
