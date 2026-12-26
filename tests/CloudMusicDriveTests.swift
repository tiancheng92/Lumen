import Foundation

func testCloudMusicDrive() async throws {
    actor Replies {
        var statuses = [801, 802, 803]

        func send(_ request: URLRequest, _ session: URLSession, _ limit: Int) throws -> Data {
            precondition(request.url?.host == "music.163.com" && request.url?.scheme == "https")
            precondition(session.configuration.httpCookieStorage !== HTTPCookieStorage.shared)
            precondition(session.configuration.urlCache == nil && request.httpMethod == "POST")
            let form = String(decoding: request.httpBody!, as: UTF8.self)
            switch request.url?.path {
            case "/api/login/qrcode/unikey":
                return Data(#"{"code":200,"unikey":"test-key"}"#.utf8)
            case "/api/login/qrcode/client/login":
                precondition(form == "type=3&key=test-key")
                return Data("{\"code\":\(statuses.removeFirst())}".utf8)
            case "/api/v1/cloud/get":
                if form == "limit=100&offset=2" { return Data(#"{"code":301}"#.utf8) }
                precondition(form == "limit=100&offset=0")
                return Data(#"""
                {"code":200,"count":3,"data":[
                  {"songId":42,"fileName":"file.flac","song":"标题","simpleSong":{"ar":[{"name":"演奏者"}],"dt":42500}},
                  {"songId":43,"fileName":"untitled.mp3","simpleSong":null}
                ]}
                """#.utf8)
            case "/api/cloud/dowonload":
                if form == "songId=43" { return Data(#"{"code":200,"url":"https://music.126.net.invalid/track"}"#.utf8) }
                precondition(form == "songId=42")
                return Data(#"{"code":200,"url":"https://m1.music.126.net/file?test=1"}"#.utf8)
            default: preconditionFailure("Unexpected cloud drive request")
            }
        }
    }

    let replies = Replies()
    let drive = CloudMusicDrive { try await replies.send($0, $1, $2) }
    func rejected(_ id: Int64) async {
        let file = try? await drive.fileURL(for: id)
        precondition(file == nil, "Unverified cloud file")
    }
    await rejected(42)
    let code = try await drive.signInCode()
    precondition(code.absoluteString == "https://music.163.com/login?codekey=test-key")
    for expected in [CloudMusicDrive.SignIn.waiting, .scanned, .authorized] {
        let state = try await drive.poll()
        precondition(state == expected)
    }
    await rejected(42)
    let page = try await drive.files(offset: 0)
    precondition(page.more && page.next == 2 && page.songs.map(\.id) == [42, 43])
    precondition(page.songs[0].artist == "演奏者" && page.songs[0].duration == 42.5)
    precondition(page.songs[1].title == "untitled.mp3")
    let url = try await drive.fileURL(for: 42)
    precondition(url.absoluteString == "https://m1.music.126.net/file?test=1")
    await rejected(43)
    await rejected(44)
    do { _ = try await drive.files(offset: 2); preconditionFailure("Expired cloud session") }
    catch is LumenError {}
    await rejected(42)
    print("Cloud drive sign-in, private library membership, CDN and session expiry OK")
}
