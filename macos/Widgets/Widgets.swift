import SwiftUI

enum WidgetKind: String, CaseIterable, Codable, Identifiable {
    case schedule, nextEvent, weather, codex, playing, cpu, memory
    var id: Self { self }

    var title: String {
        switch self {
        case .schedule: "我的日程"
        case .nextEvent: "下个日程"
        case .weather: "天气"
        case .codex: "Codex 用量"
        case .playing: "正在播放"
        case .cpu: "CPU 占用最高的进程"
        case .memory: "内存占用最高的进程"
        }
    }

    var symbol: String {
        switch self {
        case .schedule: "calendar"
        case .nextEvent: "calendar.badge.clock"
        case .weather: "cloud.sun.fill"
        case .codex: "terminal.fill"
        case .playing: "play.circle.fill"
        case .cpu: "cpu"
        case .memory: "memorychip"
        }
    }

    var tint: Color {
        switch self {
        case .schedule, .nextEvent: LumenStyle.coral
        case .weather: LumenStyle.sky
        case .codex: LumenStyle.mint
        case .playing: Color(red: 0.71, green: 0.63, blue: 1)
        case .cpu: Color(red: 0.42, green: 0.85, blue: 0.62)
        case .memory: LumenStyle.amber
        }
    }
}

struct WidgetItem: Codable, Equatable, Identifiable {
    let kind: WidgetKind
    var size = Size.regular
    var id: WidgetKind { kind }

    enum Size: Int, Codable, CaseIterable {
        case small = 4, regular = 3, wide = 2
        var title: String {
            switch self {
            case .small: "小"
            case .regular: "中"
            case .wide: "大"
            }
        }
    }
}

struct WidgetLayout: Codable, Equatable {
    var visible = true
    var items = [WidgetItem(kind: .weather), WidgetItem(kind: .nextEvent), WidgetItem(kind: .playing)]
    var city = "上海"
    var fahrenheit = false

    var encoded: String {
        get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
    }

    mutating func move(_ kind: WidgetKind, to target: WidgetKind) {
        guard kind != target, let from = items.firstIndex(where: { $0.kind == kind }),
              let to = items.firstIndex(where: { $0.kind == target }) else { return }
        items.insert(items.remove(at: from), at: to)
    }

    var enabled: Set<WidgetKind> { visible ? Set(items.map(\.kind)) : [] }

    // The last screen has only one scroll position, even when several cards fit.
    var scrollStops: [WidgetKind] {
        var width = 0.0
        for index in items.indices.reversed() {
            width += 1 / Double(items[index].size.rawValue)
            if width > 1.001 { return items.prefix(index + 2).map(\.kind) }
        }
        return []
    }
}

extension WidgetLayout {
    init(from decoder: Decoder) throws {
        struct SavedItem: Decodable {
            let kind: String
            let size: WidgetItem.Size
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        visible = try values.decode(Bool.self, forKey: .visible)
        city = try values.decode(String.self, forKey: .city)
        fahrenheit = try values.decode(Bool.self, forKey: .fahrenheit)
        items = try values.decode([SavedItem].self, forKey: .items).compactMap { item in
            if item.kind == "focus" || item.kind == "notes" { return nil }
            guard let kind = WidgetKind(rawValue: item.kind) else {
                throw DecodingError.dataCorruptedError(forKey: .items, in: values, debugDescription: "未知小组件")
            }
            return WidgetItem(kind: kind, size: item.size)
        }
    }
}

@MainActor @Observable
final class Widgets {
    private let store: Store
    private(set) var layout: WidgetLayout
    let codex: CodexUsage
    private var cachedWeather: WeatherReading?
    @ObservationIgnored private(set) var startupAccess: Task<Void, Never>?
    @ObservationIgnored private var checkedAccess = false
    var error: String?

    init(store: Store) throws {
        self.store = store
        codex = try CodexUsage(store: store)
        let data = try store.get("widget_layout")
        if let saved = try? JSONDecoder().decode(WidgetLayout.self, from: Data(data.utf8)),
           Set(saved.items.map(\.kind)).count == saved.items.count, !saved.city.isEmpty {
            layout = saved
        } else {
            layout = WidgetLayout()
            layout.visible = false
            error = "小组件配置无效，已暂时隐藏。请在管理页重新设置。"
        }
        let weatherData = try store.get("weather_cache")
        if let saved = try? JSONDecoder().decode(WeatherReading.self, from: Data(weatherData.utf8)), saved.valid {
            cachedWeather = saved
        }
    }

    func checkStartupAccess(active: Bool,
                            calendar: @escaping @MainActor () async -> Void = { await AgendaAccess.shared.requestIfNeeded() },
                            media: @escaping @MainActor () async -> Void = { await NowPlayingWidget.requestAccessIfNeeded() }) {
        guard !checkedAccess else { return }
        guard active else {
            startupAccess?.cancel()
            startupAccess = nil
            return
        }
        guard startupAccess == nil else { return }
        startupAccess = Task { [weak self] in
            // Wait for the opening animation before asking the system for access.
            do { try await Task.sleep(for: .seconds(LumenStyle.openDuration)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            if !layout.enabled.isDisjoint(with: [.schedule, .nextEvent]) { await calendar() }
            guard !Task.isCancelled else { return }
            if layout.enabled.contains(.playing) { await media() }
            guard !Task.isCancelled else { return }
            checkedAccess = true
            startupAccess = nil
        }
    }

    var weather: WeatherReading? {
        guard let cachedWeather, cachedWeather.matches(layout.city) else { return nil }
        return cachedWeather
    }

    func refreshWeather(using service: WidgetWeatherService = .shared, retry: Bool = false) async -> WidgetWeatherService.Snapshot {
        let entry = await service.load(layout.city, cached: weather, retry: retry)
        // Finish saving after the panel closes, but ignore late responses for a previous city.
        if case .success(let reading) = entry.result, reading.matches(layout.city),
           cachedWeather?.updatedAt != reading.updatedAt || cachedWeather?.query != reading.query {
            cachedWeather = reading
            do { try store.set("weather_cache", String(decoding: JSONEncoder().encode(reading), as: UTF8.self)) }
            catch { self.error = "天气缓存保存失败：\(error.localizedDescription)" }
        }
        return entry
    }

    func save(_ change: (inout WidgetLayout) -> Void) throws {
        var next = layout
        change(&next)
        guard next != layout else { return }
        try store.set("widget_layout", next.encoded)
        layout = next
        error = nil
    }

    func update(_ change: (inout WidgetLayout) -> Void) {
        do { try save(change) }
        catch { self.error = error.localizedDescription }
    }
}

struct ProcessStat {
    let pid: Int
    let cpu: Double
    let kilobytes: Int
    let name: String
    let parentPID: Int?
    let startedAt: Date?

    init?(_ line: Substring, sampledAt: Date? = nil) {
        let nameIndex = sampledAt == nil ? 3 : 5
        let fields = line.split(maxSplits: nameIndex, whereSeparator: \.isWhitespace)
        guard fields.count == nameIndex + 1, let pid = Int(fields[0]), pid > 0, let cpu = Double(fields[1]),
              cpu.isFinite, cpu >= 0, let kb = Int(fields[2]), kb >= 0 else { return nil }
        self.pid = pid
        self.cpu = cpu
        kilobytes = kb
        name = fields[nameIndex].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        if let sampledAt {
            parentPID = Int(fields[3]).flatMap { $0 >= 0 ? $0 : nil }
            startedAt = Self.elapsed(fields[4]).map { sampledAt.addingTimeInterval(-$0) }
        } else {
            parentPID = nil
            startedAt = nil
        }
    }

    // macOS ps reports elapsed wall time as [[days-]hours:]minutes:seconds.
    private static func elapsed(_ text: Substring) -> TimeInterval? {
        let parts = text.split(omittingEmptySubsequences: false) { $0 == "-" || $0 == ":" }
        guard (2...4).contains(parts.count) else { return nil }
        var seconds = 0
        for (part, unit) in zip(parts.reversed(), [1, 60, 3600, 86400]) {
            guard let n = UInt32(part), unit == 86400 || n < (unit == 3600 ? 24 : 60) else { return nil }
            seconds += Int(n) * unit
        }
        return TimeInterval(seconds)
    }

    static func sample(includingDetails: Bool = false) async throws -> [ProcessStat] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        let columns = includingDetails ? "pid=,%cpu=,rss=,ppid=,etime=,comm=" : "pid=,%cpu=,rss=,comm="
        process.arguments = ["-A", "-c", "-o", columns]
        process.environment = ["LC_ALL": "C"]
        let (status, data, _) = try await process.capturedOutput(timeout: .seconds(3))
        guard status == 0 else { throw LumenError("无法读取进程") }
        let sampledAt = includingDetails ? Date() : nil
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap {
            ProcessStat($0, sampledAt: sampledAt)
        }
    }

    static func widgetLeaders(in sample: [Self]) -> [WidgetKind: [Self]] {
        func topThree(by higher: (Self, Self) -> Bool) -> [Self] {
            var top: [Self] = []
            for item in sample {
                let rank = top.firstIndex { higher(item, $0) } ?? top.endIndex
                guard rank < 3 else { continue }
                top.insert(item, at: rank)
                if top.count > 3 { top.removeLast() }
            }
            return top
        }
        return [.cpu: topThree { $0.cpu > $1.cpu }, .memory: topThree { $0.kilobytes > $1.kilobytes }]
    }

    static func sampleWidgetLeaders() async -> [WidgetKind: [Self]] {
        widgetLeaders(in: (try? await sample()) ?? [])
    }
}
