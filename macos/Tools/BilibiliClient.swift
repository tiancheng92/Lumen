import Foundation

struct BilibiliVideo: Identifiable, Sendable {
    let id: String
    let url: URL
    let title: String
    let author: String
    let cover: URL?
    let duration: String
    let views: String

    init?(_ row: [String: Any]) {
        guard let id = row["bvid"] as? String, id.hasPrefix("BV"), id.utf8.count == 12,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              let url = URL(string: "https://www.bilibili.com/video/\(id)/"),
              let title = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        self.id = id
        self.url = url
        self.title = String(title.prefix(300))
        let name = (row["owner"] as? [String: Any])?["name"] as? String
        author = String((name ?? "").prefix(80))
        cover = Self.thumbnail(row["pic"] as? String)
        let seconds = max(0, row["duration"] as? Int ?? 0)
        let time = String(format: "%02d:%02d", seconds / 60 % 60, seconds % 60)
        duration = seconds >= 3600 ? "\(seconds / 3600):" + time : time
        let count = (row["stat"] as? [String: Any])?["view"] as? Int ?? 0
        if count >= 100_000_000 { views = String(format: "%.1f亿", Double(count) / 100_000_000) }
        else if count >= 10_000 { views = String(format: "%.1f万", Double(count) / 10_000) }
        else { views = String(max(0, count)) }
    }

    private static func thumbnail(_ value: String?) -> URL? {
        guard let value, value.utf8.count < 1024, let url = URL(string: value),
              let host = url.host, ["i0.hdslb.com", "i1.hdslb.com", "i2.hdslb.com"].contains(host) else { return nil }
        let encodedPath = url.path(percentEncoded: true)
        guard encodedPath.hasPrefix("/bfs/") else { return nil }
        let basePath = encodedPath.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? encodedPath
        guard basePath.count > 5 else { return nil }
        return URL(string: "https://\(host)\(basePath)@192w_108h_1c.webp")
    }
}

struct BilibiliClient: Sendable {
    private static let network: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let send: Transport

    init(send: @escaping Transport = { request in
        try await ModelClient.sendResponse(request, session: network, limit: 2 * 1024 * 1024)
    }) {
        self.send = send
    }

    static func validSession(_ value: String) -> Bool {
        (1...4096).contains(value.utf8.count) && value.utf8.allSatisfy {
            (33...126).contains($0) && ![34, 44, 59, 92].contains($0)
        }
    }

    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    func get(_ url: URL, session: String? = nil) async throws -> (Data, HTTPURLResponse) {
        let ticketExchange = url.host == "passport.biligame.com" && url.path == "/x/passport-login/web/crossDomain"
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              url.host == "api.bilibili.com" || url.host == "passport.bilibili.com" || ticketExchange else {
            throw LumenError("B 站请求地址无效。")
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        if let session {
            guard url.host == "api.bilibili.com", Self.validSession(session) else { throw BilibiliLogin.Expired() }
            request.setValue("SESSDATA=\(session)", forHTTPHeaderField: "Cookie")
        }
        try Task.checkCancellation()
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LumenError where error.message.contains("超时") {
            throw LumenError("连接 B 站超时，请稍后重试。")
        } catch {
            throw LumenError("无法连接 B 站，请检查网络后重试。")
        }
        try Task.checkCancellation()
        if response.statusCode == 412 || response.statusCode == 429 {
            throw LumenError("B 站请求过于频繁，请稍后再试。")
        }
        guard response.statusCode == 200 || (ticketExchange && response.statusCode == 302) else {
            throw LumenError("无法连接 B 站，请检查网络后重试。")
        }
        return (data, response)
    }

    func videos(page: Int, account: (session: String, mid: Int64)?) async throws -> (videos: [BilibiliVideo], last: Bool) {
        let path = account == nil ? "popular?pn=\(page)&ps=20"
            : "index/top/feed/rcmd?fresh_type=4&fresh_idx=\(page)&fresh_idx_1h=\(page)&ps=20"
        let url = URL(string: "https://api.bilibili.com/x/web-interface/" + path)!
        let (data, _) = try await get(url, session: account?.session)
        let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let code = reply?["code"] as? Int
        if code == -101, account != nil { throw BilibiliLogin.Expired() }
        if code == -352 || code == -412 { throw LumenError("B 站触发了频率限制，请稍后再试。") }
        guard code == 0, let result = reply?["data"] as? [String: Any],
              let rows = result[account == nil ? "list" : "item"] as? [Any] else {
            throw LumenError("B 站暂时无法提供视频列表，请稍后重试。")
        }
        if let account {
            // Bilibili also returns a successful feed for a guest.
            guard account.mid > 0, result["mid"] as? Int64 == account.mid else {
                throw LumenError("未能确认推荐列表所属账号，请刷新或重新登录。")
            }
        }
        var seen = Set<String>()
        let videos = rows.prefix(50).compactMap { item -> BilibiliVideo? in
            guard let row = item as? [String: Any], account == nil || row["goto"] as? String == "av",
                  let video = BilibiliVideo(row), seen.insert(video.id).inserted else { return nil }
            return video
        }
        guard !videos.isEmpty else { throw LumenError("暂时没有可显示的视频，请稍后重试。") }
        return (videos, result["no_more"] as? Bool == true)
    }
}
