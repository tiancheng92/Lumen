import Foundation

struct CronFieldBreakdown: Identifiable, Equatable, Sendable {
    let name: String
    let token: String
    let meaning: String
    var id: String { name }
}

struct CronOccurrence: Identifiable, Equatable, Sendable {
    let index: Int
    let formatted: String
    let weekday: String
    let relative: String
    var id: Int { index }
}

struct CronResult: Equatable, Sendable {
    let normalized: String
    let hasSeconds: Bool
    let timezoneLabel: String
    let summary: String
    let fields: [CronFieldBreakdown]
    let nextRuns: [CronOccurrence]
    let warning: String?

    var copyText: String {
        var lines = [summary, "表达式: \(normalized) (\(timezoneLabel))"]
        if !nextRuns.isEmpty {
            lines.append("未来触发时间:")
            for run in nextRuns {
                lines.append("  \(run.index). \(run.formatted) \(run.weekday)（\(run.relative)）")
            }
        }
        return lines.joined(separator: "\n")
    }
}

struct CronExpression: Equatable, Sendable {
    struct FieldSet: Equatable, Sendable {
        let raw: String
        let values: Set<Int>
        let sorted: [Int]
        let wildcard: Bool
        let range: ClosedRange<Int>
    }

    let raw: String
    let hasSeconds: Bool
    let second: FieldSet
    let minute: FieldSet
    let hour: FieldSet
    let dayOfMonth: FieldSet
    let month: FieldSet
    let dayOfWeek: FieldSet

    static let presets: [(label: String, expression: String)] = [
        ("每 5 分钟", "*/5 * * * *"),
        ("每小时", "0 * * * *"),
        ("每天 9:00", "0 9 * * *"),
        ("工作日 9-18 点", "*/15 9-18 * * 1-5"),
        ("每月 1 日", "0 0 1 * *"),
        ("每 10 秒 (6段)", "*/10 * * * * *")
    ]

    private static let macros: [String: String] = [
        "@yearly": "0 0 1 1 *",
        "@annually": "0 0 1 1 *",
        "@monthly": "0 0 1 * *",
        "@weekly": "0 0 * * 0",
        "@daily": "0 0 * * *",
        "@midnight": "0 0 * * *",
        "@hourly": "0 * * * *"
    ]

    private static let monthNames: [String: Int] = [
        "JAN": 1, "FEB": 2, "MAR": 3, "APR": 4, "MAY": 5, "JUN": 6,
        "JUL": 7, "AUG": 8, "SEP": 9, "OCT": 10, "NOV": 11, "DEC": 12
    ]

    private static let weekdayNames: [String: Int] = [
        "SUN": 0, "MON": 1, "TUE": 2, "WED": 3, "THU": 4, "FRI": 5, "SAT": 6
    ]

    private static let weekdayChinese = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    static func looksLikeCron(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128, !trimmed.contains("\n"), !trimmed.contains("\r") else {
            return false
        }
        if macros[trimmed.lowercased()] != nil { return true }
        let parts = trimmed.split(whereSeparator: \.isWhitespace)
        guard parts.count == 5 || parts.count == 6 else { return false }
        // Require at least one wildcard/step/question marker during passive paste detection to avoid matching plain number lists.
        guard trimmed.contains("*") || trimmed.contains("/") || trimmed.contains("?") else { return false }
        return (try? parse(trimmed)) != nil
    }

    static func parse(_ raw: String) throws -> Self {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LumenError("请输入 5 段（分 时 日 月 周）或 6 段（秒 分 时 日 月 周）Cron 表达式")
        }
        let expanded = macros[trimmed.lowercased()] ?? trimmed
        let parts = expanded.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 5 || parts.count == 6 else {
            throw LumenError("Cron 表达式需要 5 段（分 时 日 月 周）或 6 段（秒 分 时 日 月 周），当前为 \(parts.count) 段")
        }
        let hasSeconds = parts.count == 6
        let offset = hasSeconds ? 1 : 0
        let sec = hasSeconds
            ? try parseField(parts[0], name: "秒", range: 0...59, names: [:], allowQuestion: false, normalizeSeven: false)
            : FieldSet(raw: "0", values: [0], sorted: [0], wildcard: false, range: 0...59)
        let min = try parseField(parts[offset], name: "分钟", range: 0...59, names: [:], allowQuestion: false, normalizeSeven: false)
        let hr = try parseField(parts[offset + 1], name: "小时", range: 0...23, names: [:], allowQuestion: false, normalizeSeven: false)
        let dom = try parseField(parts[offset + 2], name: "日", range: 1...31, names: [:], allowQuestion: true, normalizeSeven: false)
        let mon = try parseField(parts[offset + 3], name: "月", range: 1...12, names: monthNames, allowQuestion: false, normalizeSeven: false)
        let dow = try parseField(parts[offset + 4], name: "周", range: 0...6, names: weekdayNames, allowQuestion: true, normalizeSeven: true)

        return Self(
            raw: parts.joined(separator: " "),
            hasSeconds: hasSeconds,
            second: sec,
            minute: min,
            hour: hr,
            dayOfMonth: dom,
            month: mon,
            dayOfWeek: dow
        )
    }

    private static func parseField(_ token: String, name: String, range: ClosedRange<Int>,
                                   names: [String: Int], allowQuestion: Bool, normalizeSeven: Bool) throws -> FieldSet {
        let trimmed = token.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw LumenError("「\(name)」字段不能为空") }
        if trimmed == "*" || (allowQuestion && trimmed == "?") {
            let all = Array(range)
            return FieldSet(raw: trimmed, values: Set(all), sorted: all, wildcard: true, range: range)
        }
        if trimmed == "?" {
            throw LumenError("「\(name)」字段不支持 ?，仅「日」和「周」字段支持 ?")
        }

        var result = Set<Int>()
        let items = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        for item in items {
            let segment = String(item)
            guard !segment.isEmpty else { throw LumenError("「\(name)」字段包含空的逗号分隔项") }
            let stepParts = segment.split(separator: "/", omittingEmptySubsequences: false)
            guard stepParts.count <= 2 else { throw LumenError("「\(name)」字段步长语法无效：\(segment)") }

            let step: Int
            let maxStep = range.upperBound - range.lowerBound + 1
            if stepParts.count == 2 {
                guard let parsedStep = Int(stepParts[1]), (1...maxStep).contains(parsedStep) else {
                    throw LumenError("「\(name)」字段步长必须在 1 到 \(maxStep) 之间：\(segment)")
                }
                step = parsedStep
            } else {
                step = 1
            }

            let base = String(stepParts[0])
            if base == "*" || (allowQuestion && base == "?") {
                var current = range.lowerBound
                while current <= range.upperBound {
                    result.insert(current)
                    let (next, overflow) = current.addingReportingOverflow(step)
                    if overflow { break }
                    current = next
                }
            } else if base.contains("-") {
                let bounds = base.split(separator: "-", omittingEmptySubsequences: false)
                guard bounds.count == 2 else { throw LumenError("「\(name)」字段区间语法无效：\(segment)") }
                let startToken = String(bounds[0]).trimmingCharacters(in: .whitespaces)
                let start = try parseAtom(startToken, name: name, range: range, names: names, normalizeSeven: normalizeSeven, keepSevenUpper: false)
                let end = try parseAtom(String(bounds[1]), name: name, range: range, names: names, normalizeSeven: normalizeSeven, keepSevenUpper: startToken != "7")
                if start <= end {
                    var current = start
                    while current <= end {
                        result.insert(normalizeSeven && current == 7 ? 0 : current)
                        let (next, overflow) = current.addingReportingOverflow(step)
                        if overflow { break }
                        current = next
                    }
                } else if normalizeSeven {
                    // Support wrap-around weekday ranges such as FRI-MON (5-1) or SAT-SUN (6-0).
                    let wrappedEnd = end + 7
                    var current = start
                    while current <= wrappedEnd {
                        result.insert(current % 7)
                        let (next, overflow) = current.addingReportingOverflow(step)
                        if overflow { break }
                        current = next
                    }
                } else {
                    throw LumenError("「\(name)」字段区间起点不能大于终点：\(segment)")
                }
            } else {
                let start = try parseAtom(base, name: name, range: range, names: names, normalizeSeven: normalizeSeven, keepSevenUpper: false)
                if stepParts.count == 2 {
                    var current = start
                    while current <= range.upperBound {
                        result.insert(normalizeSeven && current == 7 ? 0 : current)
                        let (next, overflow) = current.addingReportingOverflow(step)
                        if overflow { break }
                        current = next
                    }
                } else {
                    result.insert(normalizeSeven && start == 7 ? 0 : start)
                }
            }
        }
        guard !result.isEmpty else { throw LumenError("「\(name)」字段未匹配到任何有效数值") }
        let sorted = result.sorted()
        return FieldSet(raw: trimmed, values: result, sorted: sorted, wildcard: false, range: range)
    }

    private static func parseAtom(_ raw: String, name: String, range: ClosedRange<Int>,
                                  names: [String: Int], normalizeSeven: Bool, keepSevenUpper: Bool) throws -> Int {
        let upper = raw.uppercased()
        if let mapped = names[upper] { return mapped }
        guard let value = Int(raw) else {
            throw LumenError("「\(name)」字段包含无法识别的值：\(raw)")
        }
        if normalizeSeven && value == 7 {
            return keepSevenUpper ? 7 : 0
        }
        guard range.contains(value) else {
            let maxLabel = normalizeSeven ? "0–7" : "\(range.lowerBound)–\(range.upperBound)"
            throw LumenError("「\(name)」字段范围应为 \(maxLabel)，收到 \(value)")
        }
        return value
    }

    func matchesDay(day: Int, weekday: Int) -> Bool {
        if dayOfMonth.wildcard && dayOfWeek.wildcard { return true }
        if dayOfMonth.wildcard { return dayOfWeek.values.contains(weekday) }
        if dayOfWeek.wildcard { return dayOfMonth.values.contains(day) }
        // Standard Vixie/POSIX semantics: restricting both DOM and DOW matches either.
        return dayOfMonth.values.contains(day) || dayOfWeek.values.contains(weekday)
    }

    func nextDates(count: Int = 5, after now: Date = Date(), timeZone: TimeZone) -> [Date] {
        guard count > 0 else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        let startInterval = floor(now.timeIntervalSince1970) + (hasSeconds ? 1 : 60)
        var baseDate = Date(timeIntervalSince1970: startInterval)
        if !hasSeconds {
            var comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: baseDate)
            comps.second = 0
            if let aligned = calendar.date(from: comps) { baseDate = aligned }
        }
        var current = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: baseDate)
        let startYear = current.year ?? 2026
        let maxYear = startYear + 28
        var results: [Date] = []

        func nextMatch(in set: FieldSet, at value: Int) -> Int? {
            set.sorted.first { $0 >= value }
        }

        func setDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) {
            current.year = year
            current.month = month
            current.day = day
            current.hour = hour
            current.minute = minute
            current.second = second
        }

        var iterations = 0
        while results.count < count, (current.year ?? maxYear) <= maxYear, iterations < 20_000 {
            iterations += 1
            let y = current.year ?? startYear
            let m = current.month ?? 1
            let d = current.day ?? 1
            let h = current.hour ?? 0
            let min = current.minute ?? 0
            let sec = current.second ?? 0

            // 1. Month
            if !month.values.contains(m) {
                if let nextM = nextMatch(in: month, at: m) {
                    setDate(year: y, month: nextM, day: 1, hour: hour.sorted[0], minute: minute.sorted[0], second: second.sorted[0])
                } else {
                    setDate(year: y + 1, month: month.sorted[0], day: 1, hour: hour.sorted[0], minute: minute.sorted[0], second: second.sorted[0])
                }
                continue
            }

            // 2. Valid day in month & DOM/DOW match
            guard let candidateDay = calendar.date(from: DateComponents(year: y, month: m, day: d)),
                  calendar.component(.month, from: candidateDay) == m,
                  calendar.component(.day, from: candidateDay) == d else {
                // Overflowed month length (e.g. Feb 30): jump to next month.
                if let nextM = nextMatch(in: month, at: m + 1) {
                    setDate(year: y, month: nextM, day: 1, hour: hour.sorted[0], minute: minute.sorted[0], second: second.sorted[0])
                } else {
                    setDate(year: y + 1, month: month.sorted[0], day: 1, hour: hour.sorted[0], minute: minute.sorted[0], second: second.sorted[0])
                }
                continue
            }
            let weekday = calendar.component(.weekday, from: candidateDay) - 1 // Calendar Sunday=1 -> 0
            if !matchesDay(day: d, weekday: weekday) {
                setDate(year: y, month: m, day: d + 1, hour: hour.sorted[0], minute: minute.sorted[0], second: second.sorted[0])
                continue
            }

            // 3. Hour
            if !hour.values.contains(h) {
                if let nextH = nextMatch(in: hour, at: h) {
                    setDate(year: y, month: m, day: d, hour: nextH, minute: minute.sorted[0], second: second.sorted[0])
                } else {
                    setDate(year: y, month: m, day: d + 1, hour: hour.sorted[0], minute: minute.sorted[0], second: second.sorted[0])
                }
                continue
            }

            // 4. Minute
            if !minute.values.contains(min) {
                if let nextMin = nextMatch(in: minute, at: min) {
                    setDate(year: y, month: m, day: d, hour: h, minute: nextMin, second: second.sorted[0])
                } else {
                    setDate(year: y, month: m, day: d, hour: h + 1, minute: minute.sorted[0], second: second.sorted[0])
                }
                continue
            }

            // 5. Second
            if !second.values.contains(sec) {
                if let nextSec = nextMatch(in: second, at: sec) {
                    setDate(year: y, month: m, day: d, hour: h, minute: min, second: nextSec)
                } else {
                    setDate(year: y, month: m, day: d, hour: h, minute: min + 1, second: second.sorted[0])
                }
                continue
            }

            // 6. All fields match!
            if let date = calendar.date(from: current), date > now {
                results.append(date)
            }
            let stepSeconds = hasSeconds ? 1 : 60
            if let next = calendar.date(from: current)?.addingTimeInterval(TimeInterval(stepSeconds)) {
                current = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: next)
            } else {
                break
            }
        }
        return results
    }

    func describe() -> String {
        let dayPart = describeDatePart()
        let timePart = describeTimePart()
        let suffix = timePart.last?.isASCII == true ? " 执行" : "执行"
        if dayPart.isEmpty { return "\(timePart)\(suffix)" }
        return "\(dayPart) \(timePart)\(suffix)"
    }

    private func describeDatePart() -> String {
        var parts: [String] = []
        if !month.wildcard {
            parts.append("每年 \(describeField(month, unit: "月"))")
        }
        if !dayOfMonth.wildcard && !dayOfWeek.wildcard {
            let dom = describeField(dayOfMonth, unit: "日")
            let dow = describeWeekdays(dayOfWeek)
            parts.append("每月 \(dom) 或 \(dow)")
        } else if !dayOfMonth.wildcard {
            parts.append(month.wildcard ? "每月 \(describeField(dayOfMonth, unit: "日"))" : describeField(dayOfMonth, unit: "日"))
        } else if !dayOfWeek.wildcard {
            parts.append(describeWeekdays(dayOfWeek))
        }
        if parts.isEmpty {
            return hour.wildcard ? "" : "每天"
        }
        return parts.joined(separator: " ")
    }

    private func describeTimePart() -> String {
        if hasSeconds {
            if second.wildcard && minute.wildcard && hour.wildcard { return "每秒" }
            if let s = simpleStep(second), minute.wildcard && hour.wildcard { return "每 \(s) 秒" }
        }
        if !hasSeconds || second.sorted == [0] {
            if minute.wildcard && hour.wildcard { return "每分钟" }
            if let step = simpleStep(minute), hour.wildcard { return "每 \(step) 分钟" }
            if minute.sorted == [0] && hour.wildcard { return "每小时整点" }
            if !hour.wildcard && !minute.wildcard && hour.sorted.count <= 4 && minute.sorted.count <= 4 {
                var clocks: [String] = []
                for h in hour.sorted {
                    for m in minute.sorted {
                        if hasSeconds {
                            clocks.append(String(format: "%02d:%02d:%02d", h, m, second.sorted[0]))
                        } else {
                            clocks.append(String(format: "%02d:%02d", h, m))
                        }
                    }
                }
                if clocks.count <= 6 { return clocks.joined(separator: "、") }
            }
        }
        var chunks: [String] = []
        if !hour.wildcard { chunks.append(describeField(hour, unit: "时")) }
        else if !minute.wildcard && !isSimpleEveryStep(minute) { chunks.append("每小时") }
        if !minute.wildcard {
            if let step = simpleStep(minute) { chunks.append("每 \(step) 分钟") }
            else { chunks.append(describeField(minute, unit: "分")) }
        } else if !hour.wildcard {
            chunks.append("每分钟")
        }
        if hasSeconds && second.sorted != [0] {
            if second.wildcard { chunks.append("每秒") }
            else if let step = simpleStep(second) { chunks.append("每 \(step) 秒") }
            else { chunks.append(describeField(second, unit: "秒")) }
        }
        return chunks.isEmpty ? "每分钟" : chunks.joined(separator: " ")
    }

    private func isSimpleEveryStep(_ set: FieldSet) -> Bool {
        simpleStep(set) != nil
    }

    private func simpleStep(_ set: FieldSet) -> Int? {
        guard set.raw.hasPrefix("*/"), let step = Int(set.raw.dropFirst(2)), step > 1 else { return nil }
        return step
    }

    private func describeField(_ set: FieldSet, unit: String) -> String {
        if set.wildcard { return "每\(unit)" }
        if let step = simpleStep(set) { return "每 \(step) \(unit)" }
        if set.sorted.count == 1 { return "\(set.sorted[0]) \(unit)" }
        if isContiguous(set.sorted) {
            return "\(set.sorted.first!) 至 \(set.sorted.last!) \(unit)"
        }
        if set.sorted.count <= 6 {
            return set.sorted.map { "\($0)" }.joined(separator: "、") + " \(unit)"
        }
        return "共 \(set.sorted.count) 个\(unit)值"
    }

    private func describeWeekdays(_ set: FieldSet) -> String {
        if set.wildcard { return "每天" }
        if set.sorted == [1, 2, 3, 4, 5] { return "每周一至周五" }
        if set.sorted == [0, 6] { return "每周六、周日" }
        if set.sorted.count >= 3, isContiguous(set.sorted) {
            return "每\(Self.weekdayChinese[set.sorted.first!])至\(Self.weekdayChinese[set.sorted.last!])"
        }
        return "每" + set.sorted.map { Self.weekdayChinese[$0] }.joined(separator: "、")
    }

    private func isContiguous(_ sorted: [Int]) -> Bool {
        guard sorted.count >= 2 else { return false }
        for i in 1..<sorted.count where sorted[i] != sorted[i - 1] + 1 { return false }
        return true
    }

    func fieldsBreakdown() -> [CronFieldBreakdown] {
        var list: [CronFieldBreakdown] = []
        if hasSeconds {
            list.append(CronFieldBreakdown(name: "秒", token: second.raw, meaning: describeField(second, unit: "秒")))
        }
        list.append(CronFieldBreakdown(name: "分", token: minute.raw, meaning: describeField(minute, unit: "分")))
        list.append(CronFieldBreakdown(name: "时", token: hour.raw, meaning: describeField(hour, unit: "时")))
        list.append(CronFieldBreakdown(name: "日", token: dayOfMonth.raw, meaning: dayOfMonth.wildcard ? "每天" : describeField(dayOfMonth, unit: "日")))
        list.append(CronFieldBreakdown(name: "月", token: month.raw, meaning: describeField(month, unit: "月")))
        list.append(CronFieldBreakdown(name: "周", token: dayOfWeek.raw, meaning: dayOfWeek.wildcard ? "不限" : describeWeekdays(dayOfWeek)))
        return list
    }

    func evaluate(now: Date = Date(), useUTC: Bool = false) -> CronResult {
        let tz = useUTC ? TimeZone(secondsFromGMT: 0)! : (TimeZone(identifier: "Asia/Shanghai") ?? .current)
        let tzLabel = useUTC ? "UTC" : "北京时间"
        let dates = nextDates(count: 5, after: now, timeZone: tz)
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = tz
        formatter.dateFormat = hasSeconds ? "yyyy-MM-dd HH:mm:ss" : "yyyy-MM-dd HH:mm"

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = tz

        let runs = dates.enumerated().map { idx, date in
            let w = calendar.component(.weekday, from: date) - 1
            let rel = Self.relativeLabel(from: now, to: date)
            return CronOccurrence(
                index: idx + 1,
                formatted: formatter.string(from: date),
                weekday: Self.weekdayChinese[w],
                relative: rel
            )
        }
        let warning = runs.isEmpty ? "未来 28 年内无有效触发时间（例如某月不存在该日期）" : nil
        return CronResult(
            normalized: raw,
            hasSeconds: hasSeconds,
            timezoneLabel: tzLabel,
            summary: describe(),
            fields: fieldsBreakdown(),
            nextRuns: runs,
            warning: warning
        )
    }

    private static func relativeLabel(from now: Date, to target: Date) -> String {
        let delta = max(0, target.timeIntervalSince(now))
        return "\(JWTDecoded.formatDuration(delta))后"
    }
}
