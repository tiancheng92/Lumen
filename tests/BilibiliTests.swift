import AppKit
import os

@MainActor func testBilibili(in folder: URL) async throws {
    let directory = folder.appending(path: "视频测试")
    let store = try Store(directory: directory)
    expectEqual(try store.bilibiliSession(), nil)
    let token = "mock%2Ctest-session"
    let row = #"{"bvid":"BV1234567890","title":"首条","uri":"https://example.org/","goto":"av","stat":{"view":12345},"duration":3721,"owner":{"name":"作者"},"pic":"http://i2.hdslb.com/bfs/archive/test.jpg"}"#
    let resizedRow = #"{"bvid":"BV1234567891","title":"带参数封面","goto":"av","stat":{"view":500},"duration":65,"owner":{"name":"作者"},"pic":"https://i1.hdslb.com/bfs/archive/my%20cover.jpg@672w_378h_1c.webp"}"#
    let key = String(repeating: "b", count: 32)
    let navCalls = OSAllocatedUnfairLock(initialState: 0)
    let client = BilibiliClient { request in
        let url = request.url!
        let cookie = request.value(forHTTPHeaderField: "Cookie")
        var headers = [String: String]()
        let json: String
        switch url.path {
        case "/x/web-interface/popular":
            precondition(cookie == nil)
            json = #"{"code":0,"data":{"list":[\#(row),\#(row),\#(resizedRow),null,{"bvid":"BV1234/56789","title":"bad"}]}}"#
        case "/x/passport-login/web/qrcode/generate":
            precondition(cookie == nil)
            json = #"{"code":0,"data":{"url":"https://account.bilibili.com/h5/account-h5/auth/scan-web?qrcode_key=\#(key)","qrcode_key":"\#(key)"}}"#
        case "/x/passport-login/web/qrcode/poll":
            precondition(cookie == nil)
            json = #"{"code":0,"data":{"code":0}}"#
            headers["Set-Cookie"] = "SESSDATA=\(token); Domain=.bilibili.com; Path=/; HttpOnly"
        case "/x/web-interface/nav":
            precondition(cookie == "SESSDATA=\(token)")
            navCalls.withLock { $0 += 1 }
            json = #"{"code":0,"data":{"isLogin":true,"mid":42,"uname":"测试用户"}}"#
        case "/x/web-interface/index/top/feed/rcmd":
            precondition(cookie == "SESSDATA=\(token)")
            let first = url.query?.contains("fresh_idx=1&") == true
            json = #"{"code":0,"data":{"mid":42,"item":[\#(row),{"goto":"live","bvid":"BV0123456789","title":"直播"},{"goto":"av","title":"\#(first ? "推荐" : "下一批")","bvid":"BV0000000002","pic":"https://example.org/bfs/sample.jpg"}]}}"#
        default: preconditionFailure()
        }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
    }

    let flow = BilibiliFlow(store: store, client: client)
    flow.refresh()
    await flow.task?.value
    precondition(flow.videos.count == 2)
    let video = flow.videos[0]
    precondition(video.title == "首条" && video.author == "作者" && video.duration == "1:02:01" && video.views == "1.2万")
    expectEqual(video.cover?.absoluteString, "https://i2.hdslb.com/bfs/archive/test.jpg@192w_108h_1c.webp")
    expectEqual(flow.videos[1].cover?.absoluteString, "https://i1.hdslb.com/bfs/archive/my%20cover.jpg@192w_108h_1c.webp")
    expectEqual(video.url.absoluteString, "https://www.bilibili.com/video/BV1234567890/")
    flow.select(.recommended)
    await flow.task?.value
    precondition(flow.accountName == "测试用户" && flow.qrCode == nil && flow.videos.count == 2)
    precondition(flow.videos.last?.title == "推荐" && flow.videos.last?.cover == nil)
    let encrypted = try store.get("bilibili_session")
    precondition(!encrypted.isEmpty && !encrypted.contains(token))
    let reopened = try Store(directory: directory)
    expectEqual(try reopened.bilibiliSession(), token)
    let navBeforeRestore = navCalls.withLock { $0 }
    let restored = BilibiliFlow(store: reopened, client: client)
    restored.select(.recommended)
    await restored.task?.value
    precondition(restored.accountName == "测试用户" && restored.videos.count == 2)
    restored.refresh()
    await restored.task?.value
    precondition(restored.videos.last?.title == "下一批")
    // Refreshing recommendations reuses the verified session without hitting /nav again
    expectEqual(navCalls.withLock { $0 } - navBeforeRestore, 1)

    // Risk-control & HTTP 412 rate limits produce clear errors
    let riskClient = BilibiliClient { request in
        (Data(#"{"code":-352}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    do {
        _ = try await riskClient.videos(page: 1, account: nil)
        preconditionFailure("Expected rate-limit error")
    } catch let error as LumenError {
        precondition(error.message.contains("频率限制"))
    }
    let throttledClient = BilibiliClient { request in
        (Data(), HTTPURLResponse(url: request.url!, statusCode: 412, httpVersion: nil, headerFields: nil)!)
    }
    do {
        _ = try await throttledClient.videos(page: 1, account: nil)
        preconditionFailure("Expected HTTP 412 error")
    } catch let error as LumenError {
        precondition(error.message.contains("频繁"))
    }

    for mid in [0, 43] {
        let wrongFeed = BilibiliClient { request in
            let json = #"{"code":0,"data":{"mid":\#(mid),"item":[\#(row)]}}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do {
            _ = try await wrongFeed.videos(page: 1, account: (token, 42))
            preconditionFailure("Wrong account feed")
        } catch is LumenError {}
    }
    restored.select(.popular)
    restored.logout()
    await restored.task?.value
    precondition(!restored.hasSession && restored.accountName == nil && restored.videos.count == 2)
    expectEqual(try store.bilibiliSession(), nil)
    try store.set("bilibili_session", "broken")
    let broken = BilibiliFlow(store: store, client: client)
    broken.select(.recommended)
    await broken.task?.value
    precondition(broken.error != nil && broken.hasSession && broken.needsRelogin)
    broken.relogin()
    await broken.task?.value
    precondition(broken.error == nil && !broken.needsRelogin && broken.accountName == "测试用户" && broken.videos.count == 2)
    broken.logout()
    expectEqual(try store.get("bilibili_session"), "")
    try store.saveBilibiliSession(token)
    let expired = BilibiliFlow(store: store, client: BilibiliClient { request in
        (Data(#"{"code":-101}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    })
    expired.select(.recommended)
    await expired.task?.value
    precondition(expired.error != nil && !expired.hasSession && expired.videos.isEmpty)
    expectEqual(try store.bilibiliSession(), nil)
    broken.refresh()
    let deadline = ContinuousClock.now + .seconds(3)
    while broken.qrCode == nil, .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    precondition(broken.qrCode != nil)
    let cancelled = broken.task
    broken.select(.popular)
    await cancelled?.value
    await broken.task?.value
    precondition(broken.qrCode == nil && broken.tab == .popular && broken.videos.count == 2)
    expectEqual(try store.bilibiliSession(), nil)
    print("Bilibili video filtering, account matching, login persistence, cancellation and logout OK")
}
