import CoreAudio
import CoreGraphics
import Foundation

@MainActor func testCloudMusicLyrics() throws {
    let lrc = """
    [ti:Take My Hand]
    [ar:Simple Plan]
    {"t":0,"c":[{"tx":"作词: "},{"tx":"Arnold"}]}
    [00:10.5]First line
    [00:15.25][00:30.000]Chorus line
    [00:20:50]Third line
    """
    let tlyric = """
    [by:translator]
    [00:10.520]第一句翻译
    [00:15.250]副歌翻译
    [00:30.000]Chorus line
    """
    let parsed = CloudMusicLyrics.parse(lrc: lrc, tlyric: tlyric)
    precondition(!parsed.instrumental)
    expectEqual(parsed.lines.count, 4)
    expectEqual(parsed.lines[0], CloudMusicLyricLine(time: 10.5, text: "First line", translation: "第一句翻译"))
    expectEqual(parsed.lines[1], CloudMusicLyricLine(time: 15.25, text: "Chorus line", translation: "副歌翻译"))
    expectEqual(parsed.lines[2], CloudMusicLyricLine(time: 20.5, text: "Third line", translation: nil))
    // Identical translation text is omitted rather than duplicated
    expectEqual(parsed.lines[3], CloudMusicLyricLine(time: 30.0, text: "Chorus line", translation: nil))

    // Active line lookup (nil during intro, slight 150ms visual lead, stays on latest line)
    expectEqual(parsed.activeLine(at: 0), nil)
    expectEqual(parsed.activeLine(at: 10.3), nil)
    expectEqual(parsed.activeLine(at: 10.4)?.text, "First line")
    expectEqual(parsed.activeLine(at: 16.0)?.translation, "副歌翻译")
    expectEqual(parsed.activeLine(at: 99.0)?.text, "Chorus line")

    // Offset tag shifts timestamps forward/backward
    let shifted = CloudMusicLyrics.parse(lrc: "[offset:500]\n[00:02.00]Offset line")
    expectEqual(shifted.lines.first?.time, 1.5)

    // Instrumental detection
    precondition(CloudMusicLyrics.parse(lrc: "", nolyric: true).instrumental)
    precondition(CloudMusicLyrics.parse(lrc: "[00:00.00]纯音乐，请欣赏").instrumental)

    // Bottom-right default overlay placement keeps right & bottom edges anchored as width changes
    let screen = CGRect(x: 0, y: 40, width: 1440, height: 860)
    let narrow = CloudMusicLyricsOverlay.placement(CGSize(width: 200, height: 60), in: screen, customNormalized: nil)
    let wide = CloudMusicLyricsOverlay.placement(CGSize(width: 420, height: 84), in: screen, customNormalized: nil)
    expectEqual(narrow.maxX, screen.maxX - 10)
    expectEqual(wide.maxX, screen.maxX - 10)
    expectEqual(narrow.minY, screen.minY + 10)
    expectEqual(wide.minY, screen.minY + 10)

    // Shrink to the rendered lines without clipping fractional glyph bounds or retaining the old width.
    let compactLine = CloudMusicLyricsOverlay.panelSize(for: CGSize(width: 45.5, height: 19.25), in: screen)
    expectEqual(compactLine.width, 46 + 2 * (CloudMusicLyricsOverlay.horizontalPadding + CloudMusicLyricsOverlay.outerPadding))
    expectEqual(compactLine.height, 20 + 2 * (CloudMusicLyricsOverlay.verticalPadding + CloudMusicLyricsOverlay.outerPadding))
    let oversized = CloudMusicLyricsOverlay.panelSize(for: CGSize(width: 2000, height: 1500), in: screen)
    precondition(oversized.width < screen.width && oversized.height < screen.height)

    // Measured overlay size expands smoothly for long & bilingual lyrics and hover controls without clipping
    let shortSize = CloudMusicLyricsOverlay.measuredSize(primary: "Hello", secondary: nil, hovered: false, in: screen)
    let bilingualSize = CloudMusicLyricsOverlay.measuredSize(
        primary: "Sometimes I feel like everybody's got a problem, but I guess nobody ever solves them",
        secondary: "有时我觉得所有人都面对着难题，但我想没人能真正解决它们",
        hovered: false,
        in: screen
    )
    let hoveredSize = CloudMusicLyricsOverlay.measuredSize(
        primary: "Sometimes I feel like everybody's got a problem, but I guess nobody ever solves them",
        secondary: "有时我觉得所有人都面对着难题，但我想没人能真正解决它们",
        hovered: true,
        in: screen
    )
    let longMultiline = CloudMusicLyricsOverlay.measuredSize(
        primary: "第一句很长的中文歌词用于验证自动换行不会在高度上被截断，同时保证桌面右下角卡片能够完整容纳所有文字内容",
        secondary: "A very long English translation line that also wraps across multiple lines without getting clipped by a fixed height cap",
        hovered: true,
        in: screen
    )
    precondition(bilingualSize.width > shortSize.width && bilingualSize.height > shortSize.height)
    precondition(hoveredSize.height > bilingualSize.height)
    precondition(longMultiline.height > 150)

    let compactScreen = CGRect(x: 0, y: 0, width: 420, height: 300)
    let compactSize = CloudMusicLyricsOverlay.measuredSize(
        primary: "A very long lyric line that must wrap cleanly inside a compact screen width without overflowing",
        secondary: "在窄屏上也应当自动折行并保持在可视区域内",
        hovered: false,
        in: compactScreen
    )
    let compactFrame = CloudMusicLyricsOverlay.placement(compactSize, in: compactScreen, customNormalized: nil)
    precondition(compactScreen.contains(compactFrame))

    // Custom normalized drag position clamps safely inside screen and round-trips through SQLite encoding
    let custom = CloudMusicLyricsOverlay.placement(CGSize(width: 300, height: 60), in: screen,
                                                   customNormalized: CGPoint(x: 0.25, y: 0.75))
    precondition(screen.contains(custom))
    let recovered = CloudMusicLyricsOverlay.normalizedPosition(for: custom, in: screen)
    precondition(abs(recovered.x - 0.25) < 0.01 && abs(recovered.y - 0.75) < 0.01)
    let encoded = CloudMusicPlayer.encodeLyricsPosition(recovered)
    let decoded = CloudMusicPlayer.decodeLyricsPosition(encoded)!
    precondition(abs(decoded.x - recovered.x) < 0.001 && abs(decoded.y - recovered.y) < 0.001)
    precondition(CloudMusicPlayer.decodeLyricsPosition("") == nil)
    precondition(CloudMusicPlayer.decodeLyricsPosition("2.0,0.5") == nil)

    // Audio output route classification & AirPods / headphone disconnect auto-pause logic
    expectEqual(AudioOutputRoute.classify(transportType: kAudioDeviceTransportTypeBluetooth, dataSource: nil), .headphones)
    expectEqual(AudioOutputRoute.classify(transportType: kAudioDeviceTransportTypeBluetoothLE, dataSource: nil), .headphones)
    expectEqual(AudioOutputRoute.classify(transportType: kAudioDeviceTransportTypeUSB, dataSource: nil), .headphones)
    expectEqual(AudioOutputRoute.classify(transportType: kAudioDeviceTransportTypeBuiltIn,
                                          dataSource: AudioOutputRoute.headphonesDataSource), .headphones)
    expectEqual(AudioOutputRoute.classify(transportType: kAudioDeviceTransportTypeBuiltIn,
                                          dataSource: AudioOutputRoute.internalSpeakerDataSource), .builtInSpeaker)
    expectEqual(AudioOutputRoute.classify(transportType: kAudioDeviceTransportTypeAirPlay, dataSource: nil), .other)

    let airpods = AudioOutputRoute(deviceID: 10, kind: .headphones)
    let wiredHeadphones = AudioOutputRoute(deviceID: 20, kind: .headphones)
    let speakers = AudioOutputRoute(deviceID: 20, kind: .builtInSpeaker)
    let hdmi = AudioOutputRoute(deviceID: 30, kind: .other)
    // Taking off / disconnecting AirPods or unplugging wired headphones pauses playback
    precondition(AudioOutputRoute.shouldPauseOnRouteChange(from: airpods, to: speakers))
    precondition(AudioOutputRoute.shouldPauseOnRouteChange(from: wiredHeadphones, to: speakers))
    precondition(AudioOutputRoute.shouldPauseOnRouteChange(from: airpods, to: hdmi))
    precondition(AudioOutputRoute.shouldPauseOnRouteChange(from: airpods, to: nil))
    // Putting AirPods on or switching between headphones keeps playing
    precondition(!AudioOutputRoute.shouldPauseOnRouteChange(from: speakers, to: airpods))
    precondition(!AudioOutputRoute.shouldPauseOnRouteChange(from: airpods, to: wiredHeadphones))
    precondition(!AudioOutputRoute.shouldPauseOnRouteChange(from: speakers, to: hdmi))
    precondition(!AudioOutputRoute.shouldPauseOnRouteChange(from: nil, to: speakers))
    print("Cloud music LRC parsing, bilingual sync, lyrics placement and headphone route rules OK")
}
