import AVFoundation
import ScreenSaver

@objc(LumenSaverView)
final class LumenSaverView: ScreenSaverView {
    private let movie: URL = {
        let bundle = Bundle(for: LumenSaverView.self).bundleURL
        #if SAVER_TEST
        let home = bundle.deletingLastPathComponent()
        #else
        // The legacy screen saver host may report its container as the home directory.
        let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) }
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.homeDirectoryForCurrentUser
        #endif
        return home.appending(path: "Library/Application Support/Lumen/ScreenSaver")
            .appending(path: bundle.lastPathComponent == "LumenLock.saver" ? "Lock.mp4" : "Idle.mp4")
    }()
    private struct Revision: Equatable {
        let modified: Date
        let inode: UInt64
        let size: UInt64
    }
    private var revision: Revision?
    private var loading: Task<Void, Never>?
    private var looper: AVPlayerLooper?
    private let surface = AVPlayerLayer()

    override func startAnimation() {
        guard !isAnimating else { return }
        animationTimeInterval = 5
        super.startAnimation()
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        surface.frame = bounds
        surface.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        surface.videoGravity = .resizeAspectFill
        layer?.addSublayer(surface)
        if !isPreview {
            let name = movie.lastPathComponent == "Lock.mp4" ? "com.apple.screenIsUnlocked" : "com.apple.screensaver.willstop"
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(ending(_:)),
                                                                name: Notification.Name(name), object: nil)
        }
        animateOneFrame()
    }

    override func animateOneFrame() {
        guard isAnimating else { return }
        var stamp: Revision?
        if let attributes = try? FileManager.default.attributesOfItem(atPath: movie.path),
           attributes[.type] as? FileAttributeType == .typeRegular,
           let time = attributes[.modificationDate] as? Date, let inode = attributes[.systemFileNumber] as? UInt64,
           let size = attributes[.size] as? UInt64, size > 0 {
            stamp = Revision(modified: time, inode: inode, size: size)
        }
        guard stamp != revision || looper?.status == .failed || surface.player?.currentItem?.status == .failed else { return }
        releaseMovie()
        guard let stamp else { return }
        revision = stamp
        let asset = AVURLAsset(url: movie, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        loading = Task { [weak self] in
            defer {
                if !Task.isCancelled, let self {
                    loading = nil
                    if surface.player == nil { revision = nil }
                }
            }
            guard let duration = try? await asset.load(.duration), duration.isNumeric, duration > .zero,
                  let track = try? await asset.loadTracks(withMediaType: .video).first,
                  (try? await track.load(.isDecodable)) == true,
                  !Task.isCancelled, let self, isAnimating else { return }
            let player = AVQueuePlayer()
            player.isMuted = true
            player.preventsDisplaySleepDuringVideoPlayback = false
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
            surface.player = player
            player.play()
        }
    }

    @objc private func ending(_ notification: Notification) { stopAnimation() }

    isolated deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        releaseMovie()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil && isAnimating { stopAnimation() }
    }

    override func stopAnimation() {
        DistributedNotificationCenter.default().removeObserver(self)
        releaseMovie()
        surface.removeFromSuperlayer()
        super.stopAnimation()
    }

    private func releaseMovie() {
        loading?.cancel()
        loading = nil
        surface.player?.pause()
        looper?.disableLooping()
        looper = nil
        (surface.player as? AVQueuePlayer)?.removeAllItems()
        surface.player = nil
        revision = nil
    }
}
