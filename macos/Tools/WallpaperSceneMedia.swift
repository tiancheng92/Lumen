import AppKit
import ImageIO
import UniformTypeIdentifiers

@MainActor
enum WallpaperSceneMedia {
    private static var listeners = [UUID: (signal: AsyncStream<Void>.Continuation, progress: @MainActor () -> Bool)]()
    private static var observer: Task<Void, Never>?
    private static var loading: Task<Void, Never>?
    private static var timeline: Task<Void, Never>?
    private static var playing: NowPlayingSession?
    private static var status: [String: Any]?
    private static var artwork: Artwork?
    private static var previous: Artwork?

    // Each display needs one full snapshot, including when it joins mid-track.
    struct Delivery {
        private var state: Int?
        private var details: [String?] = []
        private var previousCover = ""

        mutating func payload(_ snapshot: [String: Any]) -> [String: Any] {
            let next = snapshot["state"] as? Int
            let fields = ["artURL", "title", "artist", "album", "albumArtist"].map { snapshot[$0] as? String }
            if state == next && details == fields {
                return snapshot.filter { $0.key == "position" || $0.key == "duration" }
            }
            var data = snapshot
            if !details.isEmpty && details[0] == fields[0] {
                data["thumbnail"] = nil
            } else {
                previousCover = details.first.flatMap { $0 } ?? ""
            }
            if snapshot["previousArtURL"] as? String != previousCover || next == 0 { data["previousArtURL"] = "" }
            details = fields
            state = next
            return data
        }
    }

    // One signed MediaRemote stream and one thumbnail pair for all active displays.
    static func observe(progress: @escaping @MainActor () -> Bool,
                        _ update: @MainActor ([String: Any]) -> Void) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        let (changes, listener) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        listeners[id] = (listener, progress)
        syncTimeline()
        if status != nil { listener.yield() }
        if observer == nil {
            observer = Task {
                await NowPlayingSession.observe { session in
                    if !Task.isCancelled { received(session) }
                }
                if !Task.isCancelled {
                    observer = nil
                    received(nil)
                }
            }
        }
        var delivery = Delivery()
        for await _ in changes {
            guard !Task.isCancelled else { break }
            if let status {
                let data = delivery.payload(status)
                if !data.isEmpty && (data["state"] != nil || progress()) { update(data) }
            }
        }
        listeners[id] = nil
        syncTimeline()
        if listeners.isEmpty {
            observer?.cancel()
            observer = nil
            loading?.cancel()
            loading = nil
            playing = nil
            status = nil
            artwork = nil
            previous = nil
        }
    }

    private static func received(_ session: NowPlayingSession?) {
        loading?.cancel()
        timeline?.cancel()
        timeline = nil
        playing = nil
        loading = Task {
            let next = await Task.detached(priority: .utility) { [artwork] in
                session?.artwork.flatMap { Artwork.make($0, reusing: artwork) }
            }.value
            guard !Task.isCancelled else { return }
            if next !== artwork {
                previous = session == nil ? nil : artwork
                artwork = next
            }
            if session == nil { previous = nil }
            var data = metadata(session)
            data["artURL"] = artwork?.file.path ?? ""
            data["previousArtURL"] = previous?.file.path ?? ""
            data["thumbnail"] = artwork?.thumbnail ?? ""
            if let artwork { data.merge(artwork.palette) { _, color in color } }
            status = data
            playing = session?.playing == true ? session : nil
            for listener in listeners.values { listener.signal.yield() }
            syncTimeline()
        }
    }

    // Track metadata independently of the one-second progress clock shared by all displays.
    static func syncTimeline(refresh: Bool = false) {
        if refresh, status != nil {
            for listener in listeners.values where listener.progress() { listener.signal.yield() }
        }
        guard let session = playing, session.duration > 0, listeners.values.contains(where: { $0.progress() }) else {
            timeline?.cancel()
            timeline = nil
            return
        }
        guard timeline == nil else { return }
        status?["position"] = position(session, now: .now)
        timeline = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled else { return }
                status?["position"] = position(session, now: .now)
                for listener in listeners.values where listener.progress() { listener.signal.yield() }
            }
        }
    }

    private static func position(_ session: NowPlayingSession, now: Date) -> Double {
        let delta = session.playing ? max(0, now.timeIntervalSince(session.timestamp)) * session.rate : 0
        let elapsed = max(0, session.elapsed + delta)
        return session.duration > 0 ? min(elapsed, session.duration) : session.elapsed
    }

    static func metadata(_ session: NowPlayingSession?, now: Date = .now) -> [String: Any] {
        guard let session else { return ["state": 0] }
        return ["state": session.playing ? 1 : 2, "title": String(session.title.prefix(2048)),
                "artist": String(session.artist.prefix(2048)), "album": String(session.album.prefix(2048)),
                "albumArtist": String(session.artist.prefix(2048)), "position": position(session, now: now), "duration": session.duration]
    }

    private final class Artwork: Sendable {
        let image: CGImage
        let file: URL
        let thumbnail: String
        let palette: [String: [Double]]

        private init(image: CGImage, file: URL, thumbnail: String, palette: [String: [Double]]) {
            self.image = image
            self.file = file
            self.thumbnail = thumbnail
            self.palette = palette
        }

        deinit { try? FileManager.default.removeItem(at: file) }

        static func make(_ image: CGImage, reusing last: Artwork?) -> Artwork? {
            if last?.image === image { return last }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            let thumbnail = "data:image/png;base64," + data.base64EncodedString()
            let file = FileManager.default.temporaryDirectory.appending(path: "lumen-cover-\(UUID()).png")
            do { try data.write(to: file, options: .withoutOverwriting) } catch { return nil }
            return Artwork(image: image, file: file, thumbnail: thumbnail, palette: colors(image))
        }

        private static func colors(_ image: CGImage) -> [String: [Double]] {
            // Sample three bands of the cover and pick legible text against the center band.
            var pixels = [UInt8](repeating: 0, count: 12)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: &pixels, width: 3, height: 1, bitsPerComponent: 8, bytesPerRow: 12,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return [:] }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 3, height: 1))
            func rgb(_ start: Int) -> [Double] { pixels[start..<(start + 3)].map { Double($0) / 255 } }
            let primary = rgb(4)
            let light = primary[0] * 0.2126 + primary[1] * 0.7152 + primary[2] * 0.0722
            return ["primaryColor": primary, "secondaryColor": rgb(0), "tertiaryColor": rgb(8),
                    "textColor": Array(repeating: light > 0.5 ? 0.0 : 1.0, count: 3),
                    "highContrastColor": Array(repeating: light > 0.35 ? 0.0 : 1.0, count: 3)]
        }
    }
}
