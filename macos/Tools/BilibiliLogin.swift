import Foundation

struct BilibiliLogin: Sendable {
    struct Challenge: Sendable {
        let key: String
        let url: URL
    }

    enum Poll: Sendable { case waiting, scanned, authorized(String) }
    struct Expired: Error {}

    private struct Reply: Decodable {
        let code: Int
        let data: Fields?

        struct Fields: Decodable {
            let url, qrcode_key, uname: String?
            let code: Int?
            let isLogin: Bool?
            let mid: Int64?
        }
    }

    let client: BilibiliClient
    private static let qr = URL(string: "https://passport.bilibili.com/x/passport-login/web/qrcode/")!

    func begin() async throws -> Challenge {
        let (data, _) = try await client.get(Self.qr.appending(path: "generate"))
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data), reply.code == 0,
              let key = reply.data?.qrcode_key, key.utf8.count == 32, key.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let raw = reply.data?.url, raw.utf8.count <= 1024,
              let parts = URLComponents(string: raw), let url = parts.url,
              parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              (parts.host == "account.bilibili.com" && parts.path == "/h5/account-h5/auth/scan-web") ||
              (parts.host == "passport.bilibili.com" && parts.path == "/h5-app/passport/login/scan"),
              parts.queryItems?.filter({ $0.name == "qrcode_key" }).map(\.value) == [key] else {
            throw LumenError("无法获取 B 站登录二维码，请稍后重试。")
        }
        return Challenge(key: key, url: url)
    }

    func poll(_ challenge: Challenge) async throws -> Poll {
        let url = Self.qr.appending(path: "poll").appending(queryItems: [.init(name: "qrcode_key", value: challenge.key)])
        let (data, response) = try await client.get(url)
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data), reply.code == 0 else {
            throw LumenError("无法查询 B 站扫码状态，请稍后重试。")
        }
        switch reply.data?.code {
        case 86101: return .waiting
        case 86090: return .scanned
        case 86038, 86039: throw LumenError("二维码已过期，请重新获取。")
        case 0:
            if let value = sessionCookie(response, url: url) { return .authorized(value) }
            // Some successful scans issue a one-time ticket instead of a cookie.
            let exchange = URL(string: "https://passport.biligame.com/x/passport-login/web/crossDomain")!
            if let raw = reply.data?.url, raw.utf8.count <= 4096, let parts = URLComponents(string: raw),
               parts.scheme == exchange.scheme, parts.host == exchange.host, parts.path == exchange.path,
               parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
               let ticket = parts.queryItems?.first(where: { $0.name == "ticket" }), ticket.value?.isEmpty == false {
                let target = exchange.appending(queryItems: [ticket])
                let (_, result) = try await client.get(target)
                if let value = sessionCookie(result, url: target) { return .authorized(value) }
            }
            throw LumenError("未收到有效的 B 站登录凭据，请重新扫码。")
        default: throw LumenError("B 站登录失败，请重新扫码。")
        }
    }

    private func sessionCookie(_ response: HTTPURLResponse, url: URL) -> String? {
        let header = response.value(forHTTPHeaderField: "Set-Cookie") ?? ""
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
        let domain = url.host == "passport.biligame.com" ? ".biligame.com" : ".bilibili.com"
        guard let cookie = cookies.first(where: { $0.name == "SESSDATA" }),
              cookie.domain == url.host || cookie.domain == domain,
              (cookie.expiresDate ?? .distantFuture) > .now, BilibiliClient.validSession(cookie.value) else { return nil }
        return cookie.value
    }

    func verify(_ session: String) async throws -> (mid: Int64, name: String) {
        let url = URL(string: "https://api.bilibili.com/x/web-interface/nav")!
        let (data, _) = try await client.get(url, session: session)
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        if reply?.code == -101 || (reply?.code == 0 && reply?.data?.isLogin == false) { throw Expired() }
        if reply?.code == -352 || reply?.code == -412 { throw LumenError("B 站触发了频率限制，请稍后再试。") }
        guard reply?.code == 0, reply?.data?.isLogin == true, let mid = reply?.data?.mid, mid > 0,
              let name = reply?.data?.uname?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            throw LumenError("无法验证 B 站登录状态，请稍后重试。")
        }
        return (mid, name)
    }
}
