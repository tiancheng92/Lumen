import Foundation

@MainActor func testExchangeRates() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try Store(directory: directory)
    let sample = """
        <Envelope xmlns="http://www.ecb.int/vocabulary/2002-08-01/eurofxref">
          <Cube><Cube time="2025-01-02">
            <Cube currency="USD" rate="1.25"/><Cube currency="JPY" rate="150"/>
          </Cube></Cube>
        </Envelope>
        """
    let start = Date.now
    let service = ExchangeRates(store: store) { (Data(sample.utf8), "Thu, 02 Jan 2025 14:56:17 GMT") }
    let usd = try await service.quote(amount: 200, from: "usd", to: "JPY")
    precondition(usd.value == 24_000 && usd.date == "2025-01-02" && !usd.cached)
    precondition(usd.modifiedAt?.ISO8601Format() == "2025-01-02T14:56:17Z" && (start...Date.now).contains(usd.fetchedAt))
    let restored = ExchangeRates(store: try Store(directory: directory)) { preconditionFailure("Unexpired rate table") }
    let eur = try await restored.quote(amount: 300, from: "JPY", to: "EUR")
    precondition(eur.value == 2 && !eur.cached)
    precondition(eur.modifiedAt == usd.modifiedAt && eur.fetchedAt == usd.fetchedAt)
    try await testCalculator(store)
    do {
        _ = try await restored.quote(amount: 1, from: "EUR", to: "XYZ")
        preconditionFailure("Unknown currency")
    } catch is LumenError {}

    let raw = try store.get("exchange_rate_cache")
    var stale = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
    let earlier = Date.now.addingTimeInterval(-7200)
    stale["fetchedAt"] = earlier.timeIntervalSinceReferenceDate
    let saved = String(decoding: try JSONSerialization.data(withJSONObject: stale), as: UTF8.self)
    try store.set("exchange_rate_cache", saved)
    let offline = ExchangeRates(store: store) { throw URLError(.notConnectedToInternet) }
    let fallback = try await offline.quote(amount: 1, from: "EUR", to: "USD")
    precondition(fallback.cached && fallback.value == 1.25 && fallback.date == usd.date)
    precondition(fallback.modifiedAt == usd.modifiedAt && abs(fallback.fetchedAt.timeIntervalSince(earlier)) < 0.001)
    let invalid = ExchangeRates(store: store) { (Data(sample.replacingOccurrences(of: "150", with: "0").utf8), nil) }
    let previous = try await invalid.quote(amount: 1, from: "EUR", to: "JPY")
    let after = try store.get("exchange_rate_cache")
    precondition(previous.cached && previous.value == 150 && saved == after)
    let cancelled = Task { try await offline.quote(amount: 1, from: "EUR", to: "JPY") }
    cancelled.cancel()
    do {
        _ = try await cancelled.value
        preconditionFailure("A canceled lookup must not display a stale quote")
    } catch is CancellationError {}
    for header in [nil, "Thu, 32 Jan 2025 14:56:17 GMT", "Thu, 02 Jan 2025 14:56:17 PST"] {
        try store.set("exchange_rate_cache", "")
        let unknownTime = ExchangeRates(store: store) { (Data(sample.utf8), header) }
        let quote = try await unknownTime.quote(amount: 1, from: "EUR", to: "JPY")
        precondition(quote.modifiedAt == nil && quote.value == 150)
    }
    print("ECB cross rates, SQLite cache, offline fallback and cancellation OK")
}
