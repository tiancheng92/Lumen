import CoreAudio
import Foundation
import MediaPlayer

struct AudioOutputRoute: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case headphones
        case builtInSpeaker
        case other
    }

    static let headphonesDataSource: UInt32 = 0x6864_706E // 'hdpn'
    static let internalSpeakerDataSource: UInt32 = 0x6973_706B // 'ispk'

    let deviceID: AudioDeviceID
    let kind: Kind

    static func classify(transportType: UInt32, dataSource: UInt32?) -> Kind {
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE:
            return .headphones
        case kAudioDeviceTransportTypeBuiltIn:
            if dataSource == headphonesDataSource { return .headphones }
            return .builtInSpeaker
        case kAudioDeviceTransportTypeUSB:
            // Treat USB audio headsets/dongles as removable personal listening devices.
            return .headphones
        default:
            if dataSource == headphonesDataSource { return .headphones }
            return .other
        }
    }

    static func shouldPauseOnRouteChange(from previous: AudioOutputRoute?, to current: AudioOutputRoute?) -> Bool {
        guard let previous, previous.deviceID != 0 else { return false }
        guard let current, current.deviceID != 0 else { return true }
        guard previous.kind == .headphones else { return false }
        if current.kind == .builtInSpeaker { return true }
        if current.kind == .other && current.deviceID != previous.deviceID { return true }
        return false
    }

    static func currentDefaultOutput() -> AudioOutputRoute? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        let transport = transportType(of: deviceID)
        let source = outputDataSource(of: deviceID)
        return AudioOutputRoute(deviceID: deviceID, kind: classify(transportType: transport, dataSource: source))
    }

    private static func transportType(of deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else { return 0 }
        return value
    }

    private static func outputDataSource(of deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}

@MainActor
final class CloudMusicSystemMedia {
    private unowned let player: CloudMusicPlayer
    private var commandTokens: [(MPRemoteCommand, Any)] = []
    private var commandsActive = false
    private var currentRoute: AudioOutputRoute?
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var dataSourceListener: (deviceID: AudioDeviceID, block: AudioObjectPropertyListenerBlock)?

    init(player: CloudMusicPlayer) {
        self.player = player
        registerCommands()
        setCommandsEnabled(false)
        installAudioRouteMonitor()
    }

    func teardown() {
        unregisterCommands()
        removeAudioRouteMonitor()
        clearNowPlaying()
    }

    func sync() {
        guard let song = player.current else {
            if commandsActive { setCommandsEnabled(false) }
            clearNowPlaying()
            return
        }
        if !commandsActive { setCommandsEnabled(true) }
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = player.canSkip
        center.previousTrackCommand.isEnabled = player.canSkip
        center.changePlaybackPositionCommand.isEnabled = player.ready && player.duration > 0

        let nowPlaying = MPNowPlayingInfoCenter.default()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist,
            MPMediaItemPropertyAlbumTitle: song.album,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.position,
            MPNowPlayingInfoPropertyPlaybackRate: player.playing ? 1.0 : 0.0
        ]
        let duration = player.duration > 0 ? player.duration : song.duration
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        nowPlaying.nowPlayingInfo = info
        nowPlaying.playbackState = player.playing ? .playing : .paused
    }

    private func clearNowPlaying() {
        let nowPlaying = MPNowPlayingInfoCenter.default()
        if nowPlaying.nowPlayingInfo != nil { nowPlaying.nowPlayingInfo = nil }
        if nowPlaying.playbackState != .stopped { nowPlaying.playbackState = .stopped }
    }

    private func registerCommands() {
        let center = MPRemoteCommandCenter.shared()

        func bind(_ command: MPRemoteCommand, _ action: @escaping @MainActor (CloudMusicPlayer) -> Void) {
            let token = command.addTarget { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let player = self?.player, player.current != nil else { return }
                    action(player)
                }
                return .success
            }
            commandTokens.append((command, token))
        }

        // AirPods automatic ear detection sends pauseCommand on removal and playCommand on re-insertion;
        // stem squeezes and keyboard media keys send togglePlayPause / nextTrack / previousTrack.
        bind(center.playCommand) { $0.resume() }
        bind(center.pauseCommand) { $0.pause() }
        bind(center.togglePlayPauseCommand) { $0.toggle() }
        bind(center.nextTrackCommand) { if $0.canSkip { $0.skip(1) } }
        bind(center.previousTrackCommand) { if $0.canSkip { $0.skip(-1) } }
        bind(center.stopCommand) { $0.pause() }

        let seekToken = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in
                guard let player = self?.player, player.ready else { return }
                player.seek(position)
            }
            return .success
        }
        commandTokens.append((center.changePlaybackPositionCommand, seekToken))
    }

    private func setCommandsEnabled(_ enabled: Bool) {
        commandsActive = enabled
        let center = MPRemoteCommandCenter.shared()
        for command in [
            center.playCommand,
            center.pauseCommand,
            center.togglePlayPauseCommand,
            center.nextTrackCommand,
            center.previousTrackCommand,
            center.stopCommand,
            center.changePlaybackPositionCommand
        ] {
            command.isEnabled = enabled
        }
    }

    private func unregisterCommands() {
        setCommandsEnabled(false)
        for (command, token) in commandTokens {
            command.removeTarget(token)
        }
        commandTokens.removeAll()
    }

    private func installAudioRouteMonitor() {
        currentRoute = AudioOutputRoute.currentDefaultOutput()
        watchDataSource(for: currentRoute?.deviceID)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.handleRouteChanged() }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block
        )
        if status == noErr { defaultDeviceListener = block }
    }

    private func watchDataSource(for deviceID: AudioDeviceID?) {
        if let existing = dataSourceListener {
            var oldAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(existing.deviceID, &oldAddress, DispatchQueue.main, existing.block)
            dataSourceListener = nil
        }
        guard let deviceID, deviceID != kAudioObjectUnknown else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.handleRouteChanged() }
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &address, DispatchQueue.main, block) == noErr {
            dataSourceListener = (deviceID, block)
        }
    }

    private func removeAudioRouteMonitor() {
        if let block = defaultDeviceListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
            defaultDeviceListener = nil
        }
        watchDataSource(for: nil)
    }

    private func handleRouteChanged() {
        let previous = currentRoute
        let next = AudioOutputRoute.currentDefaultOutput()
        currentRoute = next
        if previous?.deviceID != next?.deviceID {
            watchDataSource(for: next?.deviceID)
        }
        if player.playing && AudioOutputRoute.shouldPauseOnRouteChange(from: previous, to: next) {
            player.pause()
        }
    }
}
