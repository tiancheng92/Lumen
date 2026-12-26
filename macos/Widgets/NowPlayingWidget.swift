import SwiftUI
import CoreAudio
import Carbon.HIToolbox

private enum Player: String, CaseIterable, Sendable {
    case music = "com.apple.Music"
    case spotify = "com.spotify.client"
    case chrome = "com.google.Chrome"

    var name: String {
        switch self {
        case .music: "音乐"
        case .spotify: "Spotify"
        case .chrome: "Google Chrome"
        }
    }

    // Core Audio reports an output stream, not its title or playback state.
    // Chromium's audio service may be a helper rather than the main app.
    static func outputs() -> Set<Player> {
        guard #available(macOS 14.2, *) else { return [] }
        func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var list = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &objects) == noErr else { return [] }
        var result = Set<Player>()
        for object in objects {
            var output = address(kAudioProcessPropertyIsRunningOutput)
            var active: UInt32 = 0
            size = UInt32(MemoryLayout.size(ofValue: active))
            guard AudioObjectGetPropertyData(object, &output, 0, nil, &size, &active) == noErr, active != 0 else { continue }
            var bundle = address(kAudioProcessPropertyBundleID)
            var identifier: Unmanaged<CFString>?
            size = UInt32(MemoryLayout.size(ofValue: identifier))
            guard AudioObjectGetPropertyData(object, &bundle, 0, nil, &size, &identifier) == noErr,
                  let value = identifier?.takeRetainedValue() as String? else { continue }
            if let player = allCases.first(where: { value == $0.rawValue || value.hasPrefix($0.rawValue + ".") }) {
                result.insert(player)
            }
        }
        return result
    }
}

private struct MediaSource: Sendable {
    let player: Player
    let pid: pid_t
    var events: ApplicationEvents { ApplicationEvents(pid: pid) }

    // Ask only the active tab of the front normal window for playing media.
    // Never fall back to the page title, location, history or enumerating tabs.
    private func chromeTitle() throws -> String? {
        let window = try events.frontWindow()
        guard window.descriptorType == typeObjectSpecifier,
              try events.get(events.property("mode", of: window)).stringValue == "normal" else { return nil }
        let tab = try events.get(events.property("acTa", of: window))
        guard tab.descriptorType == typeObjectSpecifier else { return nil }
        let script = """
        (() => {
          const player = [...document.querySelectorAll("video,audio")].find(e => !e.paused && !e.ended && !e.muted && e.volume > 0);
          return player ? (navigator.mediaSession?.metadata?.title || player.title || "").slice(0, 200) : "";
        })()
        """
        return try events.send("CrSu", "ExJa", object: tab, script: script).stringValue
    }

    func playPause() throws {
        guard player != .chrome, NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == player.rawValue else {
            throw CocoaError(.fileNoSuchFile)
        }
        _ = try events.send(player == .music ? "hook" : "spfy", "PlPs")
    }

    func read(output: Bool) -> Playback? {
        let access = events.permission(prompt: false)
        let granted = access == noErr
        if player == .chrome {
            guard output else { return nil }
            let title = granted ? (try? chromeTitle()) ?? "" : ""
            return Playback(source: self, title: title.isEmpty ? "网页音频" : title, access: access)
        }
        if granted, let state = try? events.get(events.property("pPlS")).enumCodeValue,
           state == events.code("kPSP") || state == events.code("kPSp") {
            let title = try? events.get(events.property("pnam", of: events.property("pTrk"))).stringValue
            let playing = state == events.code("kPSP")
            return Playback(source: self, title: title ?? (playing ? "正在播放" : "已暂停"), playing: playing)
        }
        guard output || !granted else { return nil }
        return Playback(source: self, title: output ? "正在输出音频" : "未获取播放信息", access: access)
    }
}

private struct Playback: Sendable {
    var source: MediaSource?
    var title = "暂无可识别的媒体"
    var playing: Bool?
    var access: OSStatus = noErr

    static func current() -> Playback {
        let outputs = Player.outputs()
        let players = Player.allCases.filter { $0 != .chrome || outputs.contains(.chrome) }
        var fallback: Playback?
        for player in players.sorted(by: { outputs.contains($0) && !outputs.contains($1) }) {
            guard !Task.isCancelled, let app = NSRunningApplication.runningApplications(withBundleIdentifier: player.rawValue).first,
                  let item = MediaSource(player: player, pid: app.processIdentifier).read(output: outputs.contains(player)) else { continue }
            if outputs.contains(player) || item.playing == true { return item }
            if fallback == nil || item.playing == false { fallback = item }
        }
        return fallback ?? Playback()
    }
}

struct NowPlayingWidget: View {
    let preview: Bool
    @Environment(CloudMusicPlayer.self) private var music: CloudMusicPlayer?
    @State private var session: NowPlayingSession?
    @State private var current = Playback()
    @State private var needPermission = false
    @State private var busy = false
    @State private var refresh = 0
    @State private var issue: String?

    static func requestAccessIfNeeded() async {
        guard await NowPlayingSession.current() == nil, !Task.isCancelled else { return }
        let check = Task.detached {
            let item = Playback.current()
            if item.access == errAEEventWouldRequireUserConsent, let source = item.source,
               !Task.isCancelled, SessionActivity.current.active,
               source.events.permission(prompt: true) == noErr, source.player != .chrome { return false }
            return item.playing == nil
        }
        let needsMediaKey = await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
        if needsMediaKey, !Task.isCancelled, SessionActivity.current.active, !CGPreflightPostEventAccess() {
            CGRequestPostEventAccess()
        }
    }

    var body: some View {
        ZStack {
            if preview {
                MediaCard(name: "示例 · 音乐", title: "夜间电台", playing: false,
                          icon: NSWorkspace.shared.icon(forFile: "/System/Applications/Music.app"))
            } else if let music, let song = music.current, music.playing || session?.playing != true && music.ready {
                Button(action: music.toggle) {
                    MediaCard(name: "网易云音乐", title: song.title, playing: music.playing, icon: NSApp.applicationIconImage)
                }
                .accessibilityLabel("\(music.playing ? "暂停" : "播放")，网易云音乐，\(song.title)")
                .help(song.title)
            } else if let session {
                let app = NSRunningApplication.runningApplications(withBundleIdentifier: session.appID).first
                let name = app?.localizedName ?? Player(rawValue: session.appID)?.name ?? "正在播放"
                Button {
                    busy = true
                    Task {
                        let success = await session.toggle()
                        busy = false
                        if !success { issue = "播放控制失败" }
                    }
                } label: {
                    MediaCard(name: name, title: issue ?? session.title, playing: session.playing,
                              artwork: session.artwork, icon: app?.icon, warning: issue != nil)
                }
                .disabled(busy)
                .accessibilityLabel("\(session.playing ? "暂停" : "播放")，\(name)，\(session.title)")
                .help(session.title)
            } else {
                fallback
            }
        }
        .buttonStyle(.plain).focusable(false)
        .searchTask(id: preview) {
            guard !preview else { return }
            await NowPlayingSession.observe { value in
                guard !Task.isCancelled else { return }
                session = value
            }
            session = nil
        }
        .task(id: issue) {
            guard issue != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            issue = nil
        }
    }

    @ViewBuilder private var fallback: some View {
        let item = current
        let authorize = item.access == errAEEventWouldRequireUserConsent
        let denied = item.access == errAEEventNotPermitted
        let label = needPermission ? "授权系统媒体键" : item.playing == nil ? "系统播放或暂停" : item.playing == true ? "暂停" : "播放"
        let title = denied ? "自动化设置 ↗" : authorize ? "点按授权" : item.title
        let tone: MediaInfo.Tone = issue != nil ? .warning : (denied || authorize) ? .actionable : .normal
        let info = MediaInfo(name: item.source?.player.name ?? "正在播放", title: issue ?? title, tone: tone)
        HStack(spacing: 0) {
            Button { control(item) } label: {
                MediaGlyph(playing: item.playing, locked: needPermission)
            }.disabled(busy).help(label).accessibilityLabel(label)
            if authorize, let source = item.source {
                Button { authorizeSource(source) } label: { info }
                    .disabled(busy).help("授权读取当前媒体标题")
            } else if denied {
                Button {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation")!)
                } label: { info }.help("打开自动化权限设置")
            } else {
                info.help(item.title)
            }
            MediaCover(icon: item.source.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.icon })
        }
        .searchTask(id: refresh) {
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            while !Task.isCancelled {
                let task = Task.detached(priority: .utility) {
                    let item = Playback.current()
                    return (item, item.playing == nil && !CGPreflightPostEventAccess())
                }
                let next = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                guard !Task.isCancelled else { return }
                (current, needPermission) = next
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func authorizeSource(_ source: MediaSource) {
        busy = true
        Task {
            let access = await Task.detached { source.events.permission(prompt: true) }.value
            if access != noErr { issue = "未获自动化授权" }
            busy = false
            refresh += 1
        }
    }

    private func control(_ item: Playback) {
        if item.playing != nil, let source = item.source {
            busy = true
            Task {
                if await Task.detached(operation: { try? source.playPause() }).value == nil { issue = "播放控制失败" }
                busy = false
                refresh += 1
            }
            return
        }
        guard CGPreflightPostEventAccess() else {
            if !CGRequestPostEventAccess() { issue = "请授权辅助功能" }
            return
        }
        // System media key controls the current macOS session, which may differ from the audio output.
        for state in [0xA00, 0xB00] {
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                           modifierFlags: .init(rawValue: UInt(state)), timestamp: 0,
                                           windowNumber: 0, context: nil, subtype: 8, data1: (16 << 16) | state, data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
        refresh += 1
    }
}

struct MediaCard: View {
    let name: String
    let title: String
    let playing: Bool
    var artwork: CGImage?
    let icon: NSImage?
    var warning = false

    var body: some View {
        HStack(spacing: 0) {
            MediaGlyph(playing: playing)
            MediaInfo(name: name, title: title, tone: warning ? .warning : .normal)
            MediaCover(artwork: artwork, icon: icon)
        }.contentShape(Rectangle())
    }
}

private struct MediaGlyph: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let playing: Bool?
    var locked = false

    var body: some View {
        let symbol = playing == nil ? "playpause.fill" : playing == true ? "pause.fill" : "play.fill"
        Image(systemName: symbol)
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            .font(.system(size: 10, weight: .bold))
            .offset(x: playing == false ? 0.7 : 0)
            .foregroundStyle(scheme == .dark ? Color.black.opacity(0.9) : Color.white)
            .frame(width: 22, height: 22)
            .background(scheme == .dark ? Color.white : Color.black, in: Circle())
            .overlay(alignment: .bottomTrailing) {
                if locked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(LumenStyle.amber)
                        .padding(2.5)
                        .background(LumenStyle.surface, in: Circle())
                        .overlay(Circle().strokeBorder(LumenStyle.amber.opacity(0.45), lineWidth: 0.6))
                        .offset(x: 4, y: 4)
                }
            }
            .frame(width: 44).frame(maxHeight: .infinity).contentShape(Rectangle())
    }
}

private struct MediaInfo: View {
    enum Tone { case normal, actionable, warning }
    let name: String
    let title: String
    var tone: Tone = .normal

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                if tone == .warning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(LumenStyle.amber)
                }
                Text(verbatim: title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(titleColor)
                    .lineLimit(2)
            }
            Text(verbatim: name)
                .font(.system(size: 11))
                .foregroundStyle(LumenStyle.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var titleColor: Color {
        switch tone {
        case .normal: LumenStyle.ink
        case .actionable: LumenStyle.accent
        case .warning: LumenStyle.amber
        }
    }
}

private struct MediaCover: View {
    var artwork: CGImage?
    let icon: NSImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        ZStack {
            if let artwork {
                Image(decorative: artwork, scale: 2).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [WidgetKind.playing.tint, LumenStyle.primary],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note").font(.system(size: 19, weight: .semibold)).foregroundStyle(.white)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
        .overlay(alignment: .topTrailing) {
            if let icon {
                Image(nsImage: icon).resizable().frame(width: 15, height: 15)
                    .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                    .offset(x: 2, y: -2)
            }
        }
        .padding(.leading, 8).padding(.trailing, 10).accessibilityHidden(true)
    }
}
