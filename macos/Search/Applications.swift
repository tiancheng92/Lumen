import CoreServices
import AppKit

struct AppEntry: Codable, Sendable, Equatable {
    let path: String
    let title: String
    let aliases: [String]
}

struct AppSearchOptions: Equatable {
    let aliases: [String]
    var searchable: Bool

    init(aliases: String = "", searchable: Bool = true) {
        var seen = Set<String>()
        self.aliases = aliases.split { $0 == "," || $0 == "，" || $0.isNewline }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        self.searchable = searchable
    }
}

enum Applications {
    @MainActor private static let icons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    @MainActor static func icon(for path: String, fileRevision: UInt? = nil) -> NSImage {
        // File replacements can change the icon without changing the path.
        let key = (fileRevision.map { "\($0):\(path)" } ?? path) as NSString
        if let icon = icons.object(forKey: key) { return icon }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icons.setObject(icon, forKey: key)
        return icon
    }

    @MainActor static func icon(bundleID: String) -> NSImage? {
        let key = "bundle:\(bundleID)" as NSString
        if let icon = icons.object(forKey: key) { return icon }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let image = icon(for: url.path)
        icons.setObject(image, forKey: key)
        return image
    }

    @MainActor static func invalidateIcons() { icons.removeAllObjects() }

    final class Watcher {
        private let stream: FSEventStreamRef

        @MainActor private final class Handler {
            let change: () -> Void
            init(_ change: @escaping () -> Void) { self.change = change }
        }

        @MainActor init?(roots: [String], change: @escaping () -> Void) {
            let handler = Handler(change)
            var context = FSEventStreamContext()
            context.info = Unmanaged.passUnretained(handler).toOpaque()
            context.retain = { _ = Unmanaged<Handler>.fromOpaque($0!).retain(); return $0 }
            context.release = { Unmanaged<Handler>.fromOpaque($0!).release() }
            defer { withExtendedLifetime(handler) {} }
            guard let stream = FSEventStreamCreate(nil, { _, info, _, _, _, _ in
                let handler = Unmanaged<Handler>.fromOpaque(info!).takeUnretainedValue()
                MainActor.assumeIsolated { handler.change() }
            }, &context, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
               0.35, FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)) else { return nil }
            FSEventStreamSetDispatchQueue(stream, .main)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                return nil
            }
            self.stream = stream
        }

        deinit {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    static func scan(roots: [String]) -> [AppEntry] {
        var seen = Set<String>()
        var entries = [AppEntry]()
        let languages = Locale.preferredLanguages.map { Locale.Language(identifier: $0) }

        func add(_ url: URL) {
            // Bundle caches Info.plist across in-place updates of an application.
            guard let bundle = Bundle(url: url), let info = CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any],
                  bundle.executableURL != nil, info["LSBackgroundOnly"] as? Bool != true,
                  seen.insert(info["CFBundleIdentifier"] as? String ?? bundle.bundleURL.path).inserted else { return }

            let stem = url.deletingPathExtension().lastPathComponent
            func localized(_ key: String, fallback: String) -> String {
                if #available(macOS 15.4, *) {
                    return bundle.localizedString(forKey: key, value: fallback, table: "InfoPlist", localizations: languages)
                }
                return bundle.localizedInfoDictionary?[key] as? String ?? info[key] as? String ?? fallback
            }
            let name = localized("CFBundleName", fallback: info["CFBundleDisplayName"] as? String ?? stem)
            let title = localized("CFBundleDisplayName", fallback: name)
            var aliases = Set(info["CFBundleAlternateNames"] as? [String] ?? [])
            aliases.formUnion([stem, info["CFBundleName"] as? String, info["CFBundleDisplayName"] as? String].compactMap { $0 })
            let initials = stem.split(whereSeparator: \.isWhitespace).compactMap(\.first)
            if initials.count > 1 { aliases.insert(String(initials)) }
            if title.contains(/\p{Han}/), let latin = title.applyingTransform(.mandarinToLatin, reverse: false) {
                let words = latin.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                    .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                aliases.insert(words.joined())
                aliases.insert(String(words.compactMap(\.first)))
            }
            aliases.remove(title)
            aliases.remove("")
            entries.append(AppEntry(path: url.path, title: title, aliases: aliases.sorted()))
        }

        for path in roots {
            let root = URL(fileURLWithPath: path, isDirectory: true)
            if root.pathExtension.lowercased() == "app" {
                add(root)
                continue
            }
            // macOS marks the Safari symlink hidden, so skipping all hidden files would omit it.
            guard let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isAliasFileKey, .isSymbolicLinkKey],
                                                             options: .skipsPackageDescendants) else { continue }
            for case let url as URL in items {
                if url.lastPathComponent.hasPrefix(".") {
                    items.skipDescendants()
                    continue
                }
                if items.level >= 3 { items.skipDescendants() }
                let properties = try? url.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey])
                if properties?.isAliasFile == true, properties?.isSymbolicLink != true,
                   let target = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]),
                   target.pathExtension.lowercased() == "app" {
                    add(target)
                } else if url.pathExtension.lowercased() == "app" {
                    items.skipDescendants()
                    add(url)
                }
            }
        }
        return entries.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}
