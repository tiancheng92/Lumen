import SwiftUI

struct WeatherReading: Codable, Sendable {
    let query: String
    let place: WidgetWeatherService.Place
    let temperature: Double
    let high: Double
    let low: Double
    let code: Int
    let daylight: Bool
    let updatedAt: Date

    var city: String { place.name }
    var location: String { [city, place.admin1, place.country].compactMap { $0 }.joined(separator: " · ") }
    var valid: Bool {
        !city.isEmpty && !query.isEmpty && updatedAt <= Date.now && place.valid &&
        low <= high && [low, high, temperature].allSatisfy { (-120...100).contains($0) }
    }

    func matches(_ input: String) -> Bool {
        query == input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func updateLabel(now: Date = .now, calendar: Calendar = .current) -> String {
        func part(_ unit: Calendar.Component) -> Int { calendar.component(unit, from: updatedAt) }
        let time = String(format: "%02d:%02d", part(.hour), part(.minute))
        if calendar.isDate(updatedAt, inSameDayAs: now) { return "更新 " + time }
        return String(format: "%02d/%02d ", part(.month), part(.day)) + time
    }

    static let example = Self(query: "上海", place: .shanghai, temperature: 24, high: 27,
                              low: 18, code: 2, daylight: true, updatedAt: .distantPast)

    static func degrees(_ celsius: Double, fahrenheit: Bool) -> Int {
        Int((fahrenheit ? celsius * 1.8 + 32 : celsius).rounded())
    }

    // WMO interpretation codes used by Open-Meteo.
    var condition: (label: String, symbol: String) {
        switch code {
        case 0: ("晴", daylight ? "sun.max.fill" : "moon.stars.fill")
        case 1, 2: (code == 1 ? "晴间多云" : "多云", daylight ? "cloud.sun.fill" : "cloud.moon.fill")
        case 3: ("阴", "cloud.fill")
        case 45, 48: ("雾", "cloud.fog.fill")
        case 51, 53, 55: ("毛毛雨", "cloud.drizzle.fill")
        case 56, 57, 66, 67: ("冻雨", "cloud.sleet.fill")
        case 61: ("小雨", "cloud.drizzle.fill")
        case 63: ("中雨", "cloud.rain.fill")
        case 65: ("大雨", "cloud.heavyrain.fill")
        case 71, 73, 75, 77: ("降雪", "cloud.snow.fill")
        case 80...82: ("阵雨", "cloud.rain.fill")
        case 85, 86: ("阵雪", "cloud.snow.fill")
        case 95: ("雷雨", "cloud.bolt.rain.fill")
        case 96, 99: ("雷暴冰雹", "cloud.hail.fill")
        default: ("未知天气", "questionmark.circle")
        }
    }
}

actor WidgetWeatherService {
    enum Failure: String, Error {
        case empty = "请设置城市"
        case missing = "未找到城市"
        case offline = "网络不可用"
        case timeout = "天气请求超时"
        case unavailable = "天气暂不可用"
    }

    struct Snapshot: Sendable {
        let result: Result<WeatherReading, Failure>
        let expires: ContinuousClock.Instant
    }

    struct Place: Codable, Sendable {
        let name: String
        let latitude: Double
        let longitude: Double
        let country: String?
        let admin1: String?
        let feature_code: String?
        static let shanghai = Self(name: "上海", latitude: 31.2304, longitude: 121.4737,
                                   country: "中国", admin1: nil, feature_code: nil)
        var valid: Bool { (-90...90).contains(latitude) && (-180...180).contains(longitude) }
    }

    private struct Locations: Decodable { let results: [Place]? }
    private struct Forecast: Decodable {
        struct Current: Decodable {
            let temperature_2m: Double
            let weather_code: Int
            let is_day: Int
        }
        struct Daily: Decodable {
            let temperature_2m_max: [Double]
            let temperature_2m_min: [Double]
        }
        let current: Current
        let daily: Daily
    }

    static let shared = WidgetWeatherService()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config)
    }()
    private let fetch: @Sendable (URL) async throws -> Data
    private var cache: [String: Snapshot] = [:]
    private var pending: [String: Task<Snapshot, Never>] = [:]

    init(fetch: @escaping @Sendable (URL) async throws -> Data = { url in
        let (data, response) = try await WidgetWeatherService.session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.unavailable }
        return data
    }) {
        self.fetch = fetch
    }

    // Cache one Celsius reading per city. Concurrent views share a single in-flight request.
    func load(_ city: String, cached: WeatherReading? = nil, retry: Bool = false) async -> Snapshot {
        let name = city.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = name.lowercased()
        let saved = cached?.matches(name) == true ? cached : nil
        if !retry, let hit = cache[key], hit.expires > .now { return hit }
        if let task = pending[key] { return await task.value }
        let lifetime: TimeInterval = 600
        if !retry, let saved {
            let remaining = saved.updatedAt.addingTimeInterval(lifetime).timeIntervalSinceNow
            if remaining > 0, remaining <= lifetime {
                return Snapshot(result: .success(saved), expires: .now + .seconds(remaining))
            }
        }
        let task = Task<Snapshot, Never> {
            do {
                let reading = try await self.reading(name, place: saved?.place)
                return Snapshot(result: .success(reading), expires: .now + .seconds(lifetime))
            } catch {
                let failure: Failure = switch (error as? URLError)?.code {
                case .notConnectedToInternet: .offline
                case .timedOut: .timeout
                default: error as? Failure ?? .unavailable
                }
                return Snapshot(result: .failure(failure), expires: .now + .seconds(30))
            }
        }
        pending[key] = task
        let entry = await task.value
        pending[key] = nil
        cache = cache.filter { $0.value.expires > .now }
        if cache.count >= 32, let oldest = cache.min(by: { $0.value.expires < $1.value.expires }) {
            cache[oldest.key] = nil
        }
        cache[key] = entry
        return entry
    }

    private func place(_ name: String) async throws -> Place {
        guard !name.isEmpty else { throw Failure.empty }
        if ["上海", "上海市", "shanghai"].contains(name.lowercased()) {
            return .shanghai
        }
        var queries = [name]
        if name.contains(/\p{Han}/) {
            let base = name.hasSuffix("市") ? String(name.dropLast()) : name
            queries.append(name == base ? base + "市" : base)
            if let traditional = base.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false),
               !queries.contains(traditional) { queries.append(traditional) }
        }
        var fallback: Place?
        for query in queries where !query.isEmpty {
            var url = URL(string: "https://geocoding-api.open-meteo.com/v1/search")!
            url.append(queryItems: [.init(name: "name", value: query), .init(name: "count", value: "5"),
                                    .init(name: "language", value: "zh"), .init(name: "format", value: "json")])
            let data = try await fetch(url)
            let places = try JSONDecoder().decode(Locations.self, from: data).results ?? []
            // A namesake village may precede a city listed under another Chinese spelling.
            if let first = places.first(where: { $0.feature_code?.hasPrefix("PPL") != false }) {
                if first.feature_code != "PPL" || queries.count == 1 { return first }
                if fallback == nil { fallback = first }
            }
        }
        guard let fallback else { throw Failure.missing }
        return fallback
    }

    private func reading(_ name: String, place saved: Place?) async throws -> WeatherReading {
        let city: Place
        if let saved { city = saved } else { city = try await place(name) }
        guard city.valid else { throw Failure.unavailable }
        var url = URL(string: "https://api.open-meteo.com/v1/forecast")!
        url.append(queryItems: [
            .init(name: "latitude", value: String(city.latitude)), .init(name: "longitude", value: String(city.longitude)),
            .init(name: "current", value: "temperature_2m,weather_code,is_day"),
            .init(name: "daily", value: "temperature_2m_max,temperature_2m_min"),
            .init(name: "timezone", value: "auto"), .init(name: "forecast_days", value: "1")
        ])
        let data = try await fetch(url)
        let weather = try JSONDecoder().decode(Forecast.self, from: data)
        let now = weather.current
        guard let high = weather.daily.temperature_2m_max.first, let low = weather.daily.temperature_2m_min.first else {
            throw Failure.unavailable
        }
        let result = WeatherReading(query: name.lowercased(), place: city, temperature: now.temperature_2m,
                                    high: high, low: low, code: now.weather_code, daylight: now.is_day == 1, updatedAt: .now)
        guard result.valid else { throw Failure.unavailable }
        return result
    }
}

struct WeatherWidget: View {
    let widgets: Widgets
    let preview: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var failure: (city: String, error: WidgetWeatherService.Failure)?
    @State private var retry = 0
    private var city: String { widgets.layout.city }
    private var fahrenheit: Bool { widgets.layout.fahrenheit }

    var body: some View {
        GeometryReader { area in
            let compact = area.size.width < 180
            let error = failure?.city == city ? failure?.error : nil
            Group {
                if preview {
                    weather(.example, compact: compact)
                } else if let report = widgets.weather {
                    weather(report, compact: compact, error: error)
                } else if let error {
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 10.5))
                                Text(error.rawValue)
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundStyle(LumenStyle.amber)
                            Text(city).font(.system(size: 11)).foregroundStyle(LumenStyle.secondary)
                        }.lineLimit(1)
                        Spacer(minLength: 0)
                        Button(action: retryNow) {
                            Label("重试", systemImage: "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(LumenStyle.accent)
                                .padding(.horizontal, 7).frame(minHeight: 26)
                                .background(LumenStyle.accent.opacity(0.12), in: Capsule())
                        }.buttonStyle(.plain).fixedSize().focusable(false)
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在获取天气…").font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
                    }
                }
            }
            .frame(width: area.size.width, height: area.size.height, alignment: .center)
        }
        .widgetRow()
        .searchTask(id: "\(preview)-\(retry)-\(city)") {
            guard !preview else { return }
            let requested = city
            var force = retry > 0 && failure?.city == requested
            failure = nil
            while !Task.isCancelled, requested == city {
                let entry = await widgets.refreshWeather(retry: force)
                guard !Task.isCancelled, requested == city else { return }
                force = false
                switch entry.result {
                case .success: failure = nil
                case .failure(let error):
                    failure = (requested, error)
                    if error == .empty || error == .missing { return }
                }
                do { try await ContinuousClock().sleep(until: entry.expires) } catch { return }
            }
        }
    }

    private func retryNow() { retry += 1 }

    private func weather(_ report: WeatherReading, compact: Bool, error: WidgetWeatherService.Failure? = nil) -> some View {
        func degrees(_ value: Double) -> String { "\(WeatherReading.degrees(value, fahrenheit: fahrenheit))°" }
        let condition = report.condition
        let temperature = Text(degrees(report.temperature) + (fahrenheit ? "F" : "")).monospacedDigit()
            .foregroundStyle(LumenStyle.ink)
            .contentTransition(.numericText())
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: report.temperature)
        let city = Text(report.city).fontWeight(.semibold).foregroundStyle(LumenStyle.ink)
        return VStack(spacing: 4) {
            HStack(spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        temperature.font(.system(size: compact ? 25 : 27, weight: .medium, design: .rounded))
                        city.font(.system(size: 12))
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        temperature.font(.system(size: 19, weight: .medium, design: .rounded))
                        city.font(.system(size: 11))
                    }.minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: condition.symbol).symbolRenderingMode(.multicolor)
                            .font(.system(size: compact ? 13 : 15)).accessibilityHidden(true)
                        Text(condition.label).font(.system(size: 12, weight: .medium)).foregroundStyle(LumenStyle.ink)
                    }
                    Text("↑\(degrees(report.high))  ↓\(degrees(report.low))")
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(LumenStyle.secondary)
                }.minimumScaleFactor(0.8).frame(maxWidth: compact ? 72 : 100, alignment: .trailing)
            }
            HStack(spacing: 4) {
                if preview {
                    Text("示例 · 天气")
                } else {
                    let time = Text(report.updateLabel()).minimumScaleFactor(0.78)
                    if let error {
                        Button(action: retryNow) {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.clockwise").font(.system(size: 9))
                                time
                            }.foregroundStyle(LumenStyle.amber).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).focusable(false)
                        .help("\(error.rawValue)，显示上次结果。点按重试")
                        .accessibilityLabel("天气刷新失败，\(report.updateLabel())，点按重试")
                    } else {
                        time
                    }
                }
                Spacer(minLength: 0)
                if !preview {
                    Link("Open-Meteo", destination: URL(string: "https://open-meteo.com/")!)
                        .foregroundStyle(LumenStyle.secondary)
                        .help("Open-Meteo 天气 · GeoNames 地名")
                }
            }.font(.system(size: 10.5)).foregroundStyle(LumenStyle.secondary)
        }
        .lineLimit(1)
        .help(preview ? "示例 · 天气" : "\(report.location) · \(fahrenheit ? "华氏度" : "摄氏度")")
    }
}
