import Foundation

func testBilibiliLogin() async throws {
    let key = String(repeating: "a", count: 32)
    let session = "mock%2C123%2Csession%2A%3D"
    func login(_ json: String, cookie: String = "") -> BilibiliLogin {
        BilibiliLogin(client: BilibiliClient { request in
            let url = request.url!
            precondition(url.scheme == "https" && request.httpMethod == "GET")
            if url.host == "api.bilibili.com" {
                precondition(url.path == "/x/web-interface/nav" && url.query == nil)
                precondition(request.value(forHTTPHeaderField: "Cookie") == "SESSDATA=\(session)")
            } else {
                precondition(url.host == "passport.bilibili.com" && request.value(forHTTPHeaderField: "Cookie") == nil)
                precondition(url.path == "/x/passport-login/web/qrcode/generate" ||
                             (url.path == "/x/passport-login/web/qrcode/poll" && url.query == "qrcode_key=\(key)"))
            }
            let headers = cookie.isEmpty ? [:] : ["Set-Cookie": cookie]
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        })
    }

    func generate(_ url: String) async throws -> BilibiliLogin.Challenge {
        try await login(#"{"code":0,"data":{"url":"\#(url)","qrcode_key":"\#(key)"}}"#).begin()
    }
    let path = "https://account.bilibili.com/h5/account-h5/auth/scan-web"
    let qr = try await generate("\(path)?navhide=1&qrcode_key=\(key)")
    precondition(qr.key == key && qr.url.host == "account.bilibili.com")
    _ = try await generate("https://passport.bilibili.com/h5-app/passport/login/scan?qrcode_key=\(key)")
    for url in ["https://example.org/h5/account-h5/auth/scan-web?qrcode_key=\(key)", "\(path)?qrcode_key=other",
                "\(path)?qrcode_key=\(key)&qrcode_key=other"] {
        do { _ = try await generate(url); preconditionFailure() } catch is LumenError {}
    }

    guard case .waiting = try await login(#"{"code":0,"data":{"code":86101}}"#).poll(qr),
          case .scanned = try await login(#"{"code":0,"data":{"code":86090}}"#).poll(qr) else { preconditionFailure() }
    do { _ = try await login(#"{"code":0,"data":{"code":86038}}"#).poll(qr); preconditionFailure() } catch is LumenError {}
    let success = #"{"code":0,"data":{"code":0,"url":"https://example.org/?SESSDATA=ignored"}}"#
    let header = "DedeUserID=42; Path=/, SESSDATA=\(session); Domain=.bilibili.com; HttpOnly, bili_jct=ignored; Path=/"
    guard case .authorized(let value) = try await login(success, cookie: header).poll(qr) else { preconditionFailure() }
    precondition(value == session)
    let ticketLogin = BilibiliLogin(client: BilibiliClient { request in
        let url = request.url!
        precondition(request.value(forHTTPHeaderField: "Cookie") == nil)
        if url.host == "passport.bilibili.com" {
            let json = #"{"code":0,"data":{"code":0,"url":"https://passport.biligame.com/x/passport-login/web/crossDomain?ticket=mock&other=value"}}"#
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        precondition(url.absoluteString == "https://passport.biligame.com/x/passport-login/web/crossDomain?ticket=mock")
        let headers = ["Set-Cookie": "SESSDATA=\(session); Domain=.biligame.com; HttpOnly"]
        return (Data(), HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: headers)!)
    })
    guard case .authorized(let exchanged) = try await ticketLogin.poll(qr) else { preconditionFailure() }
    precondition(exchanged == session)
    for invalid in ["", "SESSDATA=bad value", "SESSDATA=x; Domain=example.org", "SESSDATA=old; Max-Age=0"] {
        do { _ = try await login(success, cookie: invalid).poll(qr); preconditionFailure() } catch is LumenError {}
    }

    let user = try await login(#"{"code":0,"data":{"isLogin":true,"mid":12345678901,"uname":"用户"}}"#).verify(value)
    precondition(user.mid == 12345678901 && user.name == "用户")
    for json in [#"{"code":-101}"#, #"{"code":0,"data":{"isLogin":false}}"#] {
        do { _ = try await login(json).verify(value); preconditionFailure() } catch is BilibiliLogin.Expired {}
    }
    for json in [#"{"code":-352}"#, #"{"code":0,"data":{"isLogin":true,"mid":0,"uname":"用户"}}"#] {
        do { _ = try await login(json).verify(value); preconditionFailure() } catch is LumenError {}
    }
    print("Bilibili QR login, cookie isolation and session verification OK")
}
