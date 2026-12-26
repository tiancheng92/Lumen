import Foundation

actor CloudMusicDrive {
    enum SignIn { case waiting, scanned, authorized }

    private let session: URLSession
    private let send: @Sendable (URLRequest, URLSession, Int) async throws -> Data
    private var key: String?
    private(set) var authorized = false
    private var fileIDs = Set<Int64>()

    init(send: @escaping @Sendable (URLRequest, URLSession, Int) async throws -> Data = CloudMusicCatalog.send) {
        self.send = send
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 12
        session = URLSession(configuration: config)
    }

    deinit { session.invalidateAndCancel() }

    private func request(_ path: String, _ form: String, limit: Int = 65536) async throws -> [String: Any] {
        let request = CloudMusicCatalog.request(path, form: form, timeout: 8)
        let data = try await send(request, session, limit)
        try Task.checkCancellation()
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = reply["code"] as? Int else { throw LumenError("无法识别网易云盘的响应。") }
        if code == 301 || code == 401 {
            authorized = false
            fileIDs.removeAll()
            throw LumenError("网易云音乐登录已失效，请重新扫码。")
        }
        return reply
    }

    func signInCode() async throws -> URL {
        guard !authorized else { throw LumenError("已连接网易云盘。") }
        key = nil
        let reply = try await request("login/qrcode/unikey", "type=3")
        guard reply["code"] as? Int == 200, let value = reply["unikey"] as? String,
              (1...128).contains(value.utf8.count),
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
              let url = URL(string: "https://music.163.com/login?codekey=\(value)") else {
            throw LumenError("无法获取网易云音乐登录二维码，请稍后重试。")
        }
        key = value
        return url
    }

    func poll() async throws -> SignIn {
        guard let key else { throw LumenError("请重新获取二维码。") }
        let reply = try await request("login/qrcode/client/login", "type=3&key=\(key)")
        guard self.key == key else { throw CancellationError() }
        switch reply["code"] as? Int {
        case 801: return .waiting
        case 802: return .scanned
        case 803:
            self.key = nil
            authorized = true
            return .authorized
        case 800: throw LumenError("二维码已过期，请刷新后重新扫码。")
        default: throw LumenError("网易云音乐登录失败，请稍后重试。")
        }
    }

    func files(offset: Int) async throws -> (songs: [CloudSong], next: Int, more: Bool) {
        guard authorized else { throw LumenError("请先连接网易云盘。") }
        guard (0...Int(Int32.max)).contains(offset) else { throw LumenError("网易云盘分页位置无效。") }
        let reply = try await request("v1/cloud/get", "limit=100&offset=\(offset)", limit: 4 * 1024 * 1024)
        guard authorized, reply["code"] as? Int == 200,
              let rows = reply["data"] as? [[String: Any]], rows.count <= 100 else {
            throw LumenError("无法读取网易云盘文件，请稍后重试。")
        }
        var pageIDs = Set<Int64>()
        let songs: [CloudSong] = rows.compactMap { row in
            guard let id = row["songId"] as? Int64, id > 0,
                  let file = row["fileName"] as? String, !file.isEmpty,
                  pageIDs.insert(id).inserted else { return nil }
            let detail = row["simpleSong"] as? [String: Any]
            let album = detail?["al"] as? [String: Any]
            let artists = (detail?["ar"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
            let title = [row["song"], detail?["name"]].compactMap { $0 as? String }.first { !$0.isEmpty }
            let milliseconds = detail?["dt"] as? Int ?? 0
            return CloudSong(id: id, title: title ?? file,
                             artist: row["artist"] as? String ?? artists?.joined(separator: " / ") ?? "",
                             album: row["album"] as? String ?? album?["name"] as? String ?? "",
                             duration: Double(max(0, milliseconds)) / 1000,
                             artwork: CloudMusicCatalog.artwork(album?["picUrl"] as? String))
        }
        if offset == 0 { fileIDs.removeAll() }
        fileIDs.formUnion(pageIDs)
        let total = reply["count"] as? Int ?? 0
        let next = offset + rows.count
        return (songs, next, !rows.isEmpty && (reply["hasMore"] as? Bool ?? (next < total)))
    }

    func fileURL(for id: Int64) async throws -> URL {
        guard authorized, fileIDs.contains(id) else { throw LumenError("此文件不在已连接的网易云盘中。") }
        // NetEase spells its personal cloud file endpoint “dowonload”.
        let reply = try await request("cloud/dowonload", "songId=\(id)")
        let data = reply["data"] as? [String: Any]
        let raw = reply["url"] as? String ?? data?["url"] as? String ?? reply["data"] as? String
        guard authorized, fileIDs.contains(id), reply["code"] as? Int == 200,
              let url = CloudMusicCatalog.cdn(raw)?.url else {
            throw LumenError("无法读取该云盘文件，请刷新云盘后重试。")
        }
        return url
    }
}
