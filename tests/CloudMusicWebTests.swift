import Foundation

func testCloudMusicWeb(in folder: URL) async throws {
    let store = try Store(directory: folder.appending(path: "直连音乐"))
    expectEqual(try store.get("music_web_session"), "")
    expectEqual(try store.musicWebSession(), nil)

    let saved = CloudMusicWeb.Session(musicU: "test-music-u-token", csrf: "test-csrf",
                                      userID: 4242, nickname: "黑胶用户", vipType: 11)
    try store.saveMusicWebSession(saved)
    let rawStored = try store.get("music_web_session")
    precondition(!rawStored.isEmpty && !rawStored.contains("test-music-u-token") && !rawStored.contains("黑胶用户"))
    expectEqual(try Store(directory: folder.appending(path: "直连音乐")).musicWebSession(), saved)

    try store.saveMusicWebSession(nil)
    expectEqual(try store.musicWebSession(), nil)
    expectEqual(try store.get("music_web_session"), "")

    actor MockAPI {
        var pollCodes = [801, 802, 803]
        var detailCalls = 0
        var playlistDetailCalls = 0
        var lyricCalls = 0
        var streamForms: [String] = []
        var likedSongIDs: [String] = []
        var addedToCreated: [(pid: String, trackID: String)] = []
        var failPrimaryStreamFor: Set<Int64> = []
        var expireNext = false
        var duplicateAdd = false

        func setFailPrimary(_ ids: Set<Int64>) { failPrimaryStreamFor = ids }
        func setExpireNext(_ flag: Bool) { expireNext = flag }
        func setDuplicateAdd(_ flag: Bool) { duplicateAdd = flag }

        func handle(_ request: URLRequest, _ session: URLSession, _ limit: Int) throws -> (Data, HTTPURLResponse) {
            precondition(request.url?.host == "music.163.com" && request.url?.scheme == "https")
            precondition(session.configuration.httpCookieStorage == nil && session.configuration.urlCache == nil)
            precondition(request.httpMethod == "POST")
            let url = request.url!
            let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""

            func respond(_ json: String, headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
                return (Data(json.utf8), response)
            }

            if expireNext {
                expireNext = false
                return respond(#"{"code":301,"message":"需要登录"}"#)
            }

            switch url.path {
            case "/api/login/qrcode/unikey":
                precondition(form == "type=3")
                return respond(#"{"code":200,"unikey":"web-qr-key_1"}"#)
            case "/api/login/qrcode/client/login":
                precondition(form == "type=3&key=web-qr-key_1")
                let code = pollCodes.removeFirst()
                if code == 803 {
                    return respond(#"{"code":803,"message":"授权登陆成功"}"#, headers: [
                        "Set-Cookie": "MUSIC_U=svip_cookie_value; Path=/; HttpOnly, __csrf=csrf_123; Path=/"
                    ])
                }
                return respond("{\"code\":\(code)}")
            case "/api/nuser/account/get":
                precondition(cookie.contains("MUSIC_U=svip_cookie_value"))
                return respond(#"{"code":200,"account":{"id":7788,"vipType":11},"profile":{"userId":7788,"nickname":"测试黑胶","vipType":11}}"#)
            case "/api/cloudsearch/pc":
                precondition(cookie.contains("MUSIC_U=svip_cookie_value"))
                return respond(#"""
                {"code":200,"result":{"songs":[
                  {"id":1001,"name":"可播SVIP","ar":[{"name":"歌手A"}],"al":{"name":"专辑A","picUrl":"http://p1.music.126.net/a.jpg"},"dt":240000,"fee":1,"privilege":{"id":1001,"st":0,"pl":320000,"plLevel":"exhigh","fee":1,"cs":false}},
                  {"id":1002,"name":"无版权下架","ar":[{"name":"歌手B"}],"al":{"name":"专辑B"},"dt":200000,"fee":0,"privilege":{"id":1002,"st":-200,"pl":0,"plLevel":"none","fee":0,"cs":false}},
                  {"id":1003,"name":"未购数字专辑","ar":[{"name":"歌手C"}],"al":{"name":"专辑C"},"dt":210000,"fee":4,"privilege":{"id":1003,"st":0,"pl":0,"plLevel":"none","fee":4,"payed":0,"cs":false}},
                  {"id":1004,"name":"云盘匹配可播","ar":[{"name":"歌手D"}],"al":{"name":"专辑D"},"dt":180000,"fee":0,"privilege":{"id":1004,"st":-200,"pl":0,"plLevel":"none","fee":0,"cs":true}}
                ]}}
                """#)
            case "/api/v3/discovery/recommend/songs":
                return respond(#"""
                {"code":200,"data":{"dailySongs":[
                  {"id":2001,"name":"日推可听","ar":[{"name":"歌手甲"}],"al":{"name":"专甲","picUrl":"https://p2.music.126.net/d1.jpg"},"dt":195000,"fee":1},
                  {"id":2002,"name":"日推无版权","ar":[{"name":"歌手乙"}],"al":{"name":"专乙"},"dt":185000,"fee":0}
                ]}}
                """#)
            case "/api/v3/song/detail":
                detailCalls += 1
                if form.contains("2001") {
                    return respond(#"""
                    {"code":200,"songs":[
                      {"id":2001,"name":"日推可听","ar":[{"name":"歌手甲"}],"al":{"name":"专甲","picUrl":"https://p2.music.126.net/d1.jpg"},"dt":195000},
                      {"id":2002,"name":"日推无版权","ar":[{"name":"歌手乙"}],"al":{"name":"专乙"},"dt":185000}
                    ],"privileges":[
                      {"id":2001,"st":0,"pl":320000,"plLevel":"exhigh","fee":1,"cs":false},
                      {"id":2002,"st":-200,"pl":0,"plLevel":"none","fee":0,"cs":false}
                    ]}
                    """#)
                }
                return respond(#"""
                {"code":200,"songs":[
                  {"id":3003,"name":"分页第三首","ar":[{"name":"歌手丙"}],"al":{"name":"专丙","picUrl":"http://p3.music.126.net/p3.jpg"},"dt":205000}
                ],"privileges":[
                  {"id":3003,"st":0,"pl":320000,"plLevel":"exhigh","fee":1,"cs":false}
                ]}
                """#)
            case "/api/user/playlist":
                precondition(form.contains("uid=7788"))
                return respond(#"""
                {"code":200,"playlist":[
                  {"id":9002,"name":"别人歌单","trackCount":30,"specialType":0,"userId":9999,"creator":{"userId":9999,"nickname":"路人"},"coverImgUrl":"http://p1.music.126.net/c2.jpg"},
                  {"id":9001,"name":"我喜欢的音乐","trackCount":3,"specialType":5,"userId":7788,"creator":{"userId":7788,"nickname":"测试黑胶"},"coverImgUrl":"http://p1.music.126.net/c1.jpg"},
                  {"id":9003,"name":"自建歌单","trackCount":12,"specialType":0,"userId":7788,"creator":{"userId":7788,"nickname":"测试黑胶"}}
                ]}
                """#)
            case "/api/v6/playlist/detail":
                playlistDetailCalls += 1
                precondition(form == "id=9001&n=100")
                return respond(#"""
                {"code":200,"playlist":{
                  "id":9001,
                  "trackIds":[{"id":3001},{"id":3002},{"id":3003}],
                  "tracks":[
                    {"id":3001,"name":"歌单第一首","ar":[{"name":"歌手一"}],"al":{"name":"专一","picUrl":"http://p1.music.126.net/t1.jpg"},"dt":180000},
                    {"id":3002,"name":"歌单无版权","ar":[{"name":"歌手二"}],"al":{"name":"专二"},"dt":190000}
                  ]
                },"privileges":[
                  {"id":3001,"st":0,"pl":320000,"plLevel":"exhigh","fee":1,"cs":false},
                  {"id":3002,"st":-200,"pl":0,"plLevel":"none","fee":0,"cs":false}
                ]}
                """#)
            case "/api/song/like":
                precondition(form.contains("trackId=1001") && form.contains("like=true") && form.contains("csrf_token=csrf_123"))
                likedSongIDs.append("1001")
                return respond(#"{"code":200}"#)
            case "/api/playlist/manipulate/tracks":
                if duplicateAdd { return respond(#"{"code":502,"message":"歌单内歌曲重复"}"#) }
                precondition(form.contains("op=add") && form.contains("pid=9003") && form.contains("trackIds=%5B1001%5D"))
                addedToCreated.append(("9003", "1001"))
                return respond(#"{"code":200}"#)
            case "/api/song/enhance/player/url/v1":
                streamForms.append(form)
                if form.contains("1001") && !failPrimaryStreamFor.contains(1001) {
                    if form.contains("level=jymaster") {
                        return respond(#"{"code":200,"data":[{"id":1001,"code":200,"url":"http://m8.music.126.net/svip/1001.flac","br":1999000,"level":"jymaster","fee":1,"freeTrialInfo":null}]}"#)
                    }
                    return respond(#"{"code":200,"data":[{"id":1001,"code":200,"url":"http://m8.music.126.net/svip/1001.mp3","br":320000,"level":"exhigh","fee":1,"freeTrialInfo":null}]}"#)
                }
                if form.contains("1005") {
                    return respond(#"{"code":200,"data":[{"id":1005,"code":200,"url":"http://m702.music.126.net/trial/1005.mp3","br":128000,"level":"standard","fee":1,"freeTrialInfo":{"start":0,"end":30}}]}"#)
                }
                return respond(#"{"code":200,"data":[{"id":1002,"code":-110,"url":null,"fee":4}]}"#)
            case "/api/song/enhance/player/url":
                if form.contains("1001") {
                    return respond(#"{"code":200,"data":[{"id":1001,"code":200,"url":"https://m8.music.126.net/fallback/1001.mp3","br":320000,"level":"exhigh","fee":1}]}"#)
                }
                return respond(#"{"code":200,"data":[{"id":1002,"code":-110,"url":null,"fee":4}]}"#)
            case "/api/song/lyric":
                lyricCalls += 1
                precondition(form == "id=1001&lv=-1&tv=-1&rv=-1")
                return respond(#"{"code":200,"lrc":{"lyric":"[00:01.00]Hello world\n[00:05.00]Second"},"tlyric":{"lyric":"[00:01.00]你好世界"}}"#)
            default:
                preconditionFailure("Unexpected web music request: \(url.path)")
            }
        }
    }

    let api = MockAPI()
    let transport: CloudMusicWeb.Transport = { try await api.handle($0, $1, $2) }

    // QR login flow + cookie capture + profile fetch
    let challenge = try await CloudMusicWeb.beginLogin(transport: transport)
    expectEqual(challenge.key, "web-qr-key_1")
    expectEqual(challenge.url.absoluteString, "https://music.163.com/login?codekey=web-qr-key_1")
    guard case .waiting = try await CloudMusicWeb.pollLogin(key: challenge.key, transport: transport) else {
        preconditionFailure("Expected waiting state")
    }
    guard case .scanned = try await CloudMusicWeb.pollLogin(key: challenge.key, transport: transport) else {
        preconditionFailure("Expected scanned state")
    }
    guard case .authorized(let web) = try await CloudMusicWeb.pollLogin(key: challenge.key, transport: transport) else {
        preconditionFailure("Expected authorized state")
    }
    expectEqual(web.currentSession, CloudMusicWeb.Session(musicU: "svip_cookie_value", csrf: "csrf_123",
                                                          userID: 7788, nickname: "测试黑胶", vipType: 11))
    expectEqual(web.accountSummary, "测试黑胶 · 黑胶 VIP")

    // Restore verifies saved cookie and detects expired sessions cleanly
    let restored = try await CloudMusicWeb.restore(web.currentSession, transport: transport)
    expectEqual(restored.currentSession.userID, 7788)
    await api.setExpireNext(true)
    do {
        _ = try await CloudMusicWeb.restore(web.currentSession, transport: transport)
        preconditionFailure("Expected SessionExpired on 301 restore")
    } catch is CloudMusicWeb.SessionExpired {}

    // Search + privilege filtering (SVIP playable, taken down hidden, unpurchased album hidden, cloud song playable)
    let searchMatches = try await web.search("take my hand")!
    expectEqual(searchMatches.map(\.id), [1001, 1002, 1003, 1004])
    expectEqual(searchMatches.map(\.playable), [true, false, false, true])
    expectEqual(searchMatches[0].artwork?.absoluteString, "https://p1.music.126.net/a.jpg?param=256y256")

    // Daily recommendations + v3/song/detail privilege join
    let daily = try await web.recommendations()
    expectEqual(daily.map(\.id), [2001, 2002])
    expectEqual(daily.map(\.playable), [true, false])

    // Playlists ordered favorite -> created -> collected
    let lists = try await web.playlists()
    expectEqual(lists.map(\.id), ["9001", "9003", "9002"])
    expectEqual(lists.map(\.kind), [.favorite, .created, .collected])

    // Playlist tracks: page 0 served from v6/playlist/detail initial batch; page 2 fetches slice from v3/song/detail
    let page1 = try await web.playlistTracks("9001", offset: 0, limit: 2)
    expectEqual(page1.rawCount, 2)
    precondition(page1.hasMore)
    expectEqual(page1.matches.map(\.id), [3001, 3002])
    expectEqual(page1.matches.map(\.playable), [true, false])
    let detailCallsBefore = await api.detailCalls
    let page2 = try await web.playlistTracks("9001", offset: 2, limit: 2)
    expectEqual(page2.rawCount, 1)
    precondition(!page2.hasMore)
    expectEqual(page2.matches.map(\.id), [3003])
    expectEqual(page2.matches.map(\.playable), [true])
    expectEqual(await api.playlistDetailCalls, 1)
    expectEqual(await api.detailCalls, detailCallsBefore + 1)

    // Add to favorite + created playlists + duplicate handling + invalidates playlist cache
    try await web.addToPlaylist(lists[0], songID: 1001)
    expectEqual(await api.likedSongIDs, ["1001"])
    try await web.addToPlaylist(lists[1], songID: 1001)
    expectEqual(await api.addedToCreated.count, 1)
    await api.setDuplicateAdd(true)
    do {
        try await web.addToPlaylist(lists[1], songID: 1001)
        preconditionFailure("Expected duplicate add error")
    } catch let error as LumenError {
        precondition(error.message.contains("已在"))
    }
    await api.setDuplicateAdd(false)
    // Cache invalidated after liking into favorite playlist -> next load calls v6/playlist/detail again
    _ = try await web.playlistTracks("9001", offset: 0, limit: 2)
    expectEqual(await api.playlistDetailCalls, 2)

    // Stream URL resolution: default highest tier (jymaster/flac), explicit exhigh/mp3, HTTPS upgrade, trial note, fallback and unavailable
    let svipSong = CloudSong(id: 1001, title: "可播SVIP", artist: "歌手A", album: "专辑A", duration: 240, artwork: nil)
    let highestStream = try await web.streamURL(for: svipSong, quality: .highest)
    expectEqual(highestStream.url.absoluteString, "https://m8.music.126.net/svip/1001.flac")
    expectEqual(highestStream.qualityLabel, "母带")
    expectEqual(highestStream.note, nil)

    let exhighStream = try await web.streamURL(for: svipSong, quality: .exhigh)
    expectEqual(exhighStream.url.absoluteString, "https://m8.music.126.net/svip/1001.mp3")
    expectEqual(exhighStream.qualityLabel, "极高")
    let forms = await api.streamForms
    precondition(forms[0].contains("level=jymaster&encodeType=flac") && forms[1].contains("level=exhigh&encodeType=mp3"))

    await api.setFailPrimary([1001])
    let fallbackStream = try await web.streamURL(for: svipSong, quality: .highest)
    expectEqual(fallbackStream.url.absoluteString, "https://m8.music.126.net/fallback/1001.mp3")

    let trialSong = CloudSong(id: 1005, title: "试听", artist: "", album: "", duration: 180, artwork: nil)
    let trialStream = try await web.streamURL(for: trialSong, quality: .standard)
    expectEqual(trialStream.url.absoluteString, "https://m702.music.126.net/trial/1005.mp3")
    expectEqual(trialStream.note, "片段试听")
    expectEqual(trialStream.qualityLabel, "标准")

    let blockedSong = CloudSong(id: 1002, title: "未购", artist: "", album: "", duration: 200, artwork: nil)
    do {
        _ = try await web.streamURL(for: blockedSong, quality: .highest)
        preconditionFailure("Expected unavailable error")
    } catch let error as CloudMusicUnavailableError {
        precondition(error.message.contains("单独购买"))
    }

    // Lyrics fetch + bilingual parsing + in-memory cache
    let lyrics = try await web.lyrics(for: 1001)
    expectEqual(lyrics.lines.count, 2)
    expectEqual(lyrics.lines[0].text, "Hello world")
    expectEqual(lyrics.lines[0].translation, "你好世界")
    _ = try await web.lyrics(for: 1001)
    expectEqual(await api.lyricCalls, 1)

    print("Direct web music login, SQLite persistence, privileges, playlists and AVPlayer streams OK")
}
