import Foundation

@MainActor final class ExchangeRates {
    struct Quote {
        let value: Double
        let date: String
        let cached: Bool
        let fetchedAt: Date
        let modifiedAt: Date?
    }

    private struct Table: Codable {
        let date: String
        let rates: [String: Double]
        let fetchedAt: Date
        let modifiedAt: Date?

        var valid: Bool {
            let format = Date.ISO8601FormatStyle().year().month().day()
            guard let day = try? format.parse(date), format.format(day) == date,
                  day <= fetchedAt, fetchedAt <= .now, rates["EUR"] == 1, rates.count > 1 else { return false }
            return rates.allSatisfy { code, rate in
                code.wholeMatch(of: /[A-Z]{3}/) != nil && rate.isFinite && rate > 0
            }
        }

        private static func modified(_ header: String?) -> Date? {
            guard let header, header.utf8.count == 29 else { return nil }
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 0)
            format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            guard let time = format.date(from: header), format.string(from: time) == header, time <= .now else { return nil }
            return time
        }

        static func parse(_ data: Data, lastModified: String?) throws -> Self {
            let fetchedAt = Date.now
            let invalid = LumenError("汇率数据无效")
            guard data.count <= 65_536 else { throw invalid }
            let xml = try XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever)
            let days = try xml.nodes(forXPath: "//*[local-name()='Cube' and @time]")
            guard days.count == 1, let day = days.first as? XMLElement,
                  let date = day.attribute(forName: "time")?.stringValue else { throw invalid }
            var rates = ["EUR": 1.0]
            for case let row as XMLElement in day.children ?? [] {
                guard row.localName == "Cube", let code = row.attribute(forName: "currency")?.stringValue,
                      let raw = row.attribute(forName: "rate")?.stringValue,
                      let rate = Double(raw), rates[code] == nil else { throw invalid }
                rates[code] = rate
            }
            let table = Self(date: date, rates: rates, fetchedAt: fetchedAt, modifiedAt: modified(lastModified))
            guard table.valid else { throw invalid }
            return table
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        return URLSession(configuration: config)
    }()
    private let store: Store
    private let fetch: @MainActor () async throws -> (Data, String?)
    private var table: Table?

    init(store: Store, fetch: @escaping @MainActor () async throws -> (Data, String?) = {
        let url = URL(string: "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml")!
        let (data, response) = try await ExchangeRates.session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return (data, http.value(forHTTPHeaderField: "Last-Modified"))
    }) {
        self.store = store
        self.fetch = fetch
        if let raw = try? store.get("exchange_rate_cache"),
           let saved = try? JSONDecoder().decode(Table.self, from: Data(raw.utf8)), saved.valid {
            table = saved
        }
    }

    func quote(amount: Double, from: String, to: String) async throws -> Quote {
        try Task.checkCancellation()
        var cached = false
        if (table?.fetchedAt ?? .distantPast).timeIntervalSinceNow < -3600 {
            do {
                let (data, lastModified) = try await fetch()
                try Task.checkCancellation()
                let fresh = try Table.parse(data, lastModified: lastModified)
                if let table, fresh.date < table.date { throw LumenError("汇率日期早于本地缓存") }
                table = fresh
                let raw = String(decoding: try JSONEncoder().encode(fresh), as: UTF8.self)
                try? store.set("exchange_rate_cache", raw)
            } catch {
                try Task.checkCancellation()
                cached = true
            }
        }
        guard let table else { throw LumenError("暂时无法获取汇率，请稍后重试") }
        guard let source = table.rates[from.uppercased()], let target = table.rates[to.uppercased()] else {
            throw LumenError("欧洲央行未提供该币种的参考汇率")
        }
        let value = amount * (target / source)
        guard value.isFinite else { throw LumenError("换算结果超出范围") }
        return Quote(value: value, date: table.date, cached: cached, fetchedAt: table.fetchedAt, modifiedAt: table.modifiedAt)
    }
}
