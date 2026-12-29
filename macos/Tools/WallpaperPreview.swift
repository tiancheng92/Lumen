import SwiftUI
import AVFoundation
import ImageIO

struct WallpaperPreview: View {
    let item: WallpaperItem
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: CGImage?
    @State private var hovered = false
    @State private var motion: Motion?

    private enum Motion {
        case aurora, movie(AVPlayerItem), frame(CGImage)
    }

    var body: some View {
        Color.clear.frame(height: 134)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    LinearGradient(colors: [Color(red: 0.04, green: 0.09, blue: 0.22), .indigo, LumenStyle.mint],
                                   startPoint: .bottomLeading, endPoint: .topTrailing)
                        .overlay {
                            if item.kind == .builtIn {
                                Text(Date.now, style: .time).font(.system(size: 28, weight: .light, design: .rounded))
                            } else {
                                Image(systemName: item.kind == .video ? "play.circle" : "photo.on.rectangle.angled").font(.largeTitle)
                            }
                        }.foregroundStyle(.white)
                }
            }
            .overlay {
                switch motion {
                case .aurora: AuroraPreview()
                case .movie(let playerItem): WallpaperPreviewMovie(item: playerItem).id(playerItem).allowsHitTesting(false)
                case .frame(let image): Image(decorative: image, scale: 1).resizable().scaledToFill()
                case nil: EmptyView()
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .onHover { hovered = $0; if !$0 { motion = nil } }
            .onDisappear { hovered = false; motion = nil }
            .task(id: item) {
                let thumbnail = await Self.thumbnail(item)
                if !Task.isCancelled { image = thumbnail }
            }
            .task(id: hovered && !reduceMotion ? item : nil) {
                motion = nil
                guard hovered, !reduceMotion else { return }
                do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
                if item.kind == .builtIn { motion = .aurora; return }
                for case let file? in [item.kind == .video ? item.file : nil, item.preview] {
                    guard await Self.key(file) != nil else { continue }
                    guard !Task.isCancelled else { return }
                    if Self.video(file) {
                        guard let movie = await Self.movie(file) else { continue }
                        if !Task.isCancelled { motion = .movie(movie) }
                    } else {
                        await Self.animate({ CGImageSourceCreateWithURL(file as CFURL, nil) }) { frame in
                            if !Task.isCancelled { motion = .frame(frame) }
                        }
                    }
                    return
                }
            }
    }

    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func clearCache() {
        cache.removeAllObjects()
    }

    nonisolated static func video(_ file: URL) -> Bool {
        WallpaperItem.videoExtensions.contains(file.pathExtension.lowercased())
    }

    nonisolated static func movieScale(_ size: CGSize) -> CGFloat {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return 1 }
        // Fill the card even for portrait video, but bound extreme aspect ratios.
        return min(1, 1080 / max(size.width, size.height), max(600 / size.width, 320 / size.height))
    }

    static func movie(_ file: URL) async -> AVPlayerItem? {
        let asset = wallpaperVideoAsset(file)
        guard (try? await WallpaperVideo.canDecode(asset)) == true, !Task.isCancelled else { return nil }
        let item = AVPlayerItem(asset: asset)
        // Local files ignore preferredMaximumResolution. Scale the composited output instead.
        if let composition = try? await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset) {
            let scale = movieScale(composition.renderSize)
            if scale < 1 {
                composition.renderScale = Float(scale)
                item.videoComposition = composition
            }
        }
        return item
    }

    nonisolated private static func key(_ file: URL) async -> String? {
        var info = stat()
        guard file.isFileURL, file.resolvingSymlinksInPath().path == file.path,
              lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              video(file) || (info.st_size <= 64 << 20 &&
                ["png", "apng", "jpg", "jpeg", "gif", "webp", "heic", "avif"].contains(file.pathExtension.lowercased()))
        else { return nil }
        return "\(info.st_ino)-\(info.st_size)-\(info.st_mtimespec.tv_sec)-\(info.st_mtimespec.tv_nsec)-\(file.path)"
    }

    static func thumbnail(_ item: WallpaperItem) async -> CGImage? {
        for case let file? in [item.preview, item.kind == .video ? item.file : nil] {
            guard let key = await key(file), !Task.isCancelled else { continue }
            if let image = cache.object(forKey: key as NSString) { return image }
            if let image = await load(file), !Task.isCancelled {
                cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
                return image
            }
        }
        return nil
    }

    nonisolated private static func load(_ file: URL) async -> CGImage? {
        if video(file) {
            let generator = AVAssetImageGenerator(asset: wallpaperVideoAsset(file))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 600, height: 1080)
            return try? await generator.image(at: .zero).image
        }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return frame(source, 0)
    }

    nonisolated private static func frame(_ source: CGImageSource, _ index: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 600,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    nonisolated static func animate(_ open: @Sendable () -> CGImageSource?,
                                    show: @MainActor @Sendable (CGImage) -> Void) async {
        guard let source = open() else { return }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return }
        // Reuse a bounded prefix of the animation only for the duration of this hover.
        var frames: [(CGImage, Double)] = []
        var remaining = 16 * 1024 * 1024
        var index = 0
        while !Task.isCancelled {
            let image: CGImage, delay: Double
            if index < frames.count {
                (image, delay) = frames[index]
            } else {
                guard let decoded = frame(source, index) else { return }
                image = decoded
                let info = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
                let timing = (info?["{GIF}"] ?? info?["{PNG}"] ?? info?["{WebP}"]) as? [String: Any]
                delay = (timing?["UnclampedDelayTime"] ?? timing?["DelayTime"]) as? Double ?? 0.1
                let cost = image.bytesPerRow * image.height
                if frames.count == index, index < 300, cost <= remaining {
                    frames.append((image, delay))
                    remaining -= cost
                }
            }
            await show(image)
            do { try await Task.sleep(for: .seconds(max(1.0 / 30, min(delay, 10)))) } catch { return }
            index = (index + 1) % count
        }
    }
}

private struct WallpaperPreviewMovie: NSViewRepresentable {
    let item: AVPlayerItem

    func makeCoordinator() -> WallpaperVideoQueue { WallpaperVideoQueue(item: item) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let player = context.coordinator.player
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        view.wantsLayer = true
        context.coordinator.rate = 1
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: WallpaperVideoQueue) {
        coordinator.stop()
        (view.layer as? AVPlayerLayer)?.player = nil
    }
}
