import Foundation
import os

struct CloudPlaylist: Identifiable, Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case favorite
        case created
        case collected
    }

    let id: String
    let name: String
    let trackCount: Int
    let artwork: URL?
    let creator: String
    let kind: Kind

    init(id: String, name: String, trackCount: Int, artwork: URL?, creator: String = "", kind: Kind = .created) {
        self.id = id
        self.name = name
        self.trackCount = max(0, trackCount)
        self.artwork = artwork
        self.creator = creator
        self.kind = kind
    }
}

struct CloudMusicTrackPage: Equatable, Sendable {
    let matches: [CloudMusicSearchMatch]
    let rawCount: Int
    let hasMore: Bool
}

struct CloudMusicSearchMatch: Equatable, Sendable {
    let id: Int64
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let artwork: URL?
    let playable: Bool

    init(id: Int64, title: String, artist: String, album: String,
         duration: TimeInterval, artwork: URL?, playable: Bool = true) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.artwork = artwork
        self.playable = playable
    }
}

enum CloudMusicQuality: String, CaseIterable, Equatable, Sendable {
    case highest
    case jymaster
    case hires
    case lossless
    case exhigh
    case higher
    case standard

    var title: String {
        switch self {
        case .highest: "自动最高"
        case .jymaster: "超清母带"
        case .hires: "Hi-Res"
        case .lossless: "无损 SQ"
        case .exhigh: "极高 HQ"
        case .higher: "较高"
        case .standard: "标准"
        }
    }

    var shortLabel: String {
        switch self {
        case .highest: "最高"
        case .jymaster: "母带"
        case .hires: "Hi-Res"
        case .lossless: "无损"
        case .exhigh: "极高"
        case .higher: "较高"
        case .standard: "标准"
        }
    }

    var apiLevel: String {
        switch self {
        case .highest, .jymaster: "jymaster"
        case .hires: "hires"
        case .lossless: "lossless"
        case .exhigh: "exhigh"
        case .higher: "higher"
        case .standard: "standard"
        }
    }

    var encodeType: String {
        switch self {
        case .highest, .jymaster, .hires, .lossless: "flac"
        case .exhigh, .higher, .standard: "mp3"
        }
    }

    var fallbackBitrate: Int {
        switch self {
        case .highest, .jymaster, .hires, .lossless: 999_000
        case .exhigh: 320_000
        case .higher: 192_000
        case .standard: 128_000
        }
    }

    var prefersLossless: Bool {
        encodeType == "flac"
    }

    static func badge(for level: String?) -> String? {
        guard let raw = level?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else { return nil }
        switch raw {
        case "jymaster": return "母带"
        case "sky": return "沉浸环绕"
        case "jyeffect": return "高清环绕"
        case "dolby": return "杜比"
        case "hires": return "Hi-Res"
        case "lossless": return "无损"
        case "exhigh": return "极高"
        case "higher": return "较高"
        case "standard": return "标准"
        default: return nil
        }
    }
}

struct CloudMusicStream: Equatable, Sendable {
    let url: URL
    let note: String?
    let qualityLabel: String?

    init(url: URL, note: String? = nil, qualityLabel: String? = nil) {
        self.url = url
        self.note = note
        self.qualityLabel = qualityLabel
    }
}

struct CloudMusicUnavailableError: Error, Equatable, Sendable {
    let message: String
}

protocol CloudMusicSession: AnyObject, Sendable {
    var accountSummary: String? { get }
    func search(_ term: String) async throws -> [CloudMusicSearchMatch]?
    func recommendations() async throws -> [CloudMusicSearchMatch]
    func playlists() async throws -> [CloudPlaylist]
    func playlistTracks(_ playlistID: String, offset: Int, limit: Int) async throws -> CloudMusicTrackPage
    func addToPlaylist(_ playlist: CloudPlaylist, songID: Int64) async throws
    func streamURL(for song: CloudSong, quality: CloudMusicQuality) async throws -> CloudMusicStream
    func lyrics(for songID: Int64) async throws -> CloudMusicLyrics
    func clearCache()
    func shutdown()
}

extension CloudMusicSession {
    var accountSummary: String? { nil }
    func lyrics(for songID: Int64) async throws -> CloudMusicLyrics { .empty }
    func clearCache() {}
    func shutdown() {}
}

final class CloudMusicWeb: CloudMusicSession, Sendable {
    struct SessionExpired: Error, Equatable, Sendable {}

    struct Session: Codable, Equatable, Sendable {
        let musicU: String
        let csrf: String
        let userID: Int64
        let nickname: String
        let vipType: Int
    }

    struct QRChallenge: Equatable, Sendable {
        let key: String
        let url: URL
    }

    enum PollStatus: Sendable {
        case waiting
        case scanned
        case authorized(CloudMusicWeb)
    }

    typealias Transport = @Sendable (URLRequest, URLSession, Int) async throws -> (Data, HTTPURLResponse)

    private struct PlaylistCacheEntry: Sendable {
        let trackIDs: [Int64]
        let initialMatches: [CloudMusicSearchMatch]
        let fetchedAt: ContinuousClock.Instant
    }

    private struct State: Sendable {
        var session: Session
        var playlistCache: [String: PlaylistCacheEntry] = [:]
        var lyricsCache: [Int64: CloudMusicLyrics] = [:]
        var favoritePlaylistID: String?
    }

    private static let directSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    private static let defaultTransport: Transport = { request, session, limit in
        do {
            return try await ModelClient.sendResponse(request, session: session, limit: limit)
        } catch is CancellationError {
            throw CancellationError()
        } catch is ModelClient.ResponseTooLarge {
            throw LumenError("网易云音乐返回的数据过大。")
        } catch {
            throw LumenError("无法连接网易云音乐，请检查网络后重试。")
        }
    }

    private let state: OSAllocatedUnfairLock<State>
    private let transport: Transport
    private let urlSession: URLSession

    init(session: Session, transport: @escaping Transport = defaultTransport, urlSession: URLSession = directSession) {
        self.state = OSAllocatedUnfairLock(initialState: State(session: session))
        self.transport = transport
        self.urlSession = urlSession
    }

    var currentSession: Session {
        state.withLock(\.session)
    }

    var accountSummary: String? {
        let current = currentSession
        let vip = current.vipType > 0 ? "黑胶 VIP" : nil
        let parts = [current.nickname.isEmpty ? nil : current.nickname, vip].compactMap { $0 }
        return parts.isEmpty ? "已登录" : parts.joined(separator: " · ")
    }

    static func beginLogin(transport: @escaping Transport = defaultTransport,
                           urlSession: URLSession = directSession) async throws -> QRChallenge {
        let request = makeRequest(path: "login/qrcode/unikey", form: "type=3", timeout: 8)
        let (data, response) = try await transport(request, urlSession, 65_536)
        guard response.statusCode == 200,
              let reply = jsonObject(from: data),
              intValue(reply["code"]) == 200,
              let key = reply["unikey"] as? String,
              (1...128).contains(key.utf8.count),
              key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
              let url = URL(string: "https://music.163.com/login?codekey=\(key)") else {
            throw LumenError("无法获取网易云音乐登录二维码，请稍后重试。")
        }
        return QRChallenge(key: key, url: url)
    }

    static func pollLogin(key: String,
                          transport: @escaping Transport = defaultTransport,
                          urlSession: URLSession = directSession) async throws -> PollStatus {
        guard (1...128).contains(key.utf8.count),
              key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            throw LumenError("请重新获取二维码。")
        }
        let request = makeRequest(path: "login/qrcode/client/login", form: "type=3&key=\(key)", timeout: 8)
        let (data, response) = try await transport(request, urlSession, 65_536)
        guard response.statusCode == 200,
              let reply = jsonObject(from: data),
              let code = intValue(reply["code"]) else {
            throw LumenError("无法识别网易云音乐登录状态，请稍后重试。")
        }
        switch code {
        case 801: return .waiting
        case 802: return .scanned
        case 800: throw LumenError("二维码已过期，请重新获取二维码。")
        case 803:
            let cookies = extractAuthCookies(from: response)
            guard let musicU = cookies.musicU, isSafeCookieValue(musicU) else {
                throw LumenError("未能读取网易云音乐登录凭据，请重新扫码。")
            }
            let csrf = cookies.csrf.flatMap { isSafeCookieValue($0) ? $0 : nil } ?? ""
            let session = try await verifyAccount(musicU: musicU, csrf: csrf, transport: transport, urlSession: urlSession)
            return .authorized(CloudMusicWeb(session: session, transport: transport, urlSession: urlSession))
        default:
            throw LumenError("网易云音乐登录失败，请重新扫码。")
        }
    }

    static func restore(_ saved: Session,
                        transport: @escaping Transport = defaultTransport,
                        urlSession: URLSession = directSession) async throws -> CloudMusicWeb {
        guard isSafeCookieValue(saved.musicU) else { throw SessionExpired() }
        let csrf = isSafeCookieValue(saved.csrf) ? saved.csrf : ""
        let verified = try await verifyAccount(musicU: saved.musicU, csrf: csrf,
                                               fallbackUserID: saved.userID, fallbackNickname: saved.nickname,
                                               fallbackVIPType: saved.vipType,
                                               transport: transport, urlSession: urlSession)
        return CloudMusicWeb(session: verified, transport: transport, urlSession: urlSession)
    }

    private static func verifyAccount(musicU: String, csrf: String,
                                      fallbackUserID: Int64 = 0, fallbackNickname: String = "", fallbackVIPType: Int = 0,
                                      transport: @escaping Transport, urlSession: URLSession) async throws -> Session {
        let request = makeRequest(path: "nuser/account/get", form: "", musicU: musicU, csrf: csrf, timeout: 10)
        let (data, response) = try await transport(request, urlSession, 256 * 1024)
        guard response.statusCode == 200, let reply = jsonObject(from: data) else {
            throw LumenError("无法验证网易云音乐账号状态，请稍后重试。")
        }
        let code = intValue(reply["code"])
        if code == 301 || code == 401 { throw SessionExpired() }
        guard code == 200 else { throw LumenError("无法验证网易云音乐账号状态，请稍后重试。") }
        let account = reply["account"] as? [String: Any]
        let profile = reply["profile"] as? [String: Any]
        let userID = int64Value(profile?["userId"]) ?? int64Value(account?["id"]) ?? 0
        guard account != nil, profile != nil, userID > 0 else {
            throw SessionExpired()
        }
        let refreshed = extractAuthCookies(from: response)
        let nextMusicU = refreshed.musicU.flatMap { isSafeCookieValue($0) ? $0 : nil } ?? musicU
        let nextCSRF = refreshed.csrf.flatMap { isSafeCookieValue($0) ? $0 : nil } ?? csrf
        let nickname = ((profile?["nickname"] as? String) ?? fallbackNickname).trimmingCharacters(in: .whitespacesAndNewlines)
        let vipType = intValue(profile?["vipType"]) ?? intValue(account?["vipType"]) ?? fallbackVIPType
        return Session(musicU: nextMusicU, csrf: nextCSRF, userID: userID > 0 ? userID : fallbackUserID,
                       nickname: nickname, vipType: vipType)
    }

    func clearCache() {
        state.withLock {
            $0.playlistCache.removeAll()
            $0.lyricsCache.removeAll()
        }
    }

    func shutdown() {
        clearCache()
    }

    func search(_ term: String) async throws -> [CloudMusicSearchMatch]? {
        let keyword = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }
        guard keyword.utf8.count <= 1024,
              let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw LumenError("请缩短网易云音乐搜索词。")
        }
        let reply = try await post("cloudsearch/pc", form: "s=\(encoded)&type=1&limit=30&offset=0&total=true",
                                   timeout: 10, limit: 2 * 1024 * 1024)
        let result = reply["result"] as? [String: Any]
        guard let rows = result?["songs"] as? [[String: Any]] else {
            if Self.intValue(result?["songCount"]) == 0 { return [] }
            return nil
        }
        var seen = Set<Int64>()
        return rows.prefix(50).compactMap { row in
            guard let match = Self.parseSong(row, privilege: row["privilege"] as? [String: Any]),
                  seen.insert(match.id).inserted else { return nil }
            return match
        }
    }

    func recommendations() async throws -> [CloudMusicSearchMatch] {
        let reply = try await post("v3/discovery/recommend/songs", form: "", timeout: 12, limit: 2 * 1024 * 1024)
        let data = reply["data"] as? [String: Any]
        guard let rows = (data?["dailySongs"] ?? reply["recommend"]) as? [[String: Any]] else {
            throw LumenError("无法识别网易云音乐的每日推荐。")
        }
        let ids = rows.compactMap { Self.int64Value($0["id"]) }.filter { $0 > 0 }
        var privileges: [Int64: [String: Any]] = [:]
        if !ids.isEmpty {
            do {
                privileges = try await fetchSongDetails(ids: ids).privileges
            } catch is CancellationError {
                throw CancellationError()
            } catch is SessionExpired {
                throw SessionExpired()
            } catch {
                privileges = [:]
            }
        }
        var seen = Set<Int64>()
        return rows.compactMap { row in
            let id = Self.int64Value(row["id"]) ?? 0
            let priv = privileges[id] ?? (row["privilege"] as? [String: Any])
            guard let match = Self.parseSong(row, privilege: priv), seen.insert(match.id).inserted else { return nil }
            return match
        }
    }

    func playlists() async throws -> [CloudPlaylist] {
        let userID = currentSession.userID
        guard userID > 0 else { throw SessionExpired() }
        clearCache()
        let reply = try await post("user/playlist", form: "uid=\(userID)&limit=100&offset=0",
                                   timeout: 12, limit: 2 * 1024 * 1024)
        guard let rows = reply["playlist"] as? [[String: Any]] else {
            throw LumenError("无法识别网易云音乐的歌单列表。")
        }
        var favorite: [CloudPlaylist] = []
        var created: [CloudPlaylist] = []
        var collected: [CloudPlaylist] = []
        var seen = Set<String>()
        for row in rows {
            guard let idNumber = Self.int64Value(row["id"]), idNumber > 0 else { continue }
            let id = String(idNumber)
            guard seen.insert(id).inserted else { continue }
            let ownerID = Self.int64Value(row["userId"]) ?? Self.int64Value((row["creator"] as? [String: Any])?["userId"]) ?? 0
            let specialType = Self.intValue(row["specialType"]) ?? 0
            let kind: CloudPlaylist.Kind
            if ownerID == userID && specialType == 5 && favorite.isEmpty {
                kind = .favorite
            } else if ownerID == userID {
                kind = .created
            } else {
                kind = .collected
            }
            let rawName = (row["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.isEmpty ? (kind == .favorite ? "我喜欢的音乐" : "未命名歌单") : rawName
            let count = Self.intValue(row["trackCount"]) ?? 0
            let cover = (row["coverImgUrl"] as? String) ?? (row["picUrl"] as? String)
            let creator = ((row["creator"] as? [String: Any])?["nickname"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let item = CloudPlaylist(id: id, name: name, trackCount: max(0, count),
                                     artwork: CloudMusicCatalog.artwork(cover), creator: creator, kind: kind)
            switch kind {
            case .favorite: favorite.append(item)
            case .created: created.append(item)
            case .collected: collected.append(item)
            }
        }
        if let favID = favorite.first?.id {
            state.withLock { $0.favoritePlaylistID = favID }
        }
        return favorite + created + collected
    }

    func playlistTracks(_ playlistID: String, offset: Int, limit: Int) async throws -> CloudMusicTrackPage {
        guard let pid = Int64(playlistID), pid > 0, offset >= 0, (1...300).contains(limit) else {
            throw LumenError("无法加载该歌单。")
        }
        let now = ContinuousClock.now
        let cached: PlaylistCacheEntry? = state.withLock { state in
            guard let entry = state.playlistCache[playlistID], now - entry.fetchedAt < .seconds(120) else { return nil }
            return entry
        }
        let entry: PlaylistCacheEntry
        if let cached {
            entry = cached
        } else {
            let reply = try await post("v6/playlist/detail", form: "id=\(pid)&n=100",
                                       timeout: 15, limit: 6 * 1024 * 1024)
            guard let playlist = reply["playlist"] as? [String: Any] else {
                throw LumenError("无法识别网易云音乐的歌单内容。")
            }
            var privilegesByID: [Int64: [String: Any]] = [:]
            if let privRows = reply["privileges"] as? [[String: Any]] {
                for priv in privRows {
                    if let id = Self.int64Value(priv["id"]), id > 0 { privilegesByID[id] = priv }
                }
            }
            var initialMatches: [CloudMusicSearchMatch] = []
            var seenInitial = Set<Int64>()
            if let trackRows = playlist["tracks"] as? [[String: Any]] {
                for row in trackRows {
                    let id = Self.int64Value(row["id"]) ?? 0
                    let priv = privilegesByID[id] ?? (row["privilege"] as? [String: Any])
                    if let match = Self.parseSong(row, privilege: priv), seenInitial.insert(match.id).inserted {
                        initialMatches.append(match)
                    }
                }
            }
            var trackIDs: [Int64] = []
            var seenIDs = Set<Int64>()
            if let idRows = playlist["trackIds"] as? [[String: Any]] {
                for row in idRows {
                    if let id = Self.int64Value(row["id"]), id > 0, seenIDs.insert(id).inserted {
                        trackIDs.append(id)
                    }
                }
            }
            if trackIDs.isEmpty { trackIDs = initialMatches.map(\.id) }
            let fresh = PlaylistCacheEntry(trackIDs: trackIDs, initialMatches: initialMatches, fetchedAt: ContinuousClock.now)
            state.withLock { $0.playlistCache[playlistID] = fresh }
            entry = fresh
        }

        guard offset < entry.trackIDs.count else {
            return CloudMusicTrackPage(matches: [], rawCount: 0, hasMore: false)
        }
        let end = min(offset + limit, entry.trackIDs.count)
        let targetIDs = Array(entry.trackIDs[offset..<end])
        let hasMore = end < entry.trackIDs.count

        if end <= entry.initialMatches.count {
            let slice = Array(entry.initialMatches[offset..<end])
            if slice.map(\.id) == targetIDs {
                return CloudMusicTrackPage(matches: slice, rawCount: targetIDs.count, hasMore: hasMore)
            }
        }

        let details = try await fetchSongDetails(ids: targetIDs)
        var matches: [CloudMusicSearchMatch] = []
        matches.reserveCapacity(targetIDs.count)
        for id in targetIDs {
            guard let row = details.songs[id] else { continue }
            let priv = details.privileges[id] ?? (row["privilege"] as? [String: Any])
            if let match = Self.parseSong(row, privilege: priv) { matches.append(match) }
        }
        return CloudMusicTrackPage(matches: matches, rawCount: targetIDs.count, hasMore: hasMore)
    }

    func addToPlaylist(_ playlist: CloudPlaylist, songID: Int64) async throws {
        guard playlist.kind != .collected else { throw LumenError("只能加入我喜欢的音乐或自己创建的歌单。") }
        guard songID > 0 else {
            throw LumenError("该歌曲暂不支持加入歌单。")
        }
        let csrf = currentSession.csrf
        let csrfPart = csrf.isEmpty ? "" : "&csrf_token=\(csrf)"
        if playlist.kind == .favorite {
            let reply = try await post("song/like", form: "trackId=\(songID)&like=true\(csrfPart)",
                                       timeout: 12, limit: 256 * 1024, checkCode: false)
            if let error = Self.parseMutationError(reply) { throw error }
            state.withLock { state in
                state.playlistCache.removeValue(forKey: playlist.id)
                if let favID = state.favoritePlaylistID { state.playlistCache.removeValue(forKey: favID) }
            }
            return
        }
        guard let pid = Int64(playlist.id), pid > 0 else {
            throw LumenError("无法识别目标歌单。")
        }
        let reply = try await post("playlist/manipulate/tracks",
                                   form: "op=add&pid=\(pid)&trackIds=%5B\(songID)%5D\(csrfPart)",
                                   timeout: 12, limit: 256 * 1024, checkCode: false)
        if let error = Self.parseMutationError(reply) { throw error }
        state.withLock { _ = $0.playlistCache.removeValue(forKey: playlist.id) }
    }

    func streamURL(for song: CloudSong, quality: CloudMusicQuality = .highest) async throws -> CloudMusicStream {
        guard song.id > 0 else { throw CloudMusicUnavailableError(message: "该歌曲暂不支持直接播放。") }
        let primary = try await post("song/enhance/player/url/v1",
                                     form: "ids=%5B\(song.id)%5D&level=\(quality.apiLevel)&encodeType=\(quality.encodeType)",
                                     timeout: 12, limit: 256 * 1024)
        if let stream = try Self.parseStream(from: primary) { return stream }
        let fallback = try await post("song/enhance/player/url",
                                      form: "ids=%5B\(song.id)%5D&br=\(quality.fallbackBitrate)",
                                      timeout: 12, limit: 256 * 1024)
        if let stream = try Self.parseStream(from: fallback) { return stream }
        let fee = Self.streamFee(from: primary) ?? Self.streamFee(from: fallback)
        if fee == 4 { throw CloudMusicUnavailableError(message: "该歌曲需要单独购买，暂无法在此播放。") }
        if fee == 1 { throw CloudMusicUnavailableError(message: "该歌曲需要网易云音乐 VIP，暂无法播放。") }
        throw CloudMusicUnavailableError(message: "该歌曲暂无版权或音源，暂无法播放。")
    }

    func lyrics(for songID: Int64) async throws -> CloudMusicLyrics {
        guard songID > 0 else { return .empty }
        if let cached = state.withLock({ $0.lyricsCache[songID] }) { return cached }
        let reply = try await post("song/lyric", form: "id=\(songID)&lv=-1&tv=-1&rv=-1",
                                   timeout: 10, limit: 1024 * 1024)
        let parsed = Self.parseLyrics(from: reply)
        state.withLock { state in
            if state.lyricsCache.count >= 64 { state.lyricsCache.removeAll(keepingCapacity: true) }
            state.lyricsCache[songID] = parsed
        }
        return parsed
    }

    static func fetchPublicLyrics(for songID: Int64,
                                  transport: @escaping Transport = defaultTransport,
                                  urlSession: URLSession = directSession) async throws -> CloudMusicLyrics {
        guard songID > 0 else { return .empty }
        let request = makeRequest(path: "song/lyric", form: "id=\(songID)&lv=-1&tv=-1&rv=-1", timeout: 10)
        let (data, response) = try await transport(request, urlSession, 1024 * 1024)
        guard response.statusCode == 200, let reply = jsonObject(from: data),
              intValue(reply["code"]) == 200 else { return .empty }
        return parseLyrics(from: reply)
    }

    static func parseLyrics(from reply: [String: Any]) -> CloudMusicLyrics {
        let nolyric = boolFlag(reply["nolyric"]) == true
        let lrc = (reply["lrc"] as? [String: Any])?["lyric"] as? String
        let tlyric = (reply["tlyric"] as? [String: Any])?["lyric"] as? String
        return CloudMusicLyrics.parse(lrc: lrc, tlyric: tlyric, nolyric: nolyric)
    }

    private func fetchSongDetails(ids: [Int64]) async throws -> (songs: [Int64: [String: Any]], privileges: [Int64: [String: Any]]) {
        guard !ids.isEmpty else { return ([:], [:]) }
        let jsonArray = "[" + ids.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
        let encoded = jsonArray.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let reply = try await post("v3/song/detail", form: "c=\(encoded)", timeout: 12, limit: 4 * 1024 * 1024)
        var songs: [Int64: [String: Any]] = [:]
        if let rows = reply["songs"] as? [[String: Any]] {
            for row in rows {
                if let id = Self.int64Value(row["id"]), id > 0 { songs[id] = row }
            }
        }
        var privileges: [Int64: [String: Any]] = [:]
        if let rows = reply["privileges"] as? [[String: Any]] {
            for row in rows {
                if let id = Self.int64Value(row["id"]), id > 0 { privileges[id] = row }
            }
        }
        return (songs, privileges)
    }

    private func post(_ path: String, form: String, timeout: TimeInterval, limit: Int,
                      checkCode: Bool = true) async throws -> [String: Any] {
        let session = currentSession
        let request = Self.makeRequest(path: path, form: form, musicU: session.musicU, csrf: session.csrf, timeout: timeout)
        let (data, response) = try await transport(request, urlSession, limit)
        try Task.checkCancellation()
        guard response.statusCode == 200, let reply = Self.jsonObject(from: data) else {
            throw LumenError("网易云音乐请求失败（HTTP \(response.statusCode)）。")
        }
        let code = Self.intValue(reply["code"])
        if code == 301 || code == 401 { throw SessionExpired() }
        if checkCode, let code, code != 200 {
            if [-444, -446, -447, -461, 429].contains(code) {
                throw LumenError("网易云音乐请求过于频繁，请稍后重试。")
            }
            throw LumenError("网易云音乐请求失败（\(code)），请稍后重试。")
        }
        return reply
    }

    private static func makeRequest(path: String, form: String, musicU: String? = nil, csrf: String? = nil,
                                    timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://music.163.com/api/")!.appending(path: path),
                                 timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        var cookies = ["os=pc", "appver=3.1.3.203419"]
        if let musicU, !musicU.isEmpty { cookies.append("MUSIC_U=\(musicU)") }
        if let csrf, !csrf.isEmpty { cookies.append("__csrf=\(csrf)") }
        request.setValue(cookies.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        request.httpBody = Data(form.utf8)
        return request
    }

    static func extractAuthCookies(from response: HTTPURLResponse) -> (musicU: String?, csrf: String?) {
        var musicU: String?
        var csrf: String?
        if let url = response.url {
            var headerFields: [String: String] = [:]
            for (key, value) in response.allHeaderFields {
                if let name = key as? String, let text = value as? String { headerFields[name] = text }
            }
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: url) {
                if cookie.name == "MUSIC_U" && !cookie.value.isEmpty { musicU = cookie.value }
                if cookie.name == "__csrf" && !cookie.value.isEmpty { csrf = cookie.value }
            }
        }
        if musicU == nil || csrf == nil {
            for (key, value) in response.allHeaderFields {
                guard let name = key as? String, name.caseInsensitiveCompare("Set-Cookie") == .orderedSame,
                      let raw = value as? String else { continue }
                if musicU == nil, let found = cookieValue(named: "MUSIC_U", in: raw) { musicU = found }
                if csrf == nil, let found = cookieValue(named: "__csrf", in: raw) { csrf = found }
            }
        }
        return (musicU, csrf)
    }

    private static func cookieValue(named name: String, in header: String) -> String? {
        let prefix = "\(name)="
        var searchStart = header.startIndex
        while let range = header.range(of: prefix, range: searchStart..<header.endIndex) {
            let validBoundary = range.lowerBound == header.startIndex
                || header[header.index(before: range.lowerBound)] == ","
                || header[header.index(before: range.lowerBound)] == " "
                || header[header.index(before: range.lowerBound)] == ";"
            if validBoundary {
                let tail = header[range.upperBound...]
                let value = tail.prefix { $0 != ";" && $0 != "," && !$0.isNewline }
                    .trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return value }
            }
            searchStart = range.upperBound
        }
        return nil
    }

    private static func isSafeCookieValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 &&
            value.utf8.allSatisfy { (33...126).contains($0) && $0 != UInt8(ascii: ";") }
    }

    static func parseSong(_ row: [String: Any], privilege: [String: Any]?) -> CloudMusicSearchMatch? {
        guard let id = int64Value(row["id"]), id > 0 else { return nil }
        let title = (row["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let rawArtists = row["ar"] ?? row["artists"]
        let artist: String = {
            if let objects = rawArtists as? [[String: Any]] {
                return objects.compactMap { $0["name"] as? String }.filter { !$0.isEmpty }.joined(separator: " / ")
            }
            return ""
        }()
        let albumDict = (row["al"] ?? row["album"]) as? [String: Any]
        let album = (albumDict?["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cover = albumDict?["picUrl"] as? String
        let duration: TimeInterval = {
            guard let raw = row["dt"] ?? row["duration"],
                  let number = raw as? NSNumber,
                  CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID() else { return 0 }
            let value = number.doubleValue
            guard value.isFinite, value > 0 else { return 0 }
            return value > 1000 ? value / 1000 : value
        }()
        let playable = isPlayable(song: row, privilege: privilege)
        return CloudMusicSearchMatch(id: id, title: title, artist: artist,
                                     album: album, duration: duration, artwork: CloudMusicCatalog.artwork(cover),
                                     playable: playable)
    }

    static func isPlayable(song: [String: Any], privilege: [String: Any]?) -> Bool {
        if let privilege {
            if boolFlag(privilege["cs"]) == true { return true }
            if let st = intValue(privilege["st"]), st < 0 { return false }
            if let pl = intValue(privilege["pl"]), pl > 0 { return true }
            if let plLevel = (privilege["plLevel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !plLevel.isEmpty && plLevel != "none" {
                return true
            }
            if let trial = privilege["freeTrialPrivilege"] as? [String: Any],
               boolFlag(trial["resConsumable"]) == true && boolFlag(trial["userConsumable"]) == true {
                return true
            }
            if intValue(privilege["pl"]) == 0 || (privilege["plLevel"] as? String)?.lowercased() == "none" {
                return false
            }
        }
        if let st = intValue(song["st"]), st < 0 { return false }
        return true
    }

    static func parseStream(from reply: [String: Any]) throws -> CloudMusicStream? {
        if let code = intValue(reply["code"]), code == 301 || code == 401 {
            throw SessionExpired()
        }
        guard let rows = reply["data"] as? [[String: Any]], let first = rows.first else { return nil }
        if let itemCode = intValue(first["code"]) {
            if itemCode == 301 || itemCode == 401 { throw SessionExpired() }
            guard itemCode == 200 else { return nil }
        }
        guard let rawURL = first["url"] as? String,
              let url = CloudMusicCatalog.cdn(rawURL)?.url else { return nil }
        let note: String? = {
            guard let trial = first["freeTrialInfo"] as? [String: Any] else { return nil }
            let start = intValue(trial["start"]) ?? 0
            let end = intValue(trial["end"]) ?? 0
            return end > start ? "片段试听" : nil
        }()
        let qualityLabel = CloudMusicQuality.badge(for: first["level"] as? String)
        return CloudMusicStream(url: url, note: note, qualityLabel: qualityLabel)
    }

    private static func streamFee(from reply: [String: Any]) -> Int? {
        guard let rows = reply["data"] as? [[String: Any]], let first = rows.first else { return nil }
        return intValue(first["fee"])
    }

    static func parseMutationError(_ reply: [String: Any]) -> Error? {
        let code = intValue(reply["code"])
        let message = (reply["message"] as? String) ?? (reply["msg"] as? String) ?? ""
        if code == 301 || code == 401 { return SessionExpired() }
        if let code, code != 200 {
            if code == 502 || message.localizedCaseInsensitiveContains("已存在") || message.localizedCaseInsensitiveContains("重复") {
                return LumenError("该歌曲已在这张歌单中。")
            }
            if code == 403 || message.localizedCaseInsensitiveContains("无权") || message.localizedCaseInsensitiveContains("权限") {
                return LumenError("无权修改该歌单，请选择自己创建的歌单。")
            }
            if [-444, -446, -447, -461, 429].contains(code) || message.contains("频繁") || message.contains("限流") {
                return LumenError("网易云音乐请求过于频繁，请稍后重试。")
            }
            return LumenError("加入歌单失败，请稍后重试。")
        }
        return nil
    }

    private static func jsonObject(from data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func boolFlag(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber, CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID() {
            return number.intValue
        }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber, CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID() {
            return number.int64Value
        }
        if let text = value as? String { return Int64(text) }
        return nil
    }
}
