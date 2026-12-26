import Foundation

struct CloudMusicLyricLine: Equatable, Sendable {
    let time: TimeInterval
    let text: String
    let translation: String?
}

struct CloudMusicLyrics: Equatable, Sendable {
    static let empty = CloudMusicLyrics(lines: [], instrumental: false)

    let lines: [CloudMusicLyricLine]
    let instrumental: Bool

    var isEmpty: Bool { lines.isEmpty }

    func activeLine(at time: TimeInterval) -> CloudMusicLyricLine? {
        guard !lines.isEmpty, time.isFinite else { return nil }
        // Slight visual lead keeps the subtitle crisp against audio output latency.
        let target = max(0, time) + 0.15
        var low = 0
        var high = lines.count - 1
        var best = -1
        while low <= high {
            let mid = low + (high - low) / 2
            if lines[mid].time <= target {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best >= 0 ? lines[best] : nil
    }

    static func parse(lrc: String?, tlyric: String? = nil, nolyric: Bool = false) -> CloudMusicLyrics {
        if nolyric { return CloudMusicLyrics(lines: [], instrumental: true) }
        let primary = parseTimedEntries(lrc ?? "")
        guard !primary.isEmpty else {
            let text = (lrc ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isInstrumental = text.contains("纯音乐")
            return CloudMusicLyrics(lines: [], instrumental: isInstrumental)
        }
        let isInstrumental = primary.count == 1 && primary[0].text.contains("纯音乐")
        if isInstrumental { return CloudMusicLyrics(lines: [], instrumental: true) }

        let translations = parseTimedEntries(tlyric ?? "")
        guard !translations.isEmpty else {
            return CloudMusicLyrics(
                lines: primary.map { CloudMusicLyricLine(time: $0.time, text: $0.text, translation: nil) },
                instrumental: false
            )
        }

        // Align translation lines to the closest original line within 80 ms.
        var matched = [Int: String]()
        var cursor = 0
        for item in translations {
            while cursor + 1 < primary.count && primary[cursor + 1].time <= item.time + 0.08 {
                if abs(primary[cursor + 1].time - item.time) <= abs(primary[cursor].time - item.time) {
                    cursor += 1
                } else {
                    break
                }
            }
            var bestIndex: Int?
            var bestDiff = 0.081
            for candidate in max(0, cursor - 1)...min(primary.count - 1, cursor + 1) {
                let diff = abs(primary[candidate].time - item.time)
                if diff < bestDiff {
                    bestDiff = diff
                    bestIndex = candidate
                }
            }
            if let index = bestIndex, matched[index] == nil,
               item.text.caseInsensitiveCompare(primary[index].text) != .orderedSame {
                matched[index] = item.text
            }
        }

        let merged = primary.enumerated().map { index, entry in
            CloudMusicLyricLine(time: entry.time, text: entry.text, translation: matched[index])
        }
        return CloudMusicLyrics(lines: merged, instrumental: false)
    }

    private struct TimedEntry {
        let time: TimeInterval
        let text: String
        let order: Int
    }

    private static func parseTimedEntries(_ raw: String) -> [TimedEntry] {
        guard !raw.isEmpty else { return [] }
        var offsetSeconds: TimeInterval = 0
        var entries: [TimedEntry] = []
        var order = 0

        for rawLine in raw.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            // Newer NetEase responses sometimes include JSON credit lines like {"t":0,"c":[...]}.
            if line.hasPrefix("{") && line.hasSuffix("}") { continue }

            if let offset = parseOffset(line) {
                offsetSeconds = offset
                continue
            }

            var timestamps: [TimeInterval] = []
            var cursor = line.startIndex
            while cursor < line.endIndex && line[cursor] == "[" {
                guard let close = line[cursor...].firstIndex(of: "]") else { break }
                let inside = line[line.index(after: cursor)..<close]
                if let seconds = parseTimestamp(inside) {
                    timestamps.append(seconds)
                    cursor = line.index(after: close)
                } else {
                    // Metadata tag such as [ar:...] or [by:...]; stop scanning tags on this line.
                    break
                }
            }
            guard !timestamps.isEmpty else { continue }
            let text = line[cursor...].trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            for ts in timestamps {
                let adjusted = max(0, ts - offsetSeconds)
                entries.append(TimedEntry(time: adjusted, text: text, order: order))
                order += 1
            }
        }

        entries.sort { lhs, rhs in
            if lhs.time != rhs.time { return lhs.time < rhs.time }
            return lhs.order < rhs.order
        }
        return entries
    }

    private static func parseOffset(_ line: String) -> TimeInterval? {
        guard line.lowercased().hasPrefix("[offset:"), line.hasSuffix("]") else { return nil }
        let start = line.index(line.startIndex, offsetBy: 8)
        let end = line.index(before: line.endIndex)
        guard start < end, let ms = Double(line[start..<end].trimmingCharacters(in: .whitespaces)),
              ms.isFinite else { return nil }
        return ms / 1000
    }

    private static func parseTimestamp(_ raw: Substring) -> TimeInterval? {
        // Supports mm:ss, mm:ss.xx, mm:ss.xxx, mm:ss:xx
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        guard let minutes = Double(parts[0]), minutes >= 0, minutes.isFinite,
              parts[0].allSatisfy(\.isASCII) else { return nil }

        let seconds: Double
        if parts.count == 3 {
            guard let whole = Double(parts[1]), let frac = Double(parts[2]),
                  whole >= 0, frac >= 0, parts[1].allSatisfy(\.isASCII), parts[2].allSatisfy(\.isASCII),
                  !parts[2].isEmpty, parts[2].count <= 4 else { return nil }
            seconds = whole + frac / pow(10, Double(parts[2].count))
        } else {
            let secParts = parts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard secParts.count == 1 || secParts.count == 2 else { return nil }
            guard let whole = Double(secParts[0]), whole >= 0, secParts[0].allSatisfy(\.isASCII) else { return nil }
            if secParts.count == 2 {
                guard !secParts[1].isEmpty, secParts[1].count <= 4,
                      let frac = Double(secParts[1]), frac >= 0, secParts[1].allSatisfy(\.isASCII) else { return nil }
                seconds = whole + frac / pow(10, Double(secParts[1].count))
            } else {
                seconds = whole
            }
        }
        return minutes * 60 + seconds
    }
}
