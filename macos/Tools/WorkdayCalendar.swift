import Foundation

@MainActor final class WorkdayCalendar {
    nonisolated static let beijing: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    private struct Schedule: Codable {
        struct Day: Codable {
            let date: String
            let isOffDay: Bool
        }
        let year: Int
        let papers: [String]
        let days: [Day]

        var valid: Bool {
            guard (1900...9999).contains(year), !papers.isEmpty, (1...366).contains(days.count),
                  Set(days.map(\.date)).count == days.count else { return false }
            let format = Date.ISO8601FormatStyle().year().month().day()
            return days.allSatisfy { day in
                guard let date = try? format.parse(day.date), format.format(date) == day.date else { return false }
                return day.date.hasPrefix("\(year)-") || day.date.hasPrefix("\(year - 1)-12-")
            }
        }
    }

    private let store: Store
    private let fetch: @MainActor (Int) async throws -> Data
    private var schedules: [Int: Schedule] = [:]
    private var retryAfter: [Int: Date] = [:]
    private var requests: [Int: Task<Void, Never>] = [:]

    init(store: Store, fetch: @escaping @MainActor (Int) async throws -> Data = WorkdayCalendar.download) {
        self.store = store
        self.fetch = fetch
        if let raw = try? store.get("attendance_calendar"),
           let saved = try? JSONDecoder().decode([Int: Schedule].self, from: Data(raw.utf8)) {
            schedules = saved.filter { $0.key == $0.value.year && $0.value.valid }
        }
    }

    func isWorkday(_ day: Date) -> Bool? { resolve(day).working }
    func status(on day: Date) -> String { resolve(day).status }

    private func resolve(_ day: Date) -> (working: Bool?, status: String) {
        let parts = Self.beijing.dateComponents([.year, .month, .day, .weekday], from: day)
        let year = parts.year!
        let key = String(format: "%04d-%02d-%02d", year, parts.month!, parts.day!)
        let weekday = parts.weekday != 1 && parts.weekday != 7
        func result(_ working: Bool, _ suffix: String = "") -> (Bool, String) {
            let label = weekday ? "今天是工作日" : "今天调休补班"
            return (working, (working ? label : "今天是休息日") + suffix)
        }
        // New Year's adjustments can move the previous December's working days.
        for source in parts.month == 12 ? [year + 1, year] : [year] {
            if let override = schedules[source]?.days.first(where: { $0.date == key }) {
                return result(!override.isOffDay)
            }
        }
        if schedules[year] != nil { return result(weekday) }
        guard year == 2026 || year == 2027 else {
            if retryAfter[year] != nil { return result(weekday, " · 暂按周一至周五") }
            return (nil, requests[year] == nil ? "工作日日历尚未加载" : "正在查询工作日日历…")
        }
        let working: Bool
        switch key {
        case "2026-01-04", "2026-02-14", "2026-02-28", "2026-05-09", "2026-09-20", "2026-10-10",
             "2027-01-31", "2027-02-14", "2027-05-08", "2027-09-26", "2027-10-09":
            working = true
        case "2026-01-01"..."2026-01-03", "2026-02-15"..."2026-02-23", "2026-04-04"..."2026-04-06",
             "2026-05-01"..."2026-05-05", "2026-06-19"..."2026-06-21", "2026-09-25"..."2026-09-27",
             "2026-10-01"..."2026-10-07", "2027-01-01"..."2027-01-03", "2027-02-05"..."2027-02-13",
             "2027-04-03"..."2027-04-05", "2027-05-01"..."2027-05-05", "2027-06-09", "2027-09-15",
             "2027-10-01"..."2027-10-07":
            working = false
        default: working = weekday
        }
        return result(working, " · 内置日历")
    }

    func refresh(around now: Date, onChange: @escaping @MainActor () -> Void) {
        let parts = Self.beijing.dateComponents([.year, .month, .day], from: now)
        let year = parts.year!
        var years = [year]
        if parts.month == 12 { years.append(year + 1) }
        if parts.month == 1 && parts.day == 1 { years.append(year - 1) }
        for target in years where requests[target] == nil && now >= retryAfter[target, default: .distantPast] {
            requests[target] = Task { [weak self, fetch] in
                guard !Task.isCancelled else { return }
                let data = try? await fetch(target)
                guard let self, !Task.isCancelled else { return }
                requests[target] = nil
                if let data, let schedule = try? JSONDecoder().decode(Schedule.self, from: data),
                   schedule.year == target, schedule.valid {
                    schedules[target] = schedule
                    schedules = schedules.filter { abs($0.key - year) <= 1 }
                    if let raw = try? JSONEncoder().encode(schedules) {
                        try? store.set("attendance_calendar", String(decoding: raw, as: UTF8.self))
                    }
                    retryAfter[target] = now.addingTimeInterval(86_400)
                } else {
                    retryAfter[target] = now.addingTimeInterval(300)
                }
                onChange()
            }
        }
    }

    func stop() {
        for task in requests.values { task.cancel() }
        requests.removeAll()
    }

    private nonisolated static func download(_ year: Int) async throws -> Data {
        let url = URL(string: "https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/\(year).json")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65_536 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }
}
