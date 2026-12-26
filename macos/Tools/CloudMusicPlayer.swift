import AppKit
import AVFoundation
import Observation
import UniformTypeIdentifiers

@MainActor @Observable
final class CloudMusicPlayer {
    enum BrowseTab: String, CaseIterable, Equatable {
        case recommend = "每日推荐"
        case playlists = "我的歌单"
        case library = "本地与云盘"
    }

    enum PlayMode: String, CaseIterable, Equatable, Sendable {
        case sequential
        case shuffle
        case repeatOne

        var title: String {
            switch self {
            case .sequential: "顺序连播"
            case .shuffle: "随机播放"
            case .repeatOne: "单曲循环"
            }
        }

        var symbol: String {
            switch self {
            case .sequential: "repeat"
            case .shuffle: "shuffle"
            case .repeatOne: "repeat.1"
            }
        }

        var next: PlayMode {
            switch self {
            case .sequential: .shuffle
            case .shuffle: .repeatOne
            case .repeatOne: .sequential
            }
        }
    }

    struct PlaylistPlayableCount: Equatable, Sendable {
        let count: Int
        let complete: Bool
    }

    var query = ""
    var account: (any CloudMusicSession)? {
        didSet {
            guard oldValue !== account else { return }
            oldValue?.shutdown()
            if let current, !isLocalOrDrive(current) { stop() }
            mutation?.cancel()
            mutation = nil
            backgroundPlaylists?.cancel()
            backgroundPlaylists = nil
            playlistCountScan?.cancel()
            playlistCountScan = nil
            noticeTimer?.cancel()
            noticeTimer = nil
            notice = nil
            recommended.removeAll()
            recommendedLoaded = false
            playlists.removeAll()
            playlistsLoaded = false
            playlistPlayableCounts.removeAll()
            selectedPlaylist = nil
            playlistTracks.removeAll()
            playlistOffset = 0
            playlistHasMore = false
            hiddenUnavailableIDs.removeAll()
            queue.removeAll { !canPlay($0) }
            resetShuffleState()
            if account != nil {
                if !userChoseTab && library.isEmpty { tab = .recommend }
            } else if !library.isEmpty {
                tab = .library
            }
            if oldValue != nil { showLibrary() }
            else if results != nil && !busy { search() }
            if account != nil && visible && results == nil && signInURL == nil { loadCurrentTabIfNeeded() }
        }
    }
    private(set) var tab: BrowseTab = .recommend
    private(set) var playMode: PlayMode = .sequential
    private(set) var audioQuality: CloudMusicQuality = .highest
    private(set) var playingQualityLabel: String?
    private(set) var lyricsEnabled: Bool = true
    private(set) var lyricsTranslationEnabled: Bool = true
    private(set) var lyricsPosition: CGPoint?
    private(set) var lyrics: CloudMusicLyrics = .empty
    private(set) var currentLyric: CloudMusicLyricLine?
    private(set) var results: [CloudSong]?
    private(set) var recommended: [CloudSong] = []
    private(set) var recommendedLoaded = false
    private(set) var playlists: [CloudPlaylist] = []
    private(set) var playlistsLoaded = false
    private(set) var playlistPlayableCounts: [String: PlaylistPlayableCount] = [:]
    private(set) var selectedPlaylist: CloudPlaylist?
    private(set) var playlistTracks: [CloudSong] = []
    private var playlistOffset = 0
    private(set) var playlistHasMore = false
    private var hiddenUnavailableIDs = Set<Int64>()
    private var userChoseTab = false
    private(set) var library: [CloudSong] = []
    private var queue: [CloudSong] = []
    private var shuffleHistory: [Int64] = []
    private var shuffleRemaining: [Int64] = []
    private var consecutiveAutoSkips = 0
    private var activeStreamQuality: CloudMusicQuality?
    private var downgradedStreamForTrack = false
    private var pendingResumePosition: Double?
    private var more = false
    private(set) var signInURL: URL?
    private(set) var scanned = false
    private(set) var error: String?
    private(set) var notice: String?
    private(set) var current: CloudSong?
    private(set) var playbackNote: String?
    private(set) var playing = false
    private(set) var ready = false
    private(set) var choosingFiles = false
    var visible = false {
        didSet {
            guard visible != oldValue else { return }
            if !visible {
                playlistCountScan?.cancel()
                playlistCountScan = nil
            }
        }
    }

    private let store: Store?
    private var drive: CloudMusicDrive?
    private let searchCatalog: @Sendable (String, (any CloudMusicSession)?) async throws -> [CloudSong]
    private let recommendationsCatalog: @Sendable (any CloudMusicSession) async throws -> [CloudSong]
    private let playlistTracksCatalog: @Sendable (String, Int, Int, any CloudMusicSession) async throws -> (songs: [CloudSong], nextOffset: Int, hasMore: Bool)
    private let publicLyricsFetcher: @Sendable (Int64) async throws -> CloudMusicLyrics
    private let shuffleOrder: ([Int64]) -> [Int64]
    private var request: Task<Void, Never>?
    private var restoring: Task<Void, Never>?
    private var mutation: Task<Void, Never>?
    private var noticeTimer: Task<Void, Never>?
    private var backgroundPlaylists: Task<Void, Never>?
    private var playlistCountScan: Task<Void, Never>?
    private var lyricsTask: Task<Void, Never>?
    @ObservationIgnored private var lyricsOverlay: CloudMusicLyricsOverlay?
    @ObservationIgnored private var systemMedia: CloudMusicSystemMedia?

    init(store: Store? = nil,
         searchCatalog: @escaping @Sendable (String, (any CloudMusicSession)?) async throws -> [CloudSong] = {
        try await CloudMusicCatalog.search($0, account: $1)
    },
         recommendationsCatalog: @escaping @Sendable (any CloudMusicSession) async throws -> [CloudSong] = {
        try await CloudMusicCatalog.recommendations(account: $0)
    },
         playlistTracksCatalog: @escaping @Sendable (String, Int, Int, any CloudMusicSession) async throws -> (songs: [CloudSong], nextOffset: Int, hasMore: Bool) = {
        try await CloudMusicCatalog.playlistTracks($0, offset: $1, limit: $2, account: $3)
    },
         publicLyricsFetcher: @escaping @Sendable (Int64) async throws -> CloudMusicLyrics = {
        try await CloudMusicWeb.fetchPublicLyrics(for: $0)
    },
         shuffleOrder: @escaping ([Int64]) -> [Int64] = { $0.shuffled() }) {
        self.store = store
        self.searchCatalog = searchCatalog
        self.recommendationsCatalog = recommendationsCatalog
        self.playlistTracksCatalog = playlistTracksCatalog
        self.publicLyricsFetcher = publicLyricsFetcher
        self.shuffleOrder = shuffleOrder
        if let store {
            if let rawMode = try? store.get("music_play_mode"), let parsed = PlayMode(rawValue: rawMode) {
                playMode = parsed
            }
            if let rawQuality = try? store.get("music_audio_quality"), let parsed = CloudMusicQuality(rawValue: rawQuality) {
                audioQuality = parsed
            }
            if let rawLyrics = try? store.get("music_lyrics_enabled") {
                lyricsEnabled = rawLyrics != "0"
            }
            if let rawTranslation = try? store.get("music_lyrics_translation") {
                lyricsTranslationEnabled = rawTranslation != "0"
            }
            if let rawPosition = try? store.get("music_lyrics_position") {
                lyricsPosition = Self.decodeLyricsPosition(rawPosition)
            }
        }
    }

    private var local: [Int64: URL] = [:]
    private var offset = 0
    @ObservationIgnored private var playbackGeneration: UInt64 = 0
    @ObservationIgnored private var playback: Task<Void, Never>?
    @ObservationIgnored private var status: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var player: AVPlayer?
    private var seekTarget: Double?

    var connected: Bool { drive != nil }
    var busy: Bool { request != nil }
    var restoringAccount: Bool { restoring != nil }
    var accountSummary: String? { account?.accountSummary }
    var hasLocalFiles: Bool { !local.isEmpty }
    var hasCustomLyricsPosition: Bool { lyricsPosition != nil }
    var canLoadMore: Bool { connected && (more || offset == 0) }
    var canSkip: Bool { playbackPool.count >= 2 }
    var canToggle: Bool { current != nil || firstPlayable != nil }

    var duration: Double {
        guard ready else { return 0 }
        guard let seconds = player?.currentItem?.duration.seconds, seconds.isFinite else { return 0 }
        return max(0, seconds)
    }

    var position: Double {
        if let seekTarget { return seekTarget }
        guard let seconds = player?.currentTime().seconds, seconds.isFinite else { return 0 }
        return max(0, seconds)
    }

    private var activeList: [CloudSong] {
        current != nil && !queue.isEmpty ? queue : library
    }

    private var playbackPool: [CloudSong] {
        if activeList.count >= 2 { return activeList }
        let fallback = fallbackContinuationList()
        if fallback.count >= 2 { return fallback }
        return activeList
    }

    private var firstPlayable: CloudSong? {
        if let results { return results.first(where: canPlay) ?? library.first }
        if tab == .recommend { return recommended.first(where: canPlay) ?? library.first }
        if tab == .playlists, selectedPlaylist != nil { return playlistTracks.first(where: canPlay) ?? library.first }
        return recommended.first(where: canPlay) ?? playlistTracks.first(where: canPlay) ?? library.first
    }

    func attachLyricsOverlay() {
        guard lyricsOverlay == nil else { return }
        lyricsOverlay = CloudMusicLyricsOverlay(player: self)
        lyricsOverlay?.sync()
    }

    func attachSystemMedia() {
        guard systemMedia == nil else { return }
        systemMedia = CloudMusicSystemMedia(player: self)
        systemMedia?.sync()
    }

    func teardownSystemMedia() {
        systemMedia?.teardown()
        systemMedia = nil
    }

    func setPlayMode(_ mode: PlayMode) {
        guard mode != playMode else { return }
        playMode = mode
        if mode == .shuffle { resetShuffleState(excluding: current?.id) }
        try? store?.set("music_play_mode", mode.rawValue)
    }

    func cyclePlayMode() {
        setPlayMode(playMode.next)
        showNotice("播放模式：\(playMode.title)")
    }

    func setAudioQuality(_ quality: CloudMusicQuality) {
        guard quality != audioQuality else { return }
        audioQuality = quality
        try? store?.set("music_audio_quality", quality.rawValue)
        showNotice("音质已切换为「\(quality.title)」")
        if let current, !isLocalOrDrive(current), account != nil {
            let resumeAt = ready ? position : nil
            let shouldPlay = playing
            startPlaying(current, preserveQueue: true, autoAdvance: false,
                         qualityOverride: quality, resumeAt: resumeAt, startPlayingImmediately: shouldPlay)
        }
    }

    func setLyricsEnabled(_ enabled: Bool) {
        guard enabled != lyricsEnabled else { return }
        lyricsEnabled = enabled
        try? store?.set("music_lyrics_enabled", enabled ? "1" : "0")
        lyricsOverlay?.sync()
    }

    func toggleLyrics() {
        setLyricsEnabled(!lyricsEnabled)
    }

    func setLyricsTranslationEnabled(_ enabled: Bool) {
        guard enabled != lyricsTranslationEnabled else { return }
        lyricsTranslationEnabled = enabled
        try? store?.set("music_lyrics_translation", enabled ? "1" : "0")
        lyricsOverlay?.sync()
    }

    func setLyricsPosition(_ normalized: CGPoint?) {
        let clamped = normalized.map { CGPoint(x: min(1, max(0, $0.x)), y: min(1, max(0, $0.y))) }
        lyricsPosition = clamped
        try? store?.set("music_lyrics_position", Self.encodeLyricsPosition(clamped))
        lyricsOverlay?.sync()
    }

    func resetLyricsPosition() {
        setLyricsPosition(nil)
    }

    static func encodeLyricsPosition(_ point: CGPoint?) -> String {
        guard let point, point.x.isFinite, point.y.isFinite else { return "" }
        let x = min(1, max(0, point.x))
        let y = min(1, max(0, point.y))
        return String(format: "%.4f,%.4f", x, y)
    }

    static func decodeLyricsPosition(_ raw: String) -> CGPoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let x = Double(parts[0]), let y = Double(parts[1]),
              x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }

    func isLocalOrDrive(_ song: CloudSong) -> Bool {
        library.contains { $0.id == song.id }
    }

    func canPlay(_ song: CloudSong) -> Bool {
        isLocalOrDrive(song) || (account != nil && song.id > 0 && !hiddenUnavailableIDs.contains(song.id))
    }

    func restoreAccountIfNeeded() {
        guard account == nil, restoring == nil, let store, SessionActivity.current.active else { return }
        guard let webSession = try? store.musicWebSession() else { return }
        restoring = Task { [weak self] in
            defer { self?.restoring = nil }
            do {
                let web = try await CloudMusicWeb.restore(webSession)
                guard let self, !Task.isCancelled, self.account == nil else {
                    web.shutdown()
                    return
                }
                self.account = web
                if web.currentSession != webSession {
                    try? store.saveMusicWebSession(web.currentSession)
                }
            } catch is CloudMusicWeb.SessionExpired {
                guard !Task.isCancelled else { return }
                try? store.saveMusicWebSession(nil)
            } catch {
                // Keep saved session on transient network failure so offline starts can retry when online.
            }
        }
    }

    func setAccount(_ session: any CloudMusicSession) {
        restoring?.cancel()
        restoring = nil
        account = session
    }

    var writablePlaylists: [CloudPlaylist] {
        playlists.filter { $0.kind == .favorite || $0.kind == .created }
    }

    var addingToPlaylist: Bool { mutation != nil }

    func canAddToPlaylist(_ song: CloudSong) -> Bool {
        account != nil && !isLocalOrDrive(song) && song.id > 0
    }

    func ensurePlaylistsAvailable() {
        guard account != nil, !playlistsLoaded, backgroundPlaylists == nil, !busy else { return }
        let usedAccount = account
        backgroundPlaylists = Task { [weak self] in
            defer { self?.backgroundPlaylists = nil }
            guard let self, let usedAccount else { return }
            do {
                let loaded = try await usedAccount.playlists()
                guard !Task.isCancelled, self.account === usedAccount else { return }
                self.playlists = loaded
                self.playlistsLoaded = true
            } catch is CloudMusicWeb.SessionExpired {
                guard !Task.isCancelled else { return }
                await self.report(CloudMusicWeb.SessionExpired(), account: usedAccount)
            } catch {
                // Silent background prefetch; explicit tab open or retry surfaces errors.
            }
        }
    }

    func addSong(_ song: CloudSong, to playlist: CloudPlaylist) {
        guard let usedAccount = account, song.id > 0 else { return }
        playlistCountScan?.cancel()
        playlistCountScan = nil
        mutation?.cancel()
        noticeTimer?.cancel()
        error = nil
        notice = nil
        mutation = Task { [weak self] in
            defer { self?.mutation = nil }
            guard let self else { return }
            do {
                try await usedAccount.addToPlaylist(playlist, songID: song.id)
                guard !Task.isCancelled, self.account === usedAccount else { return }
                if let index = self.playlists.firstIndex(where: { $0.id == playlist.id }) {
                    let old = self.playlists[index]
                    self.playlists[index] = CloudPlaylist(id: old.id, name: old.name, trackCount: old.trackCount + 1,
                                                          artwork: old.artwork, creator: old.creator, kind: old.kind)
                }
                if let existing = self.playlistPlayableCounts[playlist.id] {
                    self.playlistPlayableCounts[playlist.id] = PlaylistPlayableCount(
                        count: existing.count + 1, complete: existing.complete
                    )
                }
                if self.selectedPlaylist?.id == playlist.id && !self.playlistTracks.contains(where: { $0.id == song.id }) {
                    self.playlistTracks.insert(song, at: 0)
                }
                self.showNotice("已加入「\(playlist.name)」")
            } catch {
                guard !Task.isCancelled else { return }
                await self.report(error, account: usedAccount)
            }
        }
    }

    func scanPlaylistPlayableCountsIfNeeded() {
        guard visible, tab == .playlists, selectedPlaylist == nil, results == nil, signInURL == nil,
              !busy, !addingToPlaylist, playlistCountScan == nil, let usedAccount = account else { return }
        let candidates = playlists.prefix(15).filter { playlistPlayableCounts[$0.id] == nil }
        guard !candidates.isEmpty else { return }
        playlistCountScan = Task { [weak self] in
            defer { self?.playlistCountScan = nil }
            for playlist in candidates {
                guard let self, !Task.isCancelled, self.account === usedAccount,
                      self.visible, self.tab == .playlists, self.selectedPlaylist == nil,
                      self.results == nil, self.signInURL == nil else { return }
                if self.playlistPlayableCounts[playlist.id] != nil { continue }
                if playlist.trackCount == 0 {
                    self.playlistPlayableCounts[playlist.id] = PlaylistPlayableCount(count: 0, complete: true)
                    continue
                }
                do {
                    let page = try await usedAccount.playlistTracks(playlist.id, offset: 0, limit: 100)
                    guard !Task.isCancelled, self.account === usedAccount else { return }
                    var seen = Set<Int64>()
                    let playable = page.matches.filter {
                        $0.playable && $0.id > 0 && !self.hiddenUnavailableIDs.contains($0.id) && seen.insert($0.id).inserted
                    }.count
                    let complete = !page.hasMore || page.rawCount == 0
                    self.playlistPlayableCounts[playlist.id] = PlaylistPlayableCount(count: playable, complete: complete)
                    try await Task.sleep(for: .milliseconds(150))
                } catch is CancellationError {
                    return
                } catch is CloudMusicWeb.SessionExpired {
                    guard !Task.isCancelled else { return }
                    await self.report(CloudMusicWeb.SessionExpired(), account: usedAccount)
                    return
                } catch {
                    // Stop gently on transient network or rate-limit errors.
                    return
                }
            }
        }
    }

    private func showNotice(_ text: String) {
        notice = text
        noticeTimer?.cancel()
        noticeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            if self?.notice == text { self?.notice = nil }
        }
    }

    @discardableResult
    func disconnectAccount(clearSavedSession: Bool = true) -> Bool {
        if clearSavedSession {
            do { try store?.saveMusicWebSession(nil) }
            catch { return false }
        }
        restoring?.cancel()
        restoring = nil
        mutation?.cancel()
        mutation = nil
        backgroundPlaylists?.cancel()
        backgroundPlaylists = nil
        playlistCountScan?.cancel()
        playlistCountScan = nil
        noticeTimer?.cancel()
        noticeTimer = nil
        notice = nil
        account = nil
        return true
    }

    private func accountExpired(_ session: (any CloudMusicSession)?) {
        if let session, account === session, !disconnectAccount() {
            // An expired session must be dropped from memory even if SQLite is unavailable.
            disconnectAccount(clearSavedSession: false)
        }
        error = "网易云音乐登录已失效，请在设置中重新扫码登录。"
    }

    func cancelRequest() {
        request?.cancel()
        request = nil
        playlistCountScan?.cancel()
        playlistCountScan = nil
        signInURL = nil
        scanned = false
    }

    func selectTab(_ next: BrowseTab) {
        userChoseTab = true
        if next == .playlists && tab == .playlists && selectedPlaylist != nil {
            closePlaylist()
            if !playlistsLoaded { loadPlaylists() }
            return
        }
        guard next != tab else { loadCurrentTabIfNeeded(); return }
        cancelRequest()
        error = nil
        tab = next
        loadCurrentTabIfNeeded()
    }

    func loadCurrentTabIfNeeded() {
        guard results == nil && signInURL == nil else { return }
        if account == nil && restoring == nil { restoreAccountIfNeeded() }
        switch tab {
        case .recommend:
            if !recommendedLoaded && (account != nil || restoring != nil) { loadRecommendations() }
        case .playlists:
            if selectedPlaylist == nil && (account != nil || restoring != nil) {
                if !playlistsLoaded { loadPlaylists() }
                else { scanPlaylistPlayableCountsIfNeeded() }
            }
        case .library:
            break
        }
    }

    func loadRecommendations(force: Bool = false) {
        if !force && recommendedLoaded && !recommended.isEmpty { return }
        if force { account?.clearCache() }
        if account == nil && restoring == nil { restoreAccountIfNeeded() }
        let catalog = recommendationsCatalog
        cancelRequest()
        error = nil
        request = Task {
            var usedAccount = self.account
            do {
                try Task.checkCancellation()
                if usedAccount == nil, let restoring = self.restoring {
                    await restoring.value
                    try Task.checkCancellation()
                    usedAccount = self.account
                }
                guard let activeAccount = usedAccount else { return }
                let songs = try await catalog(activeAccount)
                try Task.checkCancellation()
                var seen = Set<Int64>()
                self.recommended = songs.filter { self.canPlay($0) && seen.insert($0.id).inserted }
                self.recommendedLoaded = true
            } catch {
                guard !Task.isCancelled else { return }
                await report(error, account: usedAccount)
            }
            if !Task.isCancelled {
                cancelRequest()
                self.ensurePlaylistsAvailable()
            }
        }
    }

    func loadPlaylists(force: Bool = false) {
        if !force && playlistsLoaded && !playlists.isEmpty {
            scanPlaylistPlayableCountsIfNeeded()
            return
        }
        if account == nil && restoring == nil { restoreAccountIfNeeded() }
        backgroundPlaylists?.cancel()
        backgroundPlaylists = nil
        if force {
            account?.clearCache()
            playlistPlayableCounts.removeAll()
        }
        cancelRequest()
        error = nil
        request = Task {
            var usedAccount = self.account
            do {
                try Task.checkCancellation()
                if usedAccount == nil, let restoring = self.restoring {
                    await restoring.value
                    try Task.checkCancellation()
                    usedAccount = self.account
                }
                guard let activeAccount = usedAccount else { return }
                let loaded = try await activeAccount.playlists()
                try Task.checkCancellation()
                self.playlists = loaded
                self.playlistsLoaded = true
            } catch {
                guard !Task.isCancelled else { return }
                await report(error, account: usedAccount)
            }
            if !Task.isCancelled {
                cancelRequest()
                self.scanPlaylistPlayableCountsIfNeeded()
            }
        }
    }

    func openPlaylist(_ playlist: CloudPlaylist) {
        userChoseTab = true
        tab = .playlists
        results = nil
        query = ""
        selectedPlaylist = playlist
        playlistTracks = []
        playlistOffset = 0
        playlistHasMore = false
        loadMorePlaylistTracks(reset: true)
    }

    func closePlaylist() {
        cancelRequest()
        selectedPlaylist = nil
        playlistTracks = []
        playlistOffset = 0
        playlistHasMore = false
        error = nil
        if !playlistsLoaded && account != nil { loadPlaylists() }
        else { scanPlaylistPlayableCountsIfNeeded() }
    }

    func loadMorePlaylistTracks(reset: Bool = false) {
        guard let playlist = selectedPlaylist else { return }
        if !reset && (!playlistHasMore || busy) { return }
        if reset { account?.clearCache() }
        let startOffset = reset ? 0 : playlistOffset
        let fetch = playlistTracksCatalog
        cancelRequest()
        error = nil
        request = Task {
            var usedAccount = self.account
            do {
                try Task.checkCancellation()
                if usedAccount == nil, let restoring = self.restoring {
                    await restoring.value
                    try Task.checkCancellation()
                    usedAccount = self.account
                }
                guard let activeAccount = usedAccount else { return }
                let page = try await fetch(playlist.id, startOffset, 50, activeAccount)
                try Task.checkCancellation()
                guard self.selectedPlaylist?.id == playlist.id else { return }
                if reset { self.playlistTracks = [] }
                var seen = Set(self.playlistTracks.map(\.id))
                let appended = page.songs.filter { self.canPlay($0) && seen.insert($0.id).inserted }
                let hadTracks = Set(self.playlistTracks.map(\.id))
                self.playlistTracks.append(contentsOf: appended)
                self.playlistOffset = page.nextOffset
                self.playlistHasMore = page.hasMore
                let existing = self.playlistPlayableCounts[playlist.id]
                if !self.playlistHasMore || existing == nil || self.playlistTracks.count > (existing?.count ?? 0) {
                    self.playlistPlayableCounts[playlist.id] = PlaylistPlayableCount(
                        count: self.playlistTracks.count,
                        complete: !self.playlistHasMore
                    )
                }
                if !reset && !appended.isEmpty, let current = self.current, hadTracks.contains(current.id) {
                    let queuedIDs = Set(self.queue.map(\.id))
                    let added = appended.filter { !queuedIDs.contains($0.id) }
                    self.queue.append(contentsOf: added)
                    if self.playMode == .shuffle && !added.isEmpty {
                        self.shuffleRemaining.append(contentsOf: self.shuffleOrder(added.map(\.id)))
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await report(error, account: usedAccount)
            }
            if !Task.isCancelled { cancelRequest() }
        }
    }

    func showLibrary() {
        cancelRequest()
        query = ""
        results = nil
        error = nil
        scanPlaylistPlayableCountsIfNeeded()
    }

    private func perform(account usedAccount: (any CloudMusicSession)? = nil,
                         _ work: @escaping @MainActor () async throws -> Void) {
        cancelRequest()
        error = nil
        request = Task {
            do {
                try Task.checkCancellation()
                try await work()
            } catch {
                guard !Task.isCancelled else { return }
                await report(error, account: usedAccount)
            }
            if !Task.isCancelled { cancelRequest() }
        }
    }

    private func report(_ failure: Error, account usedAccount: (any CloudMusicSession)? = nil) async {
        if failure is CloudMusicWeb.SessionExpired {
            accountExpired(usedAccount)
            return
        }
        let connection = drive
        let expired = await connection?.authorized == false
        guard !Task.isCancelled else { return }
        if expired, drive === connection { disconnect() }
        error = (failure as? LumenError)?.message ?? "无法访问网易云音乐，请稍后重试。"
    }

    func search() {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { showLibrary(); return }
        results = library.filter { song in
            [song.title, song.artist, song.album].contains { $0.localizedStandardContains(keyword) }
        }
        if account == nil && restoring == nil { restoreAccountIfNeeded() }
        let searchCatalog = self.searchCatalog
        cancelRequest()
        error = nil
        request = Task {
            var usedAccount = self.account
            do {
                try Task.checkCancellation()
                if usedAccount == nil, let restoring = self.restoring {
                    await restoring.value
                    try Task.checkCancellation()
                    usedAccount = self.account
                }
                let songs = try await searchCatalog(keyword, usedAccount)
                try Task.checkCancellation()
                let known = Set((self.results ?? []).map(\.id))
                self.results?.append(contentsOf: songs.filter { self.canPlay($0) && !known.contains($0.id) })
            } catch {
                guard !Task.isCancelled else { return }
                await report(error, account: usedAccount)
            }
            if !Task.isCancelled {
                cancelRequest()
                self.ensurePlaylistsAvailable()
            }
        }
    }

    func connect() {
        guard !connected else { return }
        userChoseTab = true
        tab = .library
        showLibrary()
        perform {
            let drive = CloudMusicDrive()
            let url = try await drive.signInCode()
            try Task.checkCancellation()
            self.signInURL = url
            let deadline = ContinuousClock.now + .seconds(120)
            while .now < deadline {
                try await Task.sleep(for: .seconds(2))
                let state = try await drive.poll()
                try Task.checkCancellation()
                switch state {
                case .waiting: continue
                case .scanned: self.scanned = true
                case .authorized:
                    self.signInURL = nil
                    self.drive = drive
                    try await self.loadFiles(drive)
                    return
                }
            }
            throw LumenError("二维码已过期，请重新扫码。")
        }
    }

    func loadMore() {
        guard let drive, !busy else { return }
        perform { try await self.loadFiles(drive) }
    }

    private func loadFiles(_ drive: CloudMusicDrive) async throws {
        let page = try await drive.files(offset: offset)
        try Task.checkCancellation()
        var seen = Set(library.map(\.id))
        library += page.songs.filter { seen.insert($0.id).inserted }
        offset = page.next
        more = page.more
    }

    func disconnect() {
        showLibrary()
        if let current, isLocalOrDrive(current), local[current.id] == nil { stop() }
        drive = nil
        library.removeAll { $0.id > 0 }
        queue.removeAll { !canPlay($0) }
        resetShuffleState(excluding: current?.id)
        more = false
        offset = 0
    }

    func chooseFiles(in panel: SearchPanel) {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.audio]
        picker.allowsMultipleSelection = true
        picker.prompt = "添加到我的音乐"
        choosingFiles = true
        picker.beginSheetModal(for: panel) { [weak self] response in
            guard let self else { return }
            choosingFiles = false
            if response == .OK, SessionActivity.current.active { addFiles(picker.urls) }
        }
    }

    func addFiles(_ urls: [URL]) {
        userChoseTab = true
        tab = .library
        showLibrary()
        var existing = Set(local.values)
        for url in urls where url.isFileURL && existing.insert(url).inserted {
            // Only cloud and online tracks have positive IDs. Local paths never leave this process.
            let id = -Int64(local.count + 1)
            local[id] = url
            library.append(CloudSong(id: id, title: url.deletingPathExtension().lastPathComponent,
                                     artist: "本地文件", album: "", duration: 0, artwork: nil))
        }
    }

    func clearLocalFiles() {
        if let current, local[current.id] != nil { stop() }
        local.removeAll()
        library.removeAll { $0.id < 0 }
        queue.removeAll { !canPlay($0) }
        resetShuffleState(excluding: current?.id)
    }

    func pause() {
        guard current != nil, playing else { return }
        player?.pause()
        playing = false
        lyricsOverlay?.sync()
        systemMedia?.sync()
    }

    func resume() {
        guard let current else {
            if let first = firstPlayable { play(first) }
            return
        }
        guard !playing else { return }
        if ready {
            player?.play()
            playing = true
            lyricsOverlay?.sync()
            systemMedia?.sync()
        } else {
            play(current, preserveQueue: true)
        }
    }

    func toggle() {
        guard current != nil else {
            if let first = firstPlayable { play(first) }
            return
        }
        if playing { pause() } else { resume() }
    }

    func skip(_ delta: Int) {
        consecutiveAutoSkips = 0
        guard delta != 0 else { return }
        if delta > 0 {
            advanceTrack(automatic: false)
        } else {
            previousTrack()
        }
    }

    func seek(_ seconds: Double) {
        guard ready, seconds.isFinite, let player else { return }
        let target = min(duration, max(0, seconds))
        seekTarget = target
        updateCurrentLyric(at: target)
        systemMedia?.sync()
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in
                if self?.player === player, self?.seekTarget == target {
                    self?.seekTarget = nil
                    self?.systemMedia?.sync()
                }
            }
        }
    }

    func play(_ song: CloudSong, preserveQueue: Bool = false) {
        consecutiveAutoSkips = 0
        startPlaying(song, preserveQueue: preserveQueue, autoAdvance: false)
    }

    private func startPlaying(_ song: CloudSong, preserveQueue: Bool, autoAdvance: Bool,
                              qualityOverride: CloudMusicQuality? = nil,
                              resumeAt: Double? = nil,
                              startPlayingImmediately: Bool = true,
                              isDowngradeRetry: Bool = false) {
        guard canPlay(song) else { return }
        let target: CloudSong
        if preserveQueue {
            target = library.first(where: { $0.id == song.id }) ?? song
            if queue.isEmpty { queue = [target] }
        } else {
            if let results, results.contains(where: { $0.id == song.id }) {
                queue = results.filter(canPlay)
                target = library.first(where: { $0.id == song.id }) ?? song
            } else if selectedPlaylist != nil, playlistTracks.contains(where: { $0.id == song.id }) {
                queue = playlistTracks.filter(canPlay)
                target = song
            } else if tab == .recommend, recommended.contains(where: { $0.id == song.id }) {
                queue = recommended.filter(canPlay)
                target = song
            } else if let file = library.first(where: { $0.id == song.id }) {
                queue = library
                target = file
            } else {
                queue = [song]
                target = song
            }
            resetShuffleState(excluding: target.id)
        }

        // Prefetch the next page of an open playlist as playback nears the end of loaded tracks.
        if selectedPlaylist != nil, playlistHasMore, !busy,
           let idx = playlistTracks.firstIndex(where: { $0.id == target.id }),
           idx + 2 >= playlistTracks.count {
            loadMorePlaylistTracks()
        }

        if isLocalOrDrive(target) {
            stop()
            let generation = playbackGeneration
            current = target
            playing = startPlayingImmediately
            error = nil
            lyricsOverlay?.sync()
            systemMedia?.sync()
            if target.id > 0 { loadLyrics(for: target, generation: generation) }
            playback = Task { [self] in
                do {
                    let url: URL
                    if let path = local[target.id] { url = path }
                    else if let drive { url = try await drive.fileURL(for: target.id) }
                    else { throw LumenError("请先连接网易云音乐云盘。") }
                    try Task.checkCancellation()
                    prepare(AVPlayerItem(url: url))
                    try await Task.sleep(for: .seconds(20))
                    if !ready { failed() }
                } catch {
                    guard !Task.isCancelled else { return }
                    await report(error)
                    if !Task.isCancelled { stop() }
                }
            }
            return
        }

        guard let account else { return }
        let requestedQuality = qualityOverride ?? audioQuality
        let preservedLyrics = current?.id == target.id ? lyrics : nil
        stop()
        let generation = playbackGeneration
        current = target
        playing = startPlayingImmediately
        error = nil
        playbackNote = nil
        playingQualityLabel = nil
        activeStreamQuality = requestedQuality
        downgradedStreamForTrack = isDowngradeRetry
        pendingResumePosition = resumeAt
        if let preservedLyrics, !preservedLyrics.isEmpty {
            lyrics = preservedLyrics
            updateCurrentLyric(at: resumeAt ?? 0)
        } else {
            loadLyrics(for: target, generation: generation)
        }
        lyricsOverlay?.sync()
        systemMedia?.sync()
        playback = Task { [self] in
            do {
                let stream = try await account.streamURL(for: target, quality: requestedQuality)
                try Task.checkCancellation()
                guard self.playbackGeneration == generation else { return }
                self.playbackNote = stream.note
                self.playingQualityLabel = stream.qualityLabel
                self.prepare(AVPlayerItem(url: stream.url))
                try await Task.sleep(for: .seconds(20))
                if self.playbackGeneration == generation && !self.ready {
                    self.failed()
                }
            } catch is CancellationError {
                return
            } catch is CloudMusicWeb.SessionExpired {
                guard self.playbackGeneration == generation else { return }
                self.stop()
                self.accountExpired(account)
            } catch let unavailable as CloudMusicUnavailableError {
                guard self.playbackGeneration == generation else { return }
                let failedIndex = self.queue.firstIndex { $0.id == target.id }
                self.stop()
                self.hideUnavailableSong(target)
                if autoAdvance, let failedIndex, !self.queue.isEmpty, self.consecutiveAutoSkips < 5 {
                    self.consecutiveAutoSkips += 1
                    self.advanceTrack(automatic: true, replacing: failedIndex)
                    return
                }
                self.error = unavailable.message
            } catch {
                guard !Task.isCancelled, self.playbackGeneration == generation else { return }
                self.stop()
                self.error = (error as? LumenError)?.message ?? "无法播放此歌曲，请稍后重试。"
            }
        }
    }

    private func loadLyrics(for song: CloudSong, generation: UInt64) {
        lyricsTask?.cancel()
        lyrics = .empty
        currentLyric = nil
        guard song.id > 0 else { return }
        let usedAccount = account
        let fallbackFetcher = publicLyricsFetcher
        lyricsTask = Task { [weak self] in
            do {
                let fetched: CloudMusicLyrics
                if let usedAccount {
                    fetched = try await usedAccount.lyrics(for: song.id)
                } else {
                    fetched = try await fallbackFetcher(song.id)
                }
                try Task.checkCancellation()
                guard let self, self.playbackGeneration == generation, self.current?.id == song.id else { return }
                self.lyrics = fetched
                self.updateCurrentLyric(at: self.position)
                self.lyricsOverlay?.sync()
            } catch {
                // Keep subtitle showing track title/artist when lyrics are unavailable or offline.
            }
        }
    }

    private func updateCurrentLyric(at time: Double) {
        let next = lyrics.activeLine(at: time)
        guard next != currentLyric else { return }
        currentLyric = next
        lyricsOverlay?.sync()
    }

    private func fallbackContinuationList() -> [CloudSong] {
        if selectedPlaylist != nil {
            let tracks = playlistTracks.filter(canPlay)
            if !tracks.isEmpty { return tracks }
        }
        let rec = recommended.filter(canPlay)
        if !rec.isEmpty { return rec }
        let tracks = playlistTracks.filter(canPlay)
        if !tracks.isEmpty { return tracks }
        return library.filter(canPlay)
    }

    private func ensureContinuousQueue() -> [CloudSong] {
        var list = activeList.filter(canPlay)
        if list.count < 2 {
            let extra = fallbackContinuationList()
            if !extra.isEmpty {
                var seen = Set(list.map(\.id))
                let appended = extra.filter { seen.insert($0.id).inserted }
                if !appended.isEmpty {
                    list.append(contentsOf: appended)
                    queue = list
                    if playMode == .shuffle {
                        shuffleRemaining.append(contentsOf: shuffleOrder(appended.map(\.id)))
                    }
                }
            }
        }
        return list
    }

    private func resetShuffleState(excluding currentID: Int64? = nil) {
        shuffleHistory.removeAll()
        let ids = activeList.map(\.id).filter { $0 != currentID }
        shuffleRemaining = shuffleOrder(ids)
    }

    private func advanceTrack(automatic: Bool, replacing failedIndex: Int? = nil) {
        let list = failedIndex == nil ? ensureContinuousQueue() : queue
        guard !list.isEmpty else { return }
        let currentID = current?.id

        if playMode == .repeatOne, automatic, let current {
            if ready {
                seek(0)
                player?.play()
                playing = true
                lyricsOverlay?.sync()
                systemMedia?.sync()
            } else {
                startPlaying(current, preserveQueue: true, autoAdvance: true)
            }
            return
        }

        if list.count == 1 && failedIndex == nil {
            if automatic {
                playing = false
                seek(0)
                lyricsOverlay?.sync()
                systemMedia?.sync()
            } else {
                startPlaying(list[0], preserveQueue: true, autoAdvance: false)
            }
            return
        }

        if playMode == .shuffle {
            let byID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
            shuffleRemaining.removeAll { byID[$0] == nil || $0 == currentID }
            if shuffleRemaining.isEmpty {
                shuffleRemaining = shuffleOrder(list.map(\.id).filter { $0 != currentID })
            }
            guard let nextID = shuffleRemaining.first, let nextSong = byID[nextID] else { return }
            shuffleRemaining.removeFirst()
            if let currentID {
                shuffleHistory.append(currentID)
                if shuffleHistory.count > 100 { shuffleHistory.removeFirst(shuffleHistory.count - 100) }
            }
            startPlaying(nextSong, preserveQueue: true, autoAdvance: automatic)
            return
        }

        // Sequential continuous playback (wraps smoothly across the queue).
        let index = currentID.flatMap { id in list.firstIndex(where: { $0.id == id }) } ?? -1
        let nextIndex = (failedIndex ?? (index + 1)) % list.count
        startPlaying(list[nextIndex], preserveQueue: true, autoAdvance: automatic)
    }

    private func previousTrack() {
        let list = ensureContinuousQueue()
        guard !list.isEmpty else { return }
        let currentID = current?.id

        if playMode == .shuffle {
            let byID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
            while let prevID = shuffleHistory.popLast() {
                if prevID != currentID, let song = byID[prevID] {
                    if let currentID {
                        shuffleRemaining.removeAll { $0 == currentID }
                        shuffleRemaining.insert(currentID, at: 0)
                    }
                    startPlaying(song, preserveQueue: true, autoAdvance: false)
                    return
                }
            }
        }

        let index = currentID.flatMap { id in list.firstIndex(where: { $0.id == id }) } ?? 0
        let prevIndex = (index - 1 + list.count) % list.count
        startPlaying(list[prevIndex], preserveQueue: true, autoAdvance: false)
    }

    private func hideUnavailableSong(_ failedSong: CloudSong) {
        guard !isLocalOrDrive(failedSong) else { return }
        let wasInSelectedPlaylist = playlistTracks.contains { $0.id == failedSong.id }
        hiddenUnavailableIDs.insert(failedSong.id)
        results?.removeAll { $0.id == failedSong.id }
        recommended.removeAll { $0.id == failedSong.id }
        playlistTracks.removeAll { $0.id == failedSong.id }
        queue.removeAll { $0.id == failedSong.id }
        shuffleRemaining.removeAll { $0 == failedSong.id }
        shuffleHistory.removeAll { $0 == failedSong.id }
        if wasInSelectedPlaylist, let playlist = selectedPlaylist {
            if !playlistHasMore {
                playlistPlayableCounts[playlist.id] = PlaylistPlayableCount(count: playlistTracks.count, complete: true)
            } else if let existing = playlistPlayableCounts[playlist.id] {
                playlistPlayableCounts[playlist.id] = PlaylistPlayableCount(
                    count: max(playlistTracks.count, existing.count - 1),
                    complete: false
                )
            }
        }
    }

    private func prepare(_ item: AVPlayerItem) {
        let avPlayer = AVPlayer(playerItem: item)
        player = avPlayer
        let end = AVPlayerItem.didPlayToEndTimeNotification
        observers = [end, AVPlayerItem.failedToPlayToEndTimeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.player?.currentItem === item else { return }
                    if name == end { self.ended() } else { self.failed() }
                }
            }
        }
        status = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, item === self.player?.currentItem else { return }
                if item.status == .failed { self.failed() }
                if item.status == .readyToPlay {
                    self.playback?.cancel()
                    self.ready = true
                    self.consecutiveAutoSkips = 0
                    if let resume = self.pendingResumePosition {
                        self.pendingResumePosition = nil
                        if resume > 0 && resume < self.duration { self.seek(resume) }
                    }
                    self.updateCurrentLyric(at: self.position)
                    if self.playing { self.player?.play() }
                    self.lyricsOverlay?.sync()
                    self.systemMedia?.sync()
                }
            }
        }
        timeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.15, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.player === avPlayer, self.playing, self.seekTarget == nil else { return }
                let seconds = time.seconds
                if seconds.isFinite && seconds >= 0 { self.updateCurrentLyric(at: seconds) }
            }
        }
    }

    private func ended() {
        guard playing else {
            seek(0)
            return
        }
        advanceTrack(automatic: true)
    }

    private func failed() {
        if let current, !isLocalOrDrive(current), !ready, !downgradedStreamForTrack,
           activeStreamQuality?.prefersLossless == true {
            let resume = pendingResumePosition
            let shouldPlay = playing
            startPlaying(current, preserveQueue: true, autoAdvance: false,
                         qualityOverride: .exhigh, resumeAt: resume,
                         startPlayingImmediately: shouldPlay, isDowngradeRetry: true)
            return
        }
        let wasLocalOrDrive = current.map(isLocalOrDrive) ?? true
        stop()
        error = wasLocalOrDrive ? "无法播放此文件，请检查文件格式或云盘授权。" : "无法播放此歌曲，请检查网络后重试。"
    }

    private func stop() {
        playbackGeneration &+= 1
        playback?.cancel()
        playback = nil
        lyricsTask?.cancel()
        lyricsTask = nil
        status = nil
        if let timeObserver {
            player?.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        player?.pause()
        player = nil
        seekTarget = nil
        playbackNote = nil
        playingQualityLabel = nil
        activeStreamQuality = nil
        downgradedStreamForTrack = false
        pendingResumePosition = nil
        lyrics = .empty
        currentLyric = nil
        current = nil
        playing = false
        ready = false
        lyricsOverlay?.sync()
        systemMedia?.sync()
    }

    func suspend() {
        cancelRequest()
        restoring?.cancel()
        restoring = nil
        mutation?.cancel()
        mutation = nil
        backgroundPlaylists?.cancel()
        backgroundPlaylists = nil
        noticeTimer?.cancel()
        noticeTimer = nil
        if !ready { stop() }
        else if playing { toggle() }
        lyricsOverlay?.hide()
    }
}
