import AVFoundation
import SQLite3
import os

private final class MockCloudMusicSession: CloudMusicSession, Sendable {
    private struct State {
        var searchResults: [CloudMusicSearchMatch]?
        var searchError: Error?
        var recommended: [CloudMusicSearchMatch] = []
        var recommendError: Error?
        var playlists: [CloudPlaylist] = []
        var playlistsError: Error?
        var playlistPages: [String: [Int: CloudMusicTrackPage]] = [:]
        var playlistTracksError: Error?
        var addedToPlaylists: [(playlistID: String, kind: CloudPlaylist.Kind, songID: Int64)] = []
        var addError: Error?
        var streams: [Int64: CloudMusicStream] = [:]
        var streamsByQuality: [Int64: [CloudMusicQuality: CloudMusicStream]] = [:]
        var streamErrors: [Int64: Error] = [:]
        var lyricsBySong: [Int64: CloudMusicLyrics] = [:]
        var requestedStreamIDs: [Int64] = []
        var requestedQualities: [(songID: Int64, quality: CloudMusicQuality)] = []
        var clearCacheCount = 0
        var shutdownCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setSearch(_ matches: [CloudMusicSearchMatch]?, error: Error? = nil) {
        state.withLock { $0.searchResults = matches; $0.searchError = error }
    }

    func setRecommendations(_ matches: [CloudMusicSearchMatch], error: Error? = nil) {
        state.withLock { $0.recommended = matches; $0.recommendError = error }
    }

    func setPlaylists(_ playlists: [CloudPlaylist], error: Error? = nil) {
        state.withLock { $0.playlists = playlists; $0.playlistsError = error }
    }

    func setPlaylistPage(_ playlistID: String, offset: Int, page: CloudMusicTrackPage, error: Error? = nil) {
        state.withLock {
            $0.playlistPages[playlistID, default: [:]][offset] = page
            $0.playlistTracksError = error
        }
    }

    func setAddError(_ error: Error?) {
        state.withLock { $0.addError = error }
    }

    func setStream(_ songID: Int64, stream: CloudMusicStream?, error: Error? = nil) {
        state.withLock {
            $0.streams[songID] = stream
            $0.streamErrors[songID] = error
        }
    }

    func setStream(_ songID: Int64, quality: CloudMusicQuality, stream: CloudMusicStream) {
        state.withLock { $0.streamsByQuality[songID, default: [:]][quality] = stream }
    }

    func setLyrics(_ songID: Int64, lyrics: CloudMusicLyrics) {
        state.withLock { $0.lyricsBySong[songID] = lyrics }
    }

    var addedToPlaylists: [(playlistID: String, kind: CloudPlaylist.Kind, songID: Int64)] {
        state.withLock { $0.addedToPlaylists }
    }
    var requestedStreamIDs: [Int64] { state.withLock { $0.requestedStreamIDs } }
    var requestedQualities: [(songID: Int64, quality: CloudMusicQuality)] { state.withLock { $0.requestedQualities } }
    var clearCacheCount: Int { state.withLock { $0.clearCacheCount } }
    var shutdownCount: Int { state.withLock { $0.shutdownCount } }

    func search(_ term: String) async throws -> [CloudMusicSearchMatch]? {
        let (matches, error) = state.withLock { ($0.searchResults, $0.searchError) }
        if let error { throw error }
        return matches
    }

    func recommendations() async throws -> [CloudMusicSearchMatch] {
        let (matches, error) = state.withLock { ($0.recommended, $0.recommendError) }
        if let error { throw error }
        return matches
    }

    func playlists() async throws -> [CloudPlaylist] {
        let (lists, error) = state.withLock { ($0.playlists, $0.playlistsError) }
        if let error { throw error }
        return lists
    }

    func playlistTracks(_ playlistID: String, offset: Int, limit: Int) async throws -> CloudMusicTrackPage {
        let (page, error) = state.withLock { ($0.playlistPages[playlistID]?[offset], $0.playlistTracksError) }
        if let error { throw error }
        return page ?? CloudMusicTrackPage(matches: [], rawCount: 0, hasMore: false)
    }

    func addToPlaylist(_ playlist: CloudPlaylist, songID: Int64) async throws {
        let error = state.withLock { state -> Error? in
            if let error = state.addError { return error }
            state.addedToPlaylists.append((playlist.id, playlist.kind, songID))
            return nil
        }
        if let error { throw error }
    }

    func streamURL(for song: CloudSong, quality: CloudMusicQuality) async throws -> CloudMusicStream {
        let (stream, error) = state.withLock { state -> (CloudMusicStream?, Error?) in
            state.requestedStreamIDs.append(song.id)
            state.requestedQualities.append((song.id, quality))
            let match = state.streamsByQuality[song.id]?[quality] ?? state.streams[song.id]
            return (match, state.streamErrors[song.id])
        }
        if let error { throw error }
        guard let stream else { throw CloudMusicUnavailableError(message: "该歌曲暂无版权或音源，暂无法播放。") }
        return stream
    }

    func lyrics(for songID: Int64) async throws -> CloudMusicLyrics {
        state.withLock { $0.lyricsBySong[songID] ?? .empty }
    }

    func clearCache() {
        state.withLock { $0.clearCacheCount += 1 }
    }

    func shutdown() {
        state.withLock { $0.shutdownCount += 1 }
    }
}

@MainActor func testCloudMusicPlayer(in directory: URL) async throws {
    let music = CloudMusicPlayer()
    let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 88200)!
    buffer.frameLength = buffer.frameCapacity
    memset(buffer.floatChannelData![0], 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)
    let first = directory.appending(path: "静音一.wav")
    let second = directory.appending(path: "静音二.wav")
    for file in [first, second] {
        let output = try AVAudioFile(forWriting: file, settings: format.settings)
        try output.write(from: buffer)
    }
    music.addFiles([first, first, URL(string: "https://example.org/test")!, second])
    precondition(music.library.map(\.title) == ["静音一", "静音二"])
    music.play(CloudSong(id: 42, title: "未授权", artist: "", album: "", duration: 1, artwork: nil))
    precondition(music.current == nil)
    func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        precondition(predicate(), music.error ?? "Music playback timed out")
    }
    music.loadRecommendations()
    try await waitFor { !music.busy }
    music.loadPlaylists()
    try await waitFor { !music.busy }
    precondition(music.recommended.isEmpty && music.playlists.isEmpty)

    music.toggle()
    try await waitFor { music.ready && music.position > 0 }
    precondition(music.playing && abs(music.duration - 2) < 0.1)
    music.toggle()
    precondition(!music.playing)
    music.seek(1)
    try await waitFor { abs(music.position - 1) < 0.1 }
    music.toggle()
    try await waitFor { music.current == music.library.last && music.ready }
    music.suspend()
    precondition(!music.playing)
    music.skip(-1)
    precondition(music.current == music.library.first && music.playing)
    music.clearLocalFiles()
    try await Task.sleep(for: .milliseconds(50))
    precondition(!music.ready && !music.playing && music.library.isEmpty && music.current == nil)

    // Online catalog playback via CloudMusicSession + native AVPlayer
    let session = MockCloudMusicSession()
    let online1 = CloudSong(id: 101, title: "晴天", artist: "周杰伦", album: "叶惠美", duration: 2, artwork: nil)
    let online2 = CloudSong(id: 102, title: "稻香", artist: "周杰伦", album: "魔杰座", duration: 2, artwork: nil)
    let invalidSong = CloudSong(id: 0, title: "无效", artist: "歌手", album: "", duration: 100, artwork: nil)
    session.setStream(101, stream: CloudMusicStream(url: first, note: "片段试听"))
    session.setStream(102, stream: CloudMusicStream(url: second, note: nil))
    precondition(!music.canPlay(online1))
    music.account = session
    precondition(music.canPlay(online1) && music.canPlay(online2) && !music.canPlay(invalidSong))

    music.play(online1)
    try await waitFor { music.ready && music.playing && music.current == online1 && music.playbackNote == "片段试听" }
    expectEqual(session.requestedStreamIDs, [101])
    precondition(abs(music.duration - 2) < 0.1)
    music.toggle()
    precondition(!music.playing)
    music.pause()
    precondition(!music.playing)
    music.seek(1)
    try await waitFor { abs(music.position - 1) < 0.1 }
    music.resume()
    precondition(music.playing)
    music.resume()
    precondition(music.playing)
    music.suspend()
    precondition(!music.playing)

    // Switching from online song to local file keeps local audio running even after disconnecting account
    music.addFiles([first])
    music.play(music.library[0])
    try await waitFor { music.ready && music.current == music.library[0] && music.playbackNote == nil }
    music.account = nil
    expectEqual(session.shutdownCount, 1)
    precondition(music.current == music.library[0] && music.playing)
    music.clearLocalFiles()

    // Non-expired failure keeps account; expired failure clears account and shuts it down
    let session2 = MockCloudMusicSession()
    session2.setStream(101, stream: nil, error: LumenError("网络异常，请重试。"))
    session2.setStream(102, stream: nil, error: CloudMusicWeb.SessionExpired())
    music.account = session2
    music.play(online1)
    try await waitFor { music.current == nil && music.error == "网络异常，请重试。" }
    precondition(music.account === session2)
    music.play(online2)
    try await waitFor { music.account == nil && music.current == nil && session2.shutdownCount == 1 }
    expectEqual(music.error, "网易云音乐登录已失效，请在设置中重新扫码登录。")

    // Restoring the account must not cancel a search already submitted by the user.
    let missing = CloudSong(id: 103, title: "无音源", artist: "", album: "", duration: 2, artwork: nil)
    let pending = CloudMusicPlayer(searchCatalog: { _, account in
        account == nil ? [] : [online1, missing, online2]
    })
    let restored = MockCloudMusicSession()
    restored.setStream(101, stream: CloudMusicStream(url: first, note: nil))
    restored.setStream(102, stream: CloudMusicStream(url: second, note: nil))
    pending.query = "搜索"
    pending.search()
    pending.account = restored
    try await waitFor { !pending.busy }
    expectEqual(pending.query, "搜索")
    expectEqual(pending.results, [online1, missing, online2])

    // The missing stream is in the middle of the search queue, with no fallback library.
    pending.play(online1)
    pending.showLibrary()
    try await waitFor { pending.ready }
    pending.seek(1.85)
    try await waitFor { pending.ready && pending.current == online2 }
    expectEqual(restored.requestedStreamIDs, [101, 103, 102])
    pending.disconnectAccount()
    pending.cyclePlayMode()
    precondition(pending.notice != nil)
    precondition(pending.disconnectAccount() && pending.notice == nil)

    // Multi-song search, daily recommendations, playlists, playable counts, add-to-playlist, pagination and SQLite session persistence
    let sessionStore = try Store(directory: directory.appending(path: "音乐会话"))
    let savedWebSession = CloudMusicWeb.Session(musicU: "saved-token", csrf: "csrf", userID: 7788, nickname: "黑胶", vipType: 11)
    try sessionStore.saveMusicWebSession(savedWebSession)
    let queued = CloudMusicPlayer(store: sessionStore, searchCatalog: { query, account in
        guard let account, let matches = try await account.search(query) else { return [] }
        return CloudMusicCatalog.merge(matches, detail: nil)
    }, recommendationsCatalog: { account in
        let matches = try await account.recommendations()
        return CloudMusicCatalog.merge(matches, detail: nil, limit: nil)
    }, playlistTracksCatalog: { playlistID, offset, limit, account in
        var currentOffset = offset
        var collected: [CloudMusicSearchMatch] = []
        var hasMore = false
        for _ in 0..<3 {
            let page = try await account.playlistTracks(playlistID, offset: currentOffset, limit: limit)
            currentOffset += page.rawCount
            hasMore = page.hasMore && page.rawCount > 0
            collected.append(contentsOf: page.matches.filter { $0.playable && $0.id > 0 })
            if !collected.isEmpty || !hasMore { break }
        }
        return (CloudMusicCatalog.merge(collected, detail: nil, limit: nil), currentOffset, hasMore)
    })

    let session4 = MockCloudMusicSession()
    session4.setSearch([
        CloudMusicSearchMatch(id: 101, title: "晴天", artist: "周杰伦", album: "叶惠美", duration: 2, artwork: nil),
        CloudMusicSearchMatch(id: 0, title: "无效ID", artist: "歌手", album: "", duration: 100, artwork: nil),
        CloudMusicSearchMatch(id: 104, title: "无版权", artist: "歌手", album: "", duration: 100, artwork: nil, playable: false),
        CloudMusicSearchMatch(id: 102, title: "稻香", artist: "周杰伦", album: "魔杰座", duration: 2, artwork: nil),
        CloudMusicSearchMatch(id: 105, title: "播放时无音源", artist: "歌手", album: "", duration: 180, artwork: nil)
    ])
    session4.setStream(101, stream: CloudMusicStream(url: first, note: nil))
    session4.setStream(102, stream: CloudMusicStream(url: second, note: nil))
    session4.setStream(105, stream: nil, error: CloudMusicUnavailableError(message: "该歌曲暂无版权或音源，暂无法播放。"))
    queued.setAccount(session4)
    queued.query = "周杰伦"
    queued.search()
    try await waitFor { !queued.busy && queued.results?.map(\.id) == [101, 102, 105] }
    precondition(queued.canToggle)
    // Runtime unavailable failure removes the unplayable song from search results and queue
    queued.play(queued.results![2])
    try await waitFor { queued.current == nil && queued.results?.map(\.id) == [101, 102] }
    expectEqual(queued.error, "该歌曲暂无版权或音源，暂无法播放。")
    queued.toggle()
    try await waitFor { queued.ready && queued.current?.id == 101 }
    precondition(queued.canSkip)
    // Returning to library view preserves the active search queue for skipping and auto-advance
    queued.showLibrary()
    precondition(queued.results == nil && queued.canSkip)
    queued.skip(1)
    try await waitFor { queued.ready && queued.current?.id == 102 }
    queued.skip(-1)
    try await waitFor { queued.ready && queued.current?.id == 101 }
    // Disconnecting without clearing preserves the saved SQLite session (used on app quit)
    queued.disconnectAccount(clearSavedSession: false)
    expectEqual(try sessionStore.musicWebSession(), savedWebSession)
    expectEqual(session4.shutdownCount, 1)

    // Daily recommendations and user playlists with unplayable filtering, playable counts and pagination
    let sessionPlaylist = MockCloudMusicSession()
    sessionPlaylist.setRecommendations([
        CloudMusicSearchMatch(id: 201, title: "日推一", artist: "歌手", album: "", duration: 2, artwork: nil),
        CloudMusicSearchMatch(id: 202, title: "日推不可播", artist: "歌手", album: "", duration: 2, artwork: nil, playable: false),
        CloudMusicSearchMatch(id: 203, title: "日推二", artist: "歌手", album: "", duration: 2, artwork: nil)
    ])
    sessionPlaylist.setStream(201, stream: nil, error: CloudMusicUnavailableError(message: "该歌曲暂无版权或音源，暂无法播放。"))
    sessionPlaylist.setStream(303, stream: CloudMusicStream(url: first, note: nil))
    sessionPlaylist.setStream(305, stream: CloudMusicStream(url: second, note: nil))
    let fav = CloudPlaylist(id: "fav1", name: "我喜欢的音乐", trackCount: 10, artwork: nil, kind: .favorite)
    let createdList = CloudPlaylist(id: "pl2", name: "深夜听歌", trackCount: 5, artwork: nil, kind: .created)
    let collectedList = CloudPlaylist(id: "pl3", name: "他人歌单", trackCount: 20, artwork: nil, creator: "作者", kind: .collected)
    sessionPlaylist.setPlaylists([fav, createdList, collectedList])
    sessionPlaylist.setPlaylistPage("fav1", offset: 0, page: CloudMusicTrackPage(matches: [
        CloudMusicSearchMatch(id: 301, title: "无版权一", artist: "歌手", album: "", duration: 180, artwork: nil, playable: false),
        CloudMusicSearchMatch(id: 302, title: "无版权二", artist: "歌手", album: "", duration: 180, artwork: nil, playable: false)
    ], rawCount: 2, hasMore: true))
    sessionPlaylist.setPlaylistPage("fav1", offset: 2, page: CloudMusicTrackPage(matches: [
        CloudMusicSearchMatch(id: 303, title: "歌单可播一", artist: "歌手", album: "", duration: 2, artwork: nil),
        CloudMusicSearchMatch(id: 304, title: "歌单无版权", artist: "歌手", album: "", duration: 190, artwork: nil, playable: false)
    ], rawCount: 2, hasMore: true))
    sessionPlaylist.setPlaylistPage("fav1", offset: 4, page: CloudMusicTrackPage(matches: [
        CloudMusicSearchMatch(id: 305, title: "歌单可播二", artist: "歌手", album: "", duration: 2, artwork: nil)
    ], rawCount: 1, hasMore: false))
    queued.setAccount(sessionPlaylist)
    queued.openPlaylist(fav)
    queued.selectTab(.playlists)
    try await waitFor { !queued.busy }
    precondition(queued.selectedPlaylist == nil && queued.playlists == [fav, createdList, collectedList])
    queued.selectTab(.recommend)
    try await waitFor { !queued.busy && queued.recommended.map(\.id) == [201, 203] }
    // Playing from daily recommendations hides any runtime unavailable song
    queued.play(queued.recommended[0])
    try await waitFor { queued.current == nil && queued.recommended.map(\.id) == [203] }
    queued.loadRecommendations(force: true)
    try await waitFor { !queued.busy && queued.recommended.map(\.id) == [203] }
    precondition(sessionPlaylist.clearCacheCount >= 1)

    sessionPlaylist.setPlaylistPage("pl2", offset: 0, page: CloudMusicTrackPage(matches: [
        CloudMusicSearchMatch(id: 401, title: "深夜一", artist: "歌手", album: "", duration: 180, artwork: nil),
        CloudMusicSearchMatch(id: 402, title: "深夜无版权", artist: "歌手", album: "", duration: 180, artwork: nil, playable: false),
        CloudMusicSearchMatch(id: 403, title: "深夜二", artist: "歌手", album: "", duration: 180, artwork: nil)
    ], rawCount: 3, hasMore: false))
    queued.visible = true
    queued.selectTab(.playlists)
    try await waitFor { !queued.busy && queued.playlists == [fav, createdList, collectedList] }
    try await waitFor { queued.playlistPlayableCounts["pl2"] == .init(count: 2, complete: true) }
    expectEqual(queued.playlistPlayableCounts["fav1"], .init(count: 0, complete: false))
    expectEqual(queued.writablePlaylists, [fav, createdList])
    queued.openPlaylist(fav)
    try await waitFor { !queued.busy && queued.playlistTracks.map(\.id) == [303] && queued.playlistHasMore }
    expectEqual(queued.playlistPlayableCounts["fav1"], .init(count: 1, complete: false))

    let recSong = queued.recommended[0]
    precondition(queued.canAddToPlaylist(recSong))
    queued.addSong(recSong, to: fav)
    try await waitFor { !queued.addingToPlaylist && queued.notice == "已加入「我喜欢的音乐」" }
    expectEqual(sessionPlaylist.addedToPlaylists.count, 1)
    expectEqual(sessionPlaylist.addedToPlaylists[0].playlistID, "fav1")
    expectEqual(sessionPlaylist.addedToPlaylists[0].songID, recSong.id)
    expectEqual(queued.playlists[0].trackCount, 11)
    expectEqual(queued.playlistPlayableCounts["fav1"], .init(count: 2, complete: false))
    expectEqual(queued.playlistTracks.map(\.id), [203, 303])

    queued.addSong(recSong, to: createdList)
    try await waitFor { !queued.addingToPlaylist && queued.notice == "已加入「深夜听歌」" }
    expectEqual(queued.playlists[1].trackCount, 6)
    expectEqual(queued.playlistPlayableCounts["pl2"], .init(count: 3, complete: true))
    sessionPlaylist.setAddError(LumenError("该歌曲已在这张歌单中。"))
    queued.addSong(recSong, to: createdList)
    try await waitFor { !queued.addingToPlaylist && queued.error == "该歌曲已在这张歌单中。" }
    sessionPlaylist.setAddError(nil)

    queued.play(queued.playlistTracks[1])
    try await waitFor { queued.ready && queued.current?.id == 303 }
    queued.loadMorePlaylistTracks()
    try await waitFor { !queued.busy && queued.playlistTracks.map(\.id) == [203, 303, 305] && !queued.playlistHasMore }
    expectEqual(queued.playlistPlayableCounts["fav1"], .init(count: 3, complete: true))
    precondition(queued.canSkip)
    queued.seek(1.85)
    try await waitFor { queued.current?.id == 305 && queued.ready }
    queued.closePlaylist()
    queued.visible = false
    precondition(queued.selectedPlaylist == nil && queued.playlistTracks.isEmpty)

    // Expired session during search disconnects account and clears saved SQLite session
    let session5 = MockCloudMusicSession()
    session5.setSearch(nil, error: CloudMusicWeb.SessionExpired())
    queued.setAccount(session5)
    queued.query = "晴天"
    queued.search()
    try await waitFor { !queued.busy && queued.account == nil && session5.shutdownCount == 1 }
    expectEqual(try sessionStore.musicWebSession(), nil)
    expectEqual(queued.error, "网易云音乐登录已失效，请在设置中重新扫码登录。")

    // Continuous sequential wrap, shuffle bag/history, repeat-one, lyrics sync, and highest-quality selection + downgrade
    let modeStore = try Store(directory: directory.appending(path: "播放模式与字幕"))
    let advanced = CloudMusicPlayer(store: modeStore, searchCatalog: { query, account in
        guard let account, let matches = try await account.search(query) else { return [] }
        return CloudMusicCatalog.merge(matches, detail: nil)
    }, recommendationsCatalog: { account in
        let matches = try await account.recommendations()
        return CloudMusicCatalog.merge(matches, detail: nil, limit: nil)
    }, shuffleOrder: { Array($0.reversed()) })
    precondition(advanced.lyricsEnabled && advanced.lyricsTranslationEnabled && !advanced.hasCustomLyricsPosition)
    expectEqual(advanced.playMode, .sequential)
    expectEqual(advanced.audioQuality, .highest)

    let modeSession = MockCloudMusicSession()
    modeSession.setRecommendations([
        CloudMusicSearchMatch(id: 601, title: "推荐一", artist: "甲", album: "", duration: 2, artwork: nil),
        CloudMusicSearchMatch(id: 602, title: "推荐二", artist: "乙", album: "", duration: 2, artwork: nil),
        CloudMusicSearchMatch(id: 603, title: "推荐三", artist: "丙", album: "", duration: 2, artwork: nil)
    ])
    modeSession.setStream(601, quality: .highest, stream: CloudMusicStream(url: first, note: nil, qualityLabel: "母带"))
    modeSession.setStream(601, quality: .exhigh, stream: CloudMusicStream(url: second, note: nil, qualityLabel: "极高"))
    modeSession.setStream(602, stream: CloudMusicStream(url: second, note: nil, qualityLabel: "无损"))
    modeSession.setStream(603, stream: CloudMusicStream(url: first, note: nil, qualityLabel: "极高"))
    modeSession.setLyrics(601, lyrics: CloudMusicLyrics.parse(lrc: "[00:00.20]第一行\n[00:01.00]第二行",
                                                              tlyric: "[00:01.00]Second line"))
    advanced.setAccount(modeSession)
    advanced.loadRecommendations(force: true)
    try await waitFor { !advanced.busy && advanced.recommended.map(\.id) == [601, 602, 603] }

    // Default highest quality + live lyric sync on seek
    advanced.play(advanced.recommended[0])
    try await waitFor { advanced.ready && advanced.current?.id == 601 && advanced.playingQualityLabel == "母带" }
    expectEqual(modeSession.requestedQualities.last?.quality, .highest)
    try await waitFor { advanced.lyrics.lines.count == 2 }
    advanced.seek(1.1)
    expectEqual(advanced.currentLyric?.text, "第二行")
    expectEqual(advanced.currentLyric?.translation, "Second line")

    // Switching audio quality reloads current track at the chosen quality and persists in SQLite
    advanced.setAudioQuality(.exhigh)
    try await waitFor { advanced.ready && advanced.playingQualityLabel == "极高" }
    expectEqual(try modeStore.get("music_audio_quality"), "exhigh")

    // Shuffle mode uses deterministic reversed order ([603, 602]) and back goes through shuffle history
    advanced.setPlayMode(.shuffle)
    expectEqual(try modeStore.get("music_play_mode"), "shuffle")
    advanced.skip(1)
    try await waitFor { advanced.ready && advanced.current?.id == 603 }
    advanced.skip(1)
    try await waitFor { advanced.ready && advanced.current?.id == 602 }
    advanced.skip(-1)
    try await waitFor { advanced.ready && advanced.current?.id == 603 }

    // Repeat-one replays same track automatically on track end, while manual skip still advances
    advanced.setPlayMode(.repeatOne)
    advanced.seek(1.9)
    try await Task.sleep(for: .milliseconds(350))
    expectEqual(advanced.current?.id, 603)
    precondition(advanced.playing)
    advanced.skip(1)
    try await waitFor { advanced.ready && advanced.current?.id == 601 }

    // Sequential wraps from last track back to first seamlessly
    advanced.setPlayMode(.sequential)
    advanced.play(advanced.recommended[2])
    try await waitFor { advanced.ready && advanced.current?.id == 603 }
    advanced.seek(1.85)
    try await waitFor { advanced.ready && advanced.current?.id == 601 }

    // Single-song search automatically continues into loaded recommendations when the track ends
    modeSession.setSearch([CloudMusicSearchMatch(id: 699, title: "单曲搜索", artist: "丁", album: "", duration: 2, artwork: nil)])
    modeSession.setStream(699, stream: CloudMusicStream(url: first, note: nil, qualityLabel: "无损"))
    advanced.query = "单曲"
    advanced.search()
    try await waitFor { !advanced.busy && advanced.results?.map(\.id) == [699] }
    advanced.play(advanced.results![0])
    try await waitFor { advanced.ready && advanced.current?.id == 699 }
    advanced.seek(1.85)
    try await waitFor { advanced.ready && advanced.current?.id == 601 }

    // Lyrics settings persist across restarts in SQLite
    advanced.setLyricsEnabled(false)
    advanced.setLyricsTranslationEnabled(false)
    advanced.setLyricsPosition(CGPoint(x: 0.2, y: 0.3))
    let reloaded = CloudMusicPlayer(store: modeStore)
    precondition(!reloaded.lyricsEnabled && !reloaded.lyricsTranslationEnabled && reloaded.hasCustomLyricsPosition)
    expectEqual(reloaded.playMode, .sequential)
    expectEqual(reloaded.audioQuality, .exhigh)
    reloaded.resetLyricsPosition()
    let clearedPos = try modeStore.get("music_lyrics_position")
    precondition(!reloaded.hasCustomLyricsPosition && clearedPos.isEmpty)
    // A failed logout must leave the account available for retry.
    try modeStore.saveMusicWebSession(savedWebSession)
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    precondition(sqlite3_open(modeStore.directory + "/Lumen.sqlite3", &db) == SQLITE_OK)
    let refuseLogout = """
        CREATE TRIGGER refuse_logout BEFORE DELETE ON local_keys WHEN OLD.account='music_web'
        BEGIN SELECT RAISE(ABORT, 'rollback'); END;
        """
    precondition(sqlite3_exec(db, refuseLogout, nil, nil, nil) == SQLITE_OK)
    precondition(!advanced.disconnectAccount() && advanced.account === modeSession)
    expectEqual(try modeStore.musicWebSession(), savedWebSession)
    precondition(sqlite3_exec(db, "DROP TRIGGER refuse_logout", nil, nil, nil) == SQLITE_OK)
    precondition(advanced.disconnectAccount() && advanced.account == nil)
    expectEqual(try modeStore.musicWebSession(), nil)
    print("Music local and online playback, queue, seeking, pause/resume, errors, suspension and shutdown OK")
}
