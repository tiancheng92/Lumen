import Foundation

func testCloudMusicCatalog() throws {
    let query = "你好 C++ & type=9 #1 %2F/? 🐈"
    let request = try CloudMusicCatalog.searchRequest(" \(query)\n")!
    precondition(request.httpMethod == "POST" && request.url?.absoluteString == "https://music.163.com/api/search/get/web")
    let form = String(decoding: request.httpBody!, as: UTF8.self)
    precondition(!form.contains("+") && form.hasSuffix("&type=1&limit=30&offset=0&total=true"))
    precondition(String(form.dropFirst(2).prefix { $0 != "&" }).removingPercentEncoding == query)
    let empty = try CloudMusicCatalog.searchRequest(" \n")
    precondition(empty == nil)

    let first = #"{"id":5000000001,"name":"甲","duration":90500,"artists":[{"name":"A"},{"name":"B"}],"album":{"name":"专辑"}}"#
    let second = #"{"id":2,"name":"乙","duration":45000,"artists":[],"album":{"name":"专辑"}}"#
    let songs = try CloudMusicCatalog.parse(Data("""
    {"code":200,"result":{"songs":[\(first),\(second),\(first)]}}
    """.utf8))
    precondition(songs.count == 2 && songs[0] == CloudSong(id: 5000000001, title: "甲", artist: "A / B",
                                                           album: "专辑", duration: 90.5, artwork: nil))
    let details = try CloudMusicCatalog.parse(Data("{\"code\":200,\"songs\":[\(first),\(second)]}".utf8))
    expectEqual(details, songs)
    let none = try CloudMusicCatalog.parse(Data(#"{"code":200,"result":{"songCount":0}}"#.utf8))
    precondition(none.isEmpty)
    for invalid in ["{}", #"{"code":200,"result":{}}"#, #"{"code":403}"#] {
        do {
            _ = try CloudMusicCatalog.parse(Data(invalid.utf8))
            preconditionFailure("Invalid search response")
        } catch let error as LumenError { precondition(error.message.contains("网易云音乐")) }
    }
    let detail = Data("""
    {"code":200,"songs":[{"id":2,"album":{"picUrl":"http://p1.music.126.net/b.jpg?old#x"}},
                          {"id":5000000001,"album":{"picUrl":"https://p2.music.126.net/a.jpg"}}]}
    """.utf8)
    let covered = CloudMusicCatalog.addingArtwork(to: songs, detail: detail)
    precondition(covered[0].artwork?.absoluteString == "https://p2.music.126.net/a.jpg?param=256y256")
    precondition(covered[1].artwork?.absoluteString == "https://p1.music.126.net/b.jpg?param=256y256")
    precondition(CloudMusicCatalog.addingArtwork(to: songs, detail: Data()) == songs)
    for invalid in ["https://p1.music.126.net.example.org/a", "https://notmusic.126.net/a", "https://music.126.net/a",
                    "https://u@p1.music.126.net/a", "https://p1.music.126.net:123/a", "file://p1.music.126.net/a"] {
        precondition(CloudMusicCatalog.artwork(invalid) == nil)
    }
    let matches = [
        CloudMusicSearchMatch(id: 2, title: "乙", artist: "歌手乙", album: "专辑", duration: 45, artwork: nil),
        CloudMusicSearchMatch(id: 5_000_000_001, title: "甲", artist: "A", album: "专辑", duration: 90, artwork: nil),
        CloudMusicSearchMatch(id: 99, title: "带封面", artist: "丙", album: "单曲", duration: 180,
                              artwork: URL(string: "https://p3.music.126.net/c.jpg?param=256y256")),
        CloudMusicSearchMatch(id: 100, title: "", artist: "", album: "", duration: 0, artwork: nil),
        CloudMusicSearchMatch(id: 101, title: "无版权隐藏", artist: "丁", album: "", duration: 120, artwork: nil, playable: false),
        CloudMusicSearchMatch(id: 0, title: "无效ID隐藏", artist: "戊", album: "", duration: 120, artwork: nil)
    ]
    let fullDetail = Data("""
    {"code":200,"songs":[
      {"id":5000000001,"name":"甲","duration":90500,"artists":[{"name":"A"},{"name":"B"}],"album":{"name":"专辑","picUrl":"https://p2.music.126.net/a.jpg"}},
      {"id":2,"name":"乙","duration":45000,"artists":[],"album":{"name":"专辑","picUrl":"http://p1.music.126.net/b.jpg?old#x"}}
    ]}
    """.utf8)
    let merged = CloudMusicCatalog.merge(matches, detail: fullDetail)
    expectEqual(merged.map(\.id), [2, 5_000_000_001, 99])
    expectEqual(merged[0].artwork?.absoluteString, "https://p1.music.126.net/b.jpg?param=256y256")
    expectEqual(merged[1].artist, "A / B")
    expectEqual(merged[2], CloudSong(id: 99, title: "带封面", artist: "丙", album: "单曲", duration: 180,
                                     artwork: URL(string: "https://p3.music.126.net/c.jpg?param=256y256")))
    let offlineMerged = CloudMusicCatalog.merge(matches, detail: nil)
    expectEqual(offlineMerged.map(\.id), [2, 5_000_000_001, 99])
    let unlimited = (1...35).map { index in
        CloudMusicSearchMatch(id: Int64(index), title: "曲目 \(index)", artist: "歌手", album: "", duration: 120, artwork: nil)
    }
    expectEqual(CloudMusicCatalog.merge(unlimited, detail: nil).count, 30)
    expectEqual(CloudMusicCatalog.merge(unlimited, detail: nil, limit: nil).count, 35)
    print("Cloud music catalog query, metadata, merge, album artwork and fallback OK")
}
