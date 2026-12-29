import AppKit
import AVFoundation
import CoreImage
import VideoToolbox
import os

func wallpaperVideoAsset(_ file: URL) -> AVURLAsset {
    AVURLAsset(url: file, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
}

@MainActor
protocol WallpaperPlayback: AnyObject {
    func setPaused(_ paused: Bool)
    func stop()
}

@MainActor
func wallpaperWindow(on screen: NSScreen) -> NSWindow {
    let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) - 1)
    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    window.ignoresMouseEvents = true
    window.hasShadow = false
    window.isExcludedFromWindowsMenu = true
    window.animationBehavior = .none
    window.setFrame(screen.frame, display: false)
    return window
}

// A raw frame bypasses the track transform and the generator's presentation geometry.
private func supportsDirectVideoFrames(_ asset: AVAsset) async -> Bool {
    guard let tracks = try? await asset.loadTracks(withMediaType: .video), tracks.count == 1,
          let (transform, traits, formats) = try? await tracks[0].load(.preferredTransform, .mediaCharacteristics, .formatDescriptions),
          transform.isIdentity, !traits.contains(.containsHDRVideo), !traits.contains(.containsAlphaChannel),
          !formats.isEmpty else { return false }
    return formats.allSatisfy {
        let size = $0.presentationDimensions(usePixelAspectRatio: true, useCleanAperture: true)
        return size == CGSize(width: Int($0.dimensions.width), height: Int($0.dimensions.height))
    }
}

private final class FreezeOutput: AVPlayerItemVideoOutput, @unchecked Sendable {
    @MainActor private var last: (CMTime, CGImage)?

    @MainActor func image(at time: CMTime, size: CGSize) -> CGImage? {
        guard time.isNumeric else { return nil }
        if let (stamp, image) = last, stamp == time,
           size == CGSize(width: image.width, height: image.height) { return image }
        last = nil
        var displayTime = CMTime.invalid
        var image: CGImage?
        guard let pixels = copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayTime),
              displayTime.isNumeric, size == CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels)),
              VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image) == noErr, let image else { return nil }
        // Sibling displays can request the same frame in this turn. Release it before the next loop.
        last = (time, image)
        Task { @MainActor [weak self] in self?.last = nil }
        return image
    }
}

extension WallpaperRenderOptions {
    fileprivate func sameVideoColor(as other: Self) -> Bool {
        brightness == other.brightness && contrast == other.contrast && saturation == other.saturation
    }

    fileprivate var isNeutralVideoColor: Bool { brightness == 1 && contrast == 1 && saturation == 1 }

    fileprivate func sharesPlayer(with other: Self) -> Bool {
        speed == other.speed && preload == other.preload && sameVideoColor(as: other)
    }

    func videoFrame(in bounds: CGRect, source: CGSize) -> CGRect {
        guard fill != "stretch", source.width.isFinite, source.height.isFinite,
              source.width > 0, source.height > 0, !bounds.isEmpty else { return bounds }
        let x = bounds.width / source.width, y = bounds.height / source.height
        let scale = fill == "contain" ? min(x, y) : max(x, y)
        let width = source.width * scale, height = source.height * scale
        return CGRect(x: bounds.minX + (bounds.width - width) * (1 + offsetX) / 2,
                      y: bounds.minY + (bounds.height - height) * (1 - offsetY) / 2,
                      width: width, height: height)
    }

    fileprivate static let colorContext = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!,
        .workingFormat: CIFormat.RGBAh.rawValue, .cacheIntermediates: false
    ])

    // Keep HDR highlights up to the largest finite component of the RGBAh working format.
    private static let hdrMaximum = CIVector(x: 65504, y: 65504, z: 65504, w: 1)

    func adjustVideoColor(_ image: CIImage, sourceHDR: Bool) -> CIImage {
        var frame = image
        func adjust(_ name: String, _ parameters: [String: Any]) {
            frame = frame.applyingFilter(name, parameters: parameters)
            frame = frame.applyingFilter("CIColorClamp", parameters: sourceHDR ? ["inputMaxComponents": Self.hdrMaximum] : [:])
        }
        if saturation != 1 { adjust("CIColorControls", [kCIInputSaturationKey: saturation]) }
        if contrast != 1 { adjust("CIColorControls", [kCIInputContrastKey: contrast]) }
        if brightness != 1 {
            adjust("CIColorMatrix", [
                "inputRVector": CIVector(x: brightness, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: brightness, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: brightness, w: 0)
            ])
        }
        return frame
    }

    fileprivate static func videoComposition(for asset: AVAsset,
                                             color: OSAllocatedUnfairLock<WallpaperRenderOptions>) async throws -> AVVideoComposition {
        let track = try await asset.loadTracks(withMediaType: .video).first
        let hdr = try await track?.load(.mediaCharacteristics).contains(.containsHDRVideo) == true
        let composition = try await AVVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { request in
            let frame = color.withLock { $0 }.adjustVideoColor(request.sourceImage, sourceHDR: hdr)
            request.finish(with: frame, context: Self.colorContext)
        })
        // Keep the source transfer function and gamut when Core Image is used on HDR movies.
        guard let formats = try await track?.load(.formatDescriptions), let format = formats.first,
              let metadata = CMFormatDescriptionGetExtensions(format) as? [String: Any],
              let result = composition.mutableCopy() as? AVMutableVideoComposition else { return composition }
        result.colorPrimaries = metadata[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        result.colorTransferFunction = metadata[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        result.colorYCbCrMatrix = metadata[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
        // Reuse the player's frame pool for single-track SDR without edits or transforms.
        if let track, formats.count == 1, result.instructions.count == 1, let instruction = result.instructions.first,
           [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC].contains(CMFormatDescriptionGetMediaSubType(format)),
           metadata[kCMFormatDescriptionExtension_FieldCount as String] as? Int != 2,
           await supportsDirectVideoFrames(asset),
           let (range, segments) = try? await track.load(.timeRange, .segments),
           range.start <= instruction.timeRange.start, range.end >= instruction.timeRange.end,
           segments.count == 1, !segments[0].isEmpty {
            result.customVideoCompositorClass = VideoCompositor.self
            result.instructions = [VideoGrade(range: instruction.timeRange, track: track, color: color)]
        }
        return result
    }
}

private final class VideoGrade: NSObject, AVVideoCompositionInstructionProtocol, Sendable {
    let timeRange: CMTimeRange
    let trackID: CMPersistentTrackID
    let color: OSAllocatedUnfairLock<WallpaperRenderOptions>
    var enablePostProcessing: Bool { false }
    var containsTweening: Bool { true }
    var requiredSourceTrackIDs: [NSValue]? { [NSNumber(value: trackID)] }
    var passthroughTrackID: CMPersistentTrackID { kCMPersistentTrackID_Invalid }

    init(range: CMTimeRange, track: AVAssetTrack, color: OSAllocatedUnfairLock<WallpaperRenderOptions>) {
        timeRange = range
        trackID = track.trackID
        self.color = color
    }
}

private final class VideoCompositor: NSObject, AVVideoCompositing {
    var supportsHDRSourceFrames: Bool { true }
    var supportsWideColorSourceFrames: Bool { true }
    var sourcePixelBufferAttributes: [String: any Sendable]? { requiredPixelBufferAttributesForRenderContext }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        // Match AVFoundation's filter inputs, including the chroma sampling of subsampled video.
        [kCVPixelBufferPixelFormatTypeKey as String: [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        ], kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
           kCVPixelBufferMetalCompatibilityKey as String: true]
    }

    func renderContextChanged(_ context: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let grade = request.videoCompositionInstruction as? VideoGrade,
              let source = request.sourceFrame(byTrackID: grade.trackID),
              let output = request.renderContext.newPixelBuffer() else {
            request.finish(with: AVError(.invalidVideoComposition))
            return
        }
        let image = CIImage(cvPixelBuffer: source).transformed(by: request.renderContext.renderTransform)
        let frame = grade.color.withLock { $0 }.adjustVideoColor(image, sourceHDR: false)
        WallpaperRenderOptions.colorContext.render(frame, to: output)
        request.finish(withComposedVideoFrame: output)
    }
}

@MainActor
final class WallpaperVideoQueue {
    let player = AVQueuePlayer()
    private(set) var items = [AVPlayerItem]()
    private let disabled = NSHashTable<AVPlayerItemTrack>.weakObjects()
    private var tracks: [NSKeyValueObservation] = []
    private var recycling: NSKeyValueObservation?
    fileprivate var initialColor: Task<Void, Error>?
    fileprivate var colorTask: Task<Void, Never>?
    fileprivate var wantsColorGrade = false
    private var bufferDuration: TimeInterval { rate > 0 ? max(2.0, Double(rate) * 1.5) : 0.5 }
    var rate: Float = 0 {
        didSet {
            if player.rate != rate { player.rate = rate }
            let duration = bufferDuration
            for item in items where item.preferredForwardBufferDuration != duration {
                item.preferredForwardBufferDuration = duration
            }
        }
    }

    init(item: AVPlayerItem) {
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        replaceItems(for: item.asset, composition: item.videoComposition, at: .zero)
        recycling = player.observe(\.currentItem, options: [.old]) { [weak self] _, change in
            guard let previous = change.oldValue ?? nil else { return }
            Task { @MainActor in
                guard let self, self.items.contains(previous), !self.player.items().contains(previous) else { return }
                let drained = self.player.currentItem == nil
                // Recreate only the retired item's frame pool. The next item is already in preroll.
                if let grade = previous.videoComposition {
                    previous.videoComposition = nil
                    previous.videoComposition = grade
                }
                previous.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
                self.player.insert(previous, after: nil)
                if drained && self.rate > 0 { self.player.rate = self.rate }
            }
        }
    }

    private func removeItems() {
        tracks.removeAll()
        items.removeAll()
        player.removeAllItems()
    }

    fileprivate func replaceItems(for asset: AVAsset, composition: AVVideoComposition?, at start: CMTime) {
        removeItems()
        // AVPlayerLooper can preroll many copies of a short clip and stall the picture while time still advances.
        let duration = bufferDuration
        for _ in 0..<3 {
            let replica = AVPlayerItem(asset: asset)
            replica.preferredForwardBufferDuration = duration
            replica.videoComposition = composition
            if items.isEmpty, start.isNumeric, start > .zero {
                replica.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
            }
            items.append(replica)
            player.insert(replica, after: nil)
            tracks.append(replica.observe(\.tracks, options: [.initial]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self, self.items.contains(item) else { return }
                    self.sync(item)
                }
            })
        }
    }

    func stop() {
        initialColor?.cancel()
        initialColor = nil
        colorTask?.cancel()
        colorTask = nil
        wantsColorGrade = false
        recycling = nil
        rate = 0
        removeItems()
    }

    func setMuted(_ muted: Bool) {
        guard player.isMuted != muted else { return }
        player.isMuted = muted
        for item in items { sync(item) }
    }

    private func sync(_ item: AVPlayerItem) {
        for track in item.tracks where track.assetTrack?.mediaType == .audio {
            if player.isMuted, track.isEnabled {
                disabled.add(track)
                track.isEnabled = false
            } else if !player.isMuted, disabled.contains(track) {
                disabled.remove(track)
                track.isEnabled = true
            }
        }
    }
}

@MainActor
final class WallpaperVideo: WallpaperPlayback {
    private static let views = NSHashTable<WallpaperVideo>.weakObjects()
    private static let preloads = NSMapTable<NSURL, WallpaperVideoLoad<WallpaperVideoMemory>>.strongToWeakObjects()
    private static let conversions = NSMapTable<NSURL, WallpaperVideoLoad<WallpaperVideoConversion>>.strongToWeakObjects()
    private static var retryAsH264 = [URL]()
    private let file: URL
    private let memory: WallpaperVideoMemory?
    private let conversion: WallpaperVideoConversion?
    private var options: WallpaperRenderOptions
    private let color: OSAllocatedUnfairLock<WallpaperRenderOptions>
    private let window: NSWindow
    private let canvas = CALayer()
    private let queue: WallpaperVideoQueue
    private var player: AVQueuePlayer { queue.player }
    let layer: AVPlayerLayer
    private var observations: [NSKeyValueObservation] = []
    private var endFailure: NSObjectProtocol?
    private var onFailure: (@MainActor () -> Void)?
    private var failed = false
    private var firstFrame: CheckedContinuation<Void, Error>?
    private var paused: Bool
    private var still: (generator: AVAssetImageGenerator?, id: UUID)?
    private var frozenTime = CMTime.zero
    private var restoringStill: UUID?

    private init(file: URL, asset: AVURLAsset, screen: NSScreen, initiallyPaused: Bool, options: WallpaperRenderOptions,
                 conversion: WallpaperVideoConversion?, memory: WallpaperVideoMemory?) {
        self.file = file
        self.options = options
        paused = initiallyPaused
        window = wallpaperWindow(on: screen)
        if let other = Self.views.allObjects.first(where: {
            $0.file == file && !$0.failed && $0.restoringStill == nil &&
                $0.options.sharesPlayer(with: options) && $0.conversion === conversion
        }) {
            queue = other.queue
            color = other.color
            self.memory = other.memory
            self.conversion = other.conversion
        } else {
            color = OSAllocatedUnfairLock(initialState: options)
            self.memory = memory
            self.conversion = conversion
            queue = WallpaperVideoQueue(item: AVPlayerItem(asset: asset))
        }
        layer = AVPlayerLayer(player: queue.player)
        layer.videoGravity = .resize
        window.backgroundColor = .black
        window.contentView?.layer = CALayer()
        window.contentView?.wantsLayer = true
        window.contentView?.layer?.masksToBounds = true
        window.contentView?.layer?.addSublayer(canvas)
        canvas.addSublayer(layer)
        layout(on: screen)
        Self.views.add(self)
        observations = [
            player.observe(\.status, options: [.new]) { [weak self] _, change in
                if change.newValue == .failed { Task { @MainActor in self?.fail() } }
            },
            player.observe(\.currentItem?.status, options: [.new]) { [weak self] _, change in
                guard change.newValue == .failed else { return }
                Task { @MainActor in
                    if self?.player.currentItem?.status == .failed { self?.fail() }
                }
            },
            layer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] _, change in
                guard change.newValue == true else { return }
                Task { @MainActor in
                    self?.firstFrame?.resume()
                    self?.firstFrame = nil
                    self?.clearStillIfReady()
                }
            }
        ]
        endFailure = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] event in
            guard let item = event.object as? AVPlayerItem else { return }
            let id = ObjectIdentifier(item)
            let error = event.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated {
                guard let self, self.queue.items.contains(where: { ObjectIdentifier($0) == id }) else { return }
                self.fail(error)
            }
        }
        updatePlayback()
    }

    static func start(file: URL, screen: NSScreen, initiallyPaused: Bool = false,
                      options: WallpaperRenderOptions = .init(),
                      onFailure: @escaping @MainActor () -> Void) async throws -> WallpaperVideo {
        let video = try await prepare(file: file, screen: screen, initiallyPaused: initiallyPaused, options: options, onFailure: onFailure)
        video.window.orderFrontRegardless()
        return video
    }

    static func prepare(file: URL, screen: NSScreen, initiallyPaused: Bool = false,
                        options: WallpaperRenderOptions = .init(),
                        onFailure: @escaping @MainActor () -> Void) async throws -> WallpaperVideo {
        try Task.checkCancellation()
        guard file.isFileURL else { throw LumenError("请选择本地视频。") }
        var conversion = views.allObjects.first { $0.file == file && !$0.failed && $0.conversion != nil }?.conversion
        func convert() async throws -> WallpaperVideoConversion {
            guard conversion == nil else { throw LumenError("转码后的视频仍无法解码。") }
            return try await WallpaperVideoLoad.shared(file, in: conversions) { try await WallpaperVideoConversion(source: $0) }
        }
        if let index = retryAsH264.firstIndex(of: file) {
            retryAsH264.remove(at: index)
            if conversion == nil { conversion = try await convert() }
        }
        while true {
            let url = conversion?.file ?? file
            var memory: WallpaperVideoMemory?
            if options.preload {
                memory = views.allObjects.first { $0.file == file && !$0.failed && $0.conversion === conversion && $0.memory != nil }?.memory
                if memory == nil {
                    memory = try await WallpaperVideoLoad.shared(url, in: preloads) { try await WallpaperVideoMemory(file: $0) }
                }
            }
            let asset = memory?.asset(for: url) ?? wallpaperVideoAsset(url)
            let decodable = try await canDecode(asset)
            try Task.checkCancellation()
            guard decodable else {
                conversion = try await convert()
                continue
            }
            let video = WallpaperVideo(file: file, asset: asset, screen: screen, initiallyPaused: initiallyPaused,
                                       options: options, conversion: conversion, memory: memory)
            do {
                do { try await video.waitForFrame() }
                catch where shouldTranscode(error) {
                    video.stop()
                    conversion = try await convert()
                    continue
                }
                video.layout(on: screen)
                if !options.isNeutralVideoColor && video.player.currentItem?.videoComposition == nil {
                    try await video.applyInitialColor()
                }
                await video.prepareFrameOutputs()
                try Task.checkCancellation()
                guard !video.failed else { throw LumenError("视频加载失败。") }
                video.onFailure = onFailure
                video.updatePlayback()
                // A shared queue may already be playing on another screen.
                if initiallyPaused && video.still != nil { video.window.alphaValue = 0 }
                return video
            } catch {
                video.stop()
                throw error
            }
        }
    }

    private var playbackError: Error? { player.currentItem?.error ?? player.error }

    private func waitForFrame() async throws {
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            firstFrame?.resume(throwing: LumenError("视频加载超时。"))
            firstFrame = nil
        }
        defer { timeout.cancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if failed || player.status == .failed || player.currentItem?.status == .failed {
                throw playbackError ?? LumenError("视频加载失败。")
            }
            if !layer.isReadyForDisplay {
                try await withCheckedThrowingContinuation { firstFrame = $0 }
            }
        } onCancel: {
            Task { @MainActor in
                self.firstFrame?.resume(throwing: CancellationError())
                self.firstFrame = nil
            }
        }
    }

    static func shouldTranscode(_ error: Error) -> Bool {
        guard let error = error as? AVError else { return false }
        switch error.code {
        case .decodeFailed, .decoderNotFound, .formatUnsupported, .fileFormatNotRecognized, .fileFailedToParse, .failedToParse:
            return true
        default: return false
        }
    }

    static func canDecode(_ asset: AVURLAsset) async throws -> Bool {
        // A recognized container can still have no decodable video or no valid loop duration.
        let timeout = Task { try await Task.sleep(for: .seconds(15)); asset.cancelLoading() }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            do {
                let (playable, duration) = try await asset.load(.isPlayable, .duration)
                guard playable, duration.isNumeric, duration > .zero,
                      let track = try await asset.loadTracks(withMediaType: .video).first else { return false }
                return try await track.load(.isDecodable)
            } catch where shouldTranscode(error) { return false }
        } onCancel: { asset.cancelLoading() }
    }

    func move(to screen: NSScreen) {
        window.setFrame(screen.frame, display: true)
        layout(on: screen)
    }

    func requiresRestart(_ options: WallpaperRenderOptions, joining peer: WallpaperVideo? = nil,
                         updatingTogether peers: [WallpaperVideo] = []) -> Bool {
        if let peer, peer.file == file, player !== peer.player, peer.options.sharesPlayer(with: options) { return true }
        if self.options.preload != options.preload { return true }
        if self.options.sharesPlayer(with: options) { return false }
        let others = Self.views.allObjects.filter { $0 !== self && $0.player === player }
        if others.isEmpty { return false }
        return !others.allSatisfy { other in peers.contains { $0 === other } }
    }

    func apply(_ options: WallpaperRenderOptions, updatingTogether peers: [WallpaperVideo] = []) {
        guard onFailure != nil, options != self.options,
              !requiresRestart(options, updatingTogether: peers) else { return }
        let previous = self.options
        let wantsGrade = !options.isNeutralVideoColor
        let recolor = (previous.isNeutralVideoColor != options.isNeutralVideoColor) ||
            (queue.wantsColorGrade != wantsGrade)
        let redraw = paused && !previous.sameVideoColor(as: options)
        self.options = options
        color.withLock { $0 = options }
        if previous.fill != options.fill || previous.hdr != options.hdr ||
            previous.offsetX != options.offsetX || previous.offsetY != options.offsetY {
            layout(on: window.screen)
        }
        // The last paused display can still be showing a snapshot from a previously shared player.
        if redraw, queue.rate == 0, layer.player == nil, restoringStill == nil {
            let id = UUID()
            restoringStill = id
            player.seek(to: frozenTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                Task { @MainActor in
                    guard let self, self.restoringStill == id else { return }
                    self.restoringStill = nil
                    guard finished, self.paused, self.onFailure != nil, self.layer.player == nil else { return }
                    self.layer.player = self.player
                    self.clearStillIfReady()
                }
            }
        }
        if recolor && (queue.wantsColorGrade != wantsGrade || queue.colorTask == nil) {
            queue.wantsColorGrade = wantsGrade
            queue.colorTask?.cancel()
            queue.colorTask = Task { [weak self, weak queue] in
                do { try await self?.applyColor() }
                catch { if !Task.isCancelled { self?.fail(LumenError("视频调色失败。")) } }
                if !Task.isCancelled { queue?.colorTask = nil }
            }
        } else if redraw, queue.rate == 0, queue.colorTask == nil {
            // A paused item needs a new composition instance to render its visible frame.
            queue.colorTask = Task { [weak self, weak queue] in
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
                queue?.colorTask = nil
                guard let self, paused, let item = player.currentItem,
                      let copy = item.videoComposition?.mutableCopy() as? AVVideoComposition else { return }
                item.videoComposition = copy
            }
        }
        if previous.volume != options.volume || previous.speed != options.speed { updatePlayback() }
    }

    private func applyInitialColor() async throws {
        if let existing = queue.initialColor {
            try await existing.value
            if queue.player.currentItem?.videoComposition != nil || options.isNeutralVideoColor { return }
        }
        queue.wantsColorGrade = true
        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else { return }
            try await self.applyColor()
        }
        queue.initialColor = task
        defer { if queue.initialColor == task { queue.initialColor = nil } }
        try await task.value
    }

    func layout(on screen: NSScreen?) {
        guard let root = window.contentView?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        canvas.frame = options.videoFrame(in: root.bounds, source: player.currentItem?.presentationSize ?? .zero)
        layer.frame = canvas.bounds
        let hdr = options.hdr && (screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1
        for surface in [root, canvas, layer] {
            if #available(macOS 26, *) { surface.preferredDynamicRange = hdr ? .constrainedHigh : .standard }
            else { surface.wantsExtendedDynamicRangeContent = hdr }
        }
        CATransaction.commit()
    }

    private func applyColor() async throws {
        guard let item = player.currentItem else { return }
        let neutral = options.isNeutralVideoColor
        if !paused, neutral == (item.videoComposition == nil) { return }
        let grade = neutral ? nil : try await WallpaperRenderOptions.videoComposition(for: item.asset, color: color)
        try Task.checkCancellation()
        guard onFailure != nil else {
            for replica in queue.items { replica.videoComposition = grade }
            return
        }
        // Detaching a live compositor can abort playback even if the item is only in preroll.
        let direct = await supportsDirectVideoFrames(item.asset)
        let track = try? await item.asset.loadTracks(withMediaType: .video).first
        let frame = try? await track?.load(.minFrameDuration)
        try Task.checkCancellation()
        player.pause()
        defer {
            if queue.rate > 0, player.rate == 0 { player.rate = queue.rate }
        }
        let current = player.currentItem ?? item
        let stamp = layer.player == nil ? frozenTime : current.timebase.map(CMTimebaseGetTime) ?? current.currentTime()
        var time = stamp.isNumeric && stamp > .zero ? stamp : .zero
        // The displayed frame may already be ahead of the paused timebase by part of a sample.
        if queue.rate > 0, let frame, frame.isNumeric, frame > .zero, frame.seconds < 0.1 {
            time = CMTimeMultiplyByFloat64(frame, multiplier: ceil(time.seconds / frame.seconds))
        }
        if current.duration.isNumeric, time >= current.duration { time = .zero }
        var image: CGImage?
        if direct, let buffer = layer.displayedPixelBuffer(),
           VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) != noErr { image = nil }
        if image == nil {
            let generator = AVAssetImageGenerator(asset: item.asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            generator.videoComposition = grade
            image = try? await generator.image(at: time).image
            try Task.checkCancellation()
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image {
            canvas.contents = image
            layer.isHidden = true
        }
        queue.replaceItems(for: item.asset, composition: grade, at: time)
        if layer.player == nil {
            restoringStill = nil
            layer.player = player
        }
        CATransaction.commit()
    }

    private var shared: Bool {
        Self.views.allObjects.contains { $0 !== self && $0.player === player }
    }

    private func prepareFrameOutputs() async {
        guard shared, let item = player.currentItem, !item.outputs.contains(where: { $0 is FreezeOutput }),
              await supportsDirectVideoFrames(item.asset), !Task.isCancelled, shared else { return }
        for replica in queue.items where !replica.outputs.contains(where: { $0 is FreezeOutput }) {
            replica.add(FreezeOutput(pixelBufferAttributes: nil))
        }
    }

    private func fail(_ error: Error? = nil) {
        guard !failed else { return }
        failed = true
        let reason = error ?? playbackError ?? LumenError("视频加载失败。")
        firstFrame?.resume(throwing: reason)
        firstFrame = nil
        // The display's existing bounded recovery loop will open a fresh player.
        if onFailure != nil, conversion == nil, Self.shouldTranscode(reason), !Self.retryAsH264.contains(file) {
            if Self.retryAsH264.count >= 16 { Self.retryAsH264.removeFirst() }
            Self.retryAsH264.append(file)
        }
        onFailure?()
    }

    private func clearStillIfReady() {
        guard still == nil, layer.player != nil, layer.isReadyForDisplay else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = false
        canvas.contents = nil
        CATransaction.commit()
        window.alphaValue = 1
    }

    private func cancelFreeze() {
        restoringStill = nil
        still?.generator?.cancelAllCGImageGeneration()
        still = nil
    }

    // A paused display keeps a still while sibling layers continue using the same decoder.
    private func freeze() {
        guard onFailure != nil, still == nil, layer.player != nil, let item = player.currentItem else { return }
        // currentTime() can wait for a newly attached 4K output to finish configuring.
        let time = item.timebase.map(CMTimebaseGetTime) ?? item.currentTime()
        frozenTime = time.isNumeric ? time : .zero
        let id = UUID()
        if let output = item.outputs.first(where: { $0 is FreezeOutput }) as? FreezeOutput,
           let image = output.image(at: time, size: item.presentationSize), player.currentItem === item {
            still = (nil, id)
            // Let a simultaneous pause of the whole queue cancel the detach.
            Task { @MainActor [weak self] in self?.showStill(image, id: id) }
            return
        }
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.appliesPreferredTrackTransform = true
        generator.videoComposition = item.videoComposition
        let pixels = window.convertToBacking(canvas.bounds).size
        generator.maximumSize = CGSize(width: min(pixels.width, item.presentationSize.width),
                                       height: min(pixels.height, item.presentationSize.height))
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        still = (generator, id)
        capture(at: frozenTime)
    }

    private func capture(at time: CMTime) {
        guard let (generator, id) = still, let generator else { return }
        generator.generateCGImageAsynchronously(for: time) { [weak self] image, actual, _ in
            Task { @MainActor in
                guard let self, self.still?.id == id else { return }
                if image == nil, time != .zero { self.capture(at: .zero); return }
                self.frozenTime = actual.isNumeric ? actual : time
                self.showStill(image, id: id)
            }
        }
    }

    private func showStill(_ image: CGImage?, id: UUID) {
        guard still?.id == id else { return }
        still = nil
        layer.player = nil
        if let image { canvas.contents = image }
        window.alphaValue = canvas.contents == nil ? 0 : 1
    }

    private func updatePlayback() {
        let siblings = Self.views.allObjects.filter { $0.player === player }
        if siblings.count == 1 {
            for item in queue.items {
                for output in item.outputs where output is FreezeOutput { item.remove(output) }
            }
        }
        guard !siblings.isEmpty else {
            queue.stop()
            return
        }
        // A shared decoder should output the audio once, ignoring displays that are paused or still loading.
        let active = siblings.filter { !$0.paused && $0.onFailure != nil }
        let volume = active.map(\.options.volume).max() ?? 0
        player.volume = Float(volume)
        queue.setMuted(volume == 0)
        guard let playing = active.first else {
            queue.rate = 0
            for other in siblings where other.still != nil {
                other.cancelFreeze()
                other.window.alphaValue = 1
            }
            return
        }
        for other in siblings where other.paused { other.freeze() }
        queue.rate = Float(playing.options.speed)
    }

    func setPaused(_ paused: Bool) {
        guard self.paused != paused, onFailure != nil else { return }
        self.paused = paused
        if !paused {
            cancelFreeze()
            if layer.player == nil { layer.player = player }
            clearStillIfReady()
        }
        updatePlayback()
    }

    func stop() {
        guard Self.views.contains(self) else { return }
        Self.views.remove(self)
        onFailure = nil
        observations.removeAll()
        if let endFailure { NotificationCenter.default.removeObserver(endFailure) }
        endFailure = nil
        cancelFreeze()
        layer.player = nil
        canvas.contents = nil
        window.close()
        updatePlayback()
    }
}
