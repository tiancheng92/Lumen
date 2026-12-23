import Foundation

private actor WeatherFixture {
    private(set) var urls = [URL]()
    private var offline: Bool

    init(offline: Bool = false) { self.offline = offline }

    func fetch(_ url: URL) async throws -> Data {
        urls.append(url)
        if offline {
            offline = false
            throw URLError(.notConnectedToInternet)
        }
        let args = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ key: String) -> String? { args.first(where: { $0.name == key })?.value }
        precondition(url.scheme == "https")
        if url.host == "geocoding-api.open-meteo.com" {
            precondition(value("language") == "zh")
            guard value("name") == "厦门市" else { return Data("{}".utf8) }
            return Data(#"{"results":[{"name":"厦门市","latitude":24.48,"longitude":118.09,"country":"中国","feature_code":"PPLA2"}]}"#.utf8)
        }
        precondition(url.host == "api.open-meteo.com" && value("forecast_days") == "1")
        precondition(value("timezone") == "auto" && value("current")?.contains("is_day") == true)
        precondition(value("daily") == "temperature_2m_max,temperature_2m_min")
        try await Task.sleep(for: .milliseconds(5))
        return Data(#"{"current":{"temperature_2m":1.5,"weather_code":0,"is_day":0},"daily":{"temperature_2m_max":[9.2],"temperature_2m_min":[-0.9]}}"#.utf8)
    }
}

func testWeatherWidget() async throws {
    let api = WeatherFixture()
    let service = WidgetWeatherService { try await api.fetch($0) }
    async let first = service.load(" 上海 ")
    async let second = service.load("上海")
    let (a, b) = await (first, second)
    let reading = try a.result.get()
    precondition(a.expires == b.expires && a.expires > ContinuousClock.now + .seconds(500))
    precondition(reading.city == "上海" && reading.high == 9.2 && reading.low == -0.9)
    precondition(reading.condition.symbol == "moon.stars.fill" && reading.condition.label == "晴")
    precondition(WeatherReading.degrees(reading.temperature, fahrenheit: false) == 2)
    precondition(WeatherReading.degrees(reading.temperature, fahrenheit: true) == 35)
    precondition(WeatherReading.degrees(reading.low, fahrenheit: false) == -1)
    _ = await service.load("上海")
    let direct = await api.urls
    precondition(direct.count == 1 && direct[0].host == "api.open-meteo.com")

    let geocoded = try await service.load("厦门").result.get()
    let requests = await api.urls
    precondition(geocoded.city == "厦门市" && geocoded.location.contains("中国"))
    precondition(requests.count == 4 && requests.last?.query?.contains("latitude=24.48") == true)
    guard case .failure(.empty) = await service.load("   ").result,
          case .failure(.missing) = await service.load("NoSuchCity&count=99").result else {
        preconditionFailure("Missing city must not display default weather")
    }
    let last = await api.urls.last!
    let args = URLComponents(url: last, resolvingAgainstBaseURL: false)!.queryItems!
    precondition(args.first(where: { $0.name == "name" })?.value == "NoSuchCity&count=99")

    let offline = WeatherFixture(offline: true)
    let retry = WidgetWeatherService { try await offline.fetch($0) }
    guard case .failure(.offline) = await retry.load("上海").result,
          case .failure(.offline) = await retry.load("上海").result else {
        preconditionFailure("Offline errors should be visible and short-lived")
    }
    let recovered = try await retry.load("上海", retry: true).result.get()
    let attempts = await offline.urls.count
    precondition(attempts == 2 && recovered.temperature == reading.temperature)
    for (code, expected) in [(URLError.Code.timedOut, WidgetWeatherService.Failure.timeout),
                             (.cannotConnectToHost, .unavailable)] {
        let failed = WidgetWeatherService { _ in throw URLError(code) }
        guard case .failure(let error) = await failed.load("上海").result, error == expected else {
            preconditionFailure("A timeout or unreachable service does not imply the Mac is offline")
        }
    }
    let malformed = WidgetWeatherService { _ in Data(#"{"daily":{}}"#.utf8) }
    guard case .failure(.unavailable) = await malformed.load("上海").result else {
        preconditionFailure("Incomplete weather data cannot be treated as zero degrees")
    }
    try await testWeatherCache(service: service, reading: geocoded)
    print("Weather geocoding, conditions, units, cache and offline recovery OK")
}

@MainActor private func testWeatherCache(service: WidgetWeatherService, reading: WeatherReading) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir)
    let widgets = try Widgets(store: store)
    try widgets.save { $0.city = "厦门" }
    _ = await widgets.refreshWeather(using: service)
    let restored = try Widgets(store: Store(directory: dir))
    precondition(restored.weather?.city == "厦门市" && restored.weather?.updatedAt == reading.updatedAt)
    let offline = WeatherFixture(offline: true)
    let fresh = WidgetWeatherService { try await offline.fetch($0) }
    try restored.save { $0.fahrenheit = true }
    _ = await restored.refreshWeather(using: fresh)
    let requests = await offline.urls
    precondition(requests.isEmpty)
    try restored.save { $0.city = "上海" }
    precondition(restored.weather == nil)
    try restored.save { $0.city = "厦门" }

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let past = Date(timeIntervalSince1970: 3660)
    let old = WeatherReading(query: reading.query, place: reading.place, temperature: 0, high: 1, low: -1,
                             code: 0, daylight: false, updatedAt: past)
    precondition(old.updateLabel(now: past, calendar: calendar) == "更新 01:01")
    precondition(old.updateLabel(now: past + 86400, calendar: calendar) == "01/01 01:01")
    let raw = String(decoding: try JSONEncoder().encode(old), as: UTF8.self)
    try store.set("weather_cache", raw)
    let stale = try Widgets(store: store)
    precondition(stale.weather?.updatedAt == past)
    guard case .failure(.offline) = await stale.refreshWeather(using: fresh).result else { preconditionFailure() }
    let after = try store.get("weather_cache")
    precondition(after == raw && stale.weather?.temperature == 0)
    _ = await stale.refreshWeather(using: fresh, retry: true)
    let urls = await offline.urls
    precondition(urls.count == 2 && urls.allSatisfy { $0.host == "api.open-meteo.com" })
    let updated = try Widgets(store: Store(directory: dir))
    precondition(updated.weather?.temperature == reading.temperature && updated.weather!.updatedAt > past)
    try store.set("weather_cache", "invalid")
    let damaged = try Widgets(store: store)
    precondition(damaged.weather == nil && damaged.layout.visible)
}
