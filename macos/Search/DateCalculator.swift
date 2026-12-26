import Foundation

enum DateCalculator {
    private enum Unit {
        case day, week, month, year, workday

        var chinese: String {
            switch self {
            case .day: "天"
            case .week: "周"
            case .month: "个月"
            case .year: "年"
            case .workday: "个工作日"
            }
        }
    }

    private static let weekdayNames = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
    private static let weekdayFullNames = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]

    private static let explicitDateRegex = try! NSRegularExpression(
        pattern: #"^(?:(\d{4})[-/.年](\d{1,2})[-/.月](\d{1,2})日?|(\d{1,2})月(\d{1,2})日?)$"#
    )
    private static let offsetExprRegex = try! NSRegularExpression(
        pattern: #"^(.+?)\s*([+\-＋－])\s*(\d{1,5})\s*(个?工作日|workdays?|business\s*days?|days?|天|日|d|weeks?|周|星期|wk|w|months?|个月|月|years?|年|yr|y)$"#,
        options: .caseInsensitive
    )
    private static let relativeCNRegex = try! NSRegularExpression(
        pattern: #"^(\d{1,5})\s*(个?工作日|天|日|周|星期|个月|月|年)\s*(后|之后|以后|前|之前|以前)$"#
    )
    private static let relativeENRegex = try! NSRegularExpression(
        pattern: #"^(?:in\s+(\d{1,5})\s*(workdays?|business\s*days?|days?|weeks?|months?|years?)|(\d{1,5})\s*(workdays?|business\s*days?|days?|weeks?|months?|years?)\s+ago)$"#,
        options: .caseInsensitive
    )
    private static let diffExprRegex = try! NSRegularExpression(
        pattern: #"^(.+?)\s*(?:到|至|and|to)\s*(.+?)(?:\s*(?:多少天|几天|相隔几天|间隔|相差几天|days))?$"#,
        options: .caseInsensitive
    )
    private static let untilExprRegex = try! NSRegularExpression(
        pattern: #"^(?:距离|距|离|until|days\s+until)\s*(.+?)(?:\s*(?:还有几天|还有多少天|几天|多少天|days))?$"#,
        options: .caseInsensitive
    )

    static func evaluate(_ raw: String, now: Date = Date(), calendar baseCalendar: Calendar = .current) -> Calculation? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 160 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = baseCalendar.timeZone
        calendar.firstWeekday = 2 // Monday-first ISO 8601 weeks
        calendar.minimumDaysInFirstWeek = 4

        let today = calendar.startOfDay(for: now)

        // 1. Weekday / Week-of-year queries (e.g. "2026-12-25 星期几", "今天第几周")
        if let info = evaluateDateQuery(text, today: today, calendar: calendar) {
            return info
        }

        // 2. Relative offset from today (e.g. "100天后", "3周前", "10个工作日后", "in 45 days")
        if let rel = evaluateRelativeOffset(text, today: today, calendar: calendar) {
            return rel
        }

        // 3. Explicit anchor +/- offset (e.g. "今天 + 90天", "2026-12-25 - 2周")
        if let offset = evaluateAnchorOffset(text, today: today, calendar: calendar) {
            return offset
        }

        // 4. Countdown to a date or weekday (e.g. "距离 2027-01-01", "距离下周五")
        if let until = evaluateUntil(text, today: today, calendar: calendar) {
            return until
        }

        // 5. Span between two dates (e.g. "2026-12-25 到 2027-02-06")
        if let diff = evaluateDiff(text, today: today, calendar: calendar) {
            return diff
        }

        return nil
    }

    private static func evaluateDateQuery(_ text: String, today: Date, calendar: Calendar) -> Calculation? {
        let lower = text.lowercased()
        if lower == "今天第几周" || lower == "本周第几周" || lower == "第几周" {
            let week = calendar.component(.weekOfYear, from: today)
            let year = calendar.component(.yearForWeekOfYear, from: today)
            let doy = calendar.ordinality(of: .day, in: .year, for: today) ?? 1
            return Calculation(
                title: "日期信息",
                source: formatDate(today, calendar: calendar),
                from: "\(weekdayFull(today, calendar: calendar)) · 第 \(doy) 天",
                to: "\(year) 年 ISO 周次",
                output: "第 \(week) 周",
                customCopyText: "\(week)"
            )
        }
        for suffix in ["是星期几", "是周几", "星期几", "周几"] {
            if text.hasSuffix(suffix) {
                let prefix = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                guard !prefix.isEmpty, let target = parseDate(prefix, today: today, calendar: calendar) else { continue }
                let week = calendar.component(.weekOfYear, from: target)
                let doy = calendar.ordinality(of: .day, in: .year, for: target) ?? 1
                let weekday = weekdayFull(target, calendar: calendar)
                return Calculation(
                    title: "日期信息",
                    source: formatDate(target, calendar: calendar),
                    from: "公历日期",
                    to: "第 \(week) 周 · 年内第 \(doy) 天",
                    output: weekday,
                    customCopyText: weekday
                )
            }
        }
        return nil
    }

    private static func evaluateRelativeOffset(_ text: String, today: Date, calendar: Calendar) -> Calculation? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let m = relativeCNRegex.firstMatch(in: text, range: range),
           let amount = Int(ns.substring(with: m.range(at: 1))),
           let unit = parseUnit(ns.substring(with: m.range(at: 2))) {
            let dir = ns.substring(with: m.range(at: 3))
            let signed = dir.contains("前") ? -amount : amount
            return buildOffsetResult(anchor: today, anchorLabel: "今天", amount: signed, unit: unit, calendar: calendar)
        }
        if let m = relativeENRegex.firstMatch(in: text, range: range) {
            if m.range(at: 1).location != NSNotFound,
               let amount = Int(ns.substring(with: m.range(at: 1))),
               let unit = parseUnit(ns.substring(with: m.range(at: 2))) {
                return buildOffsetResult(anchor: today, anchorLabel: "今天", amount: amount, unit: unit, calendar: calendar)
            }
            if m.range(at: 3).location != NSNotFound,
               let amount = Int(ns.substring(with: m.range(at: 3))),
               let unit = parseUnit(ns.substring(with: m.range(at: 4))) {
                return buildOffsetResult(anchor: today, anchorLabel: "今天", amount: -amount, unit: unit, calendar: calendar)
            }
        }
        return nil
    }

    private static func evaluateAnchorOffset(_ text: String, today: Date, calendar: Calendar) -> Calculation? {
        let ns = text as NSString
        guard let m = offsetExprRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let anchorText = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
        let signText = ns.substring(with: m.range(at: 2))
        guard let amount = Int(ns.substring(with: m.range(at: 3))),
              let unit = parseUnit(ns.substring(with: m.range(at: 4))),
              let anchor = parseDate(anchorText, today: today, calendar: calendar) else {
            return nil
        }
        let negative = signText == "-" || signText == "－"
        return buildOffsetResult(anchor: anchor, anchorLabel: anchorText, amount: negative ? -amount : amount,
                                 unit: unit, calendar: calendar)
    }

    private static func buildOffsetResult(anchor: Date, anchorLabel: String, amount: Int, unit: Unit, calendar: Calendar) -> Calculation? {
        guard abs(amount) <= 50_000 else { return nil }
        let target: Date?
        switch unit {
        case .day:
            target = calendar.date(byAdding: .day, value: amount, to: anchor)
        case .week:
            target = calendar.date(byAdding: .day, value: amount * 7, to: anchor)
        case .month:
            target = calendar.date(byAdding: .month, value: amount, to: anchor)
        case .year:
            target = calendar.date(byAdding: .year, value: amount, to: anchor)
        case .workday:
            target = addWorkdays(amount, to: anchor, calendar: calendar)
        }
        guard let target else { return nil }
        let op = amount >= 0 ? "+" : "-"
        let formattedTarget = formatDate(target, calendar: calendar)
        let week = calendar.component(.weekOfYear, from: target)
        let totalDays = calendar.dateComponents([.day], from: anchor, to: target).day ?? 0
        let extra = unit == .workday ? " · 跨 \(abs(totalDays)) 自然日" : ""
        return Calculation(
            title: "日期计算",
            source: "\(anchorLabel) \(op) \(abs(amount)) \(unit.chinese)",
            from: "\(formatDate(anchor, calendar: calendar)) \(weekdayShort(anchor, calendar: calendar))",
            to: "\(weekdayShort(target, calendar: calendar)) · 第 \(week) 周\(extra)",
            output: formattedTarget,
            customCopyText: formattedTarget
        )
    }

    private static func evaluateUntil(_ text: String, today: Date, calendar: Calendar) -> Calculation? {
        let ns = text as NSString
        guard let m = untilExprRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let targetRaw = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
        guard !targetRaw.isEmpty, let target = parseDate(targetRaw, today: today, calendar: calendar, preferFuture: true) else {
            return nil
        }
        return buildDiffResult(from: today, to: target, label: "今天 → \(formatDate(target, calendar: calendar))",
                               calendar: calendar, isCountdown: true)
    }

    private static func evaluateDiff(_ text: String, today: Date, calendar: Calendar) -> Calculation? {
        let ns = text as NSString
        guard let m = diffExprRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let leftRaw = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
        let rightRaw = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
        guard let left = parseDate(leftRaw, today: today, calendar: calendar),
              let right = parseDate(rightRaw, today: today, calendar: calendar) else {
            return nil
        }
        return buildDiffResult(from: left, to: right,
                               label: "\(formatDate(left, calendar: calendar)) → \(formatDate(right, calendar: calendar))",
                               calendar: calendar, isCountdown: false)
    }

    private static func buildDiffResult(from start: Date, to end: Date, label: String,
                                        calendar: Calendar, isCountdown: Bool) -> Calculation? {
        guard let rawDays = calendar.dateComponents([.day], from: start, to: end).day else { return nil }
        let absDays = abs(rawDays)
        let workdays = countWorkdays(from: min(start, end), to: max(start, end), calendar: calendar)
        let weeks = absDays / 7
        let remDays = absDays % 7
        var breakdown = weeks > 0
            ? (remDays > 0 ? "\(weeks) 周 \(remDays) 天" : "\(weeks) 周")
            : "\(absDays) 天"
        if rawDays < 0 {
            breakdown = isCountdown ? "已过去 · \(breakdown)" : "倒序 · \(breakdown)"
        } else if rawDays == 0 {
            breakdown = isCountdown ? "就是今天" : "同一天"
        }
        let outputText = rawDays < 0 ? "-\(absDays) 天" : "\(absDays) 天"
        return Calculation(
            title: "日期间隔",
            source: label,
            from: "含 \(workdays) 个工作日",
            to: breakdown,
            output: outputText,
            customCopyText: "\(rawDays)"
        )
    }

    private static func parseUnit(_ raw: String) -> Unit? {
        switch raw.lowercased().replacingOccurrences(of: " ", with: "") {
        case "天", "日", "d", "day", "days": .day
        case "周", "星期", "w", "wk", "week", "weeks": .week
        case "月", "个月", "month", "months": .month
        case "年", "y", "yr", "year", "years": .year
        case "工作日", "个工作日", "workday", "workdays", "businessday", "businessdays": .workday
        default: nil
        }
    }

    private static func parseDate(_ raw: String, today: Date, calendar: Calendar, preferFuture: Bool = false) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        switch lower {
        case "今天", "今日", "today", "now": return today
        case "明天", "明日", "tomorrow": return calendar.date(byAdding: .day, value: 1, to: today)
        case "后天": return calendar.date(byAdding: .day, value: 2, to: today)
        case "昨天", "昨日", "yesterday": return calendar.date(byAdding: .day, value: -1, to: today)
        case "前天": return calendar.date(byAdding: .day, value: -2, to: today)
        default: break
        }

        // Weekday references: 周一..周日, 下周一..下周日, 星期一..星期日
        if let weekdayDate = parseWeekdayReference(trimmed, today: today, calendar: calendar) {
            return weekdayDate
        }

        let ns = trimmed as NSString
        guard let m = explicitDateRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let year: Int
        let month: Int
        let day: Int
        if m.range(at: 1).location != NSNotFound {
            guard let y = Int(ns.substring(with: m.range(at: 1))),
                  let mo = Int(ns.substring(with: m.range(at: 2))),
                  let d = Int(ns.substring(with: m.range(at: 3))),
                  (1900...2100).contains(y) else { return nil }
            year = y; month = mo; day = d
        } else {
            guard let mo = Int(ns.substring(with: m.range(at: 4))),
                  let d = Int(ns.substring(with: m.range(at: 5))) else { return nil }
            let currentYear = calendar.component(.year, from: today)
            if let candidate = validDate(year: currentYear, month: mo, day: d, calendar: calendar) {
                if preferFuture && candidate < today,
                   let nextYear = validDate(year: currentYear + 1, month: mo, day: d, calendar: calendar) {
                    return nextYear
                }
                return candidate
            }
            return nil
        }
        return validDate(year: year, month: month, day: day, calendar: calendar)
    }

    private static func parseWeekdayReference(_ raw: String, today: Date, calendar: Calendar) -> Date? {
        var text = raw
        var forceNextWeek = false
        var forceThisWeek = false
        if text.hasPrefix("下下") { return nil }
        if text.hasPrefix("下") {
            forceNextWeek = true
            text = String(text.dropFirst())
        } else if text.hasPrefix("本") || text.hasPrefix("这") {
            forceThisWeek = true
            text = String(text.dropFirst())
        }
        let mapping: [String: Int] = [
            "周一": 2, "星期一": 2, "周二": 3, "星期二": 3, "周三": 4, "星期三": 4,
            "周四": 5, "星期四": 5, "周五": 6, "星期五": 6, "周六": 7, "星期六": 7,
            "周日": 1, "周天": 1, "星期日": 1, "星期天": 1
        ]
        guard let targetWeekday = mapping[text] else { return nil }
        // Convert Calendar weekday (Sun=1, Mon=2..Sat=7) into Monday-based index (Mon=0..Sun=6).
        let todayIndex = (calendar.component(.weekday, from: today) + 5) % 7
        let targetIndex = (targetWeekday + 5) % 7
        if forceNextWeek {
            let daysToNextMonday = 7 - todayIndex
            return calendar.date(byAdding: .day, value: daysToNextMonday + targetIndex, to: today)
        }
        if forceThisWeek {
            return calendar.date(byAdding: .day, value: targetIndex - todayIndex, to: today)
        }
        var delta = targetIndex - todayIndex
        if delta <= 0 { delta += 7 }
        return calendar.date(byAdding: .day, value: delta, to: today)
    }

    private static func validDate(year: Int, month: Int, day: Int, calendar: Calendar) -> Date? {
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)),
              calendar.component(.year, from: date) == year,
              calendar.component(.month, from: date) == month,
              calendar.component(.day, from: date) == day else { return nil }
        return date
    }

    private static func addWorkdays(_ delta: Int, to start: Date, calendar: Calendar) -> Date? {
        guard delta != 0 else { return start }
        let step = delta > 0 ? 1 : -1
        var remaining = abs(delta)
        var cursor = start
        while remaining > 0 {
            guard let next = calendar.date(byAdding: .day, value: step, to: cursor) else { return nil }
            cursor = next
            let weekday = calendar.component(.weekday, from: cursor)
            if weekday != 1 && weekday != 7 { remaining -= 1 }
        }
        return cursor
    }

    private static func countWorkdays(from start: Date, to end: Date, calendar: Calendar) -> Int {
        guard end > start else { return 0 }
        let total = calendar.dateComponents([.day], from: start, to: end).day ?? 0
        guard total > 0, total <= 100_000 else { return 0 }
        let fullWeeks = total / 7
        let remainder = total % 7
        var workdays = fullWeeks * 5
        var cursor = calendar.date(byAdding: .day, value: fullWeeks * 7, to: start) ?? start
        for _ in 0..<remainder {
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
            let weekday = calendar.component(.weekday, from: cursor)
            if weekday != 1 && weekday != 7 { workdays += 1 }
        }
        return workdays
    }

    private static func formatDate(_ date: Date, calendar: Calendar) -> String {
        let y = calendar.component(.year, from: date)
        let m = calendar.component(.month, from: date)
        let d = calendar.component(.day, from: date)
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    private static func weekdayShort(_ date: Date, calendar: Calendar) -> String {
        weekdayNames[calendar.component(.weekday, from: date) - 1]
    }

    private static func weekdayFull(_ date: Date, calendar: Calendar) -> String {
        weekdayFullNames[calendar.component(.weekday, from: date) - 1]
    }
}
