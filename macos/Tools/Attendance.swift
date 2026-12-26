import SwiftUI

struct AttendanceSchedule: Codable, Equatable {
    struct Punch: Codable, Identifiable, Equatable {
        let id: UUID
        let day: Date
        let leaving: Bool
        let at: Date
        var snoozedUntil: Date?
    }

    var start = 9 * 60
    var end = 18 * 60
    var since: Date?
    var pending: [Punch] = []
    private var lastStart = Date.distantPast
    private var lastEnd = Date.distantPast

    init() {}

    init(store: Store) throws {
        self = try JSONDecoder().decode(Self.self, from: Data(store.get("attendance").utf8))
        guard (0..<1440).contains(start), (0..<1440).contains(end), start != end else {
            throw LumenError("请重新设置上下班时间。")
        }
    }

    var encoded: String {
        get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
    }

    static func minutes(_ text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let h = Int(parts[0]), h < 24, let m = Int(parts[1]), m < 60 else { return nil }
        return h * 60 + m
    }

    static func time(_ minutes: Int) -> String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }

    func visible(at now: Date) -> [Punch] {
        pending.filter { ($0.snoozedUntil ?? .distantPast) <= now }
    }

    mutating func advance(at now: Date, isWorkday: (Date) -> Bool?) -> Date {
        guard let since else { return .distantFuture }
        let calendar = WorkdayCalendar.beijing
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
        var next = tomorrow
        pending.removeAll { max($0.at, $0.snoozedUntil ?? .distantPast) < today || isWorkday($0.day) == false }
        // Yesterday's overnight shift can end today, and tomorrow's first alert can fire tonight.
        for day in [calendar.date(byAdding: .day, value: -1, to: today)!, today, tomorrow] {
            guard isWorkday(day) == true else { continue }
            for leaving in [false, true] where day > (leaving ? lastEnd : lastStart) {
                let minutes = leaving ? end + (end < start ? 1440 : 0) : start
                let at = day.addingTimeInterval(Double(minutes * 60))
                let trigger = at.addingTimeInterval(leaving ? -10 : -600)
                guard at >= max(today, since), trigger < tomorrow else { continue }
                if trigger > now {
                    next = min(next, trigger)
                } else {
                    pending.append(Punch(id: UUID(), day: day, leaving: leaving, at: at))
                    if leaving { lastEnd = day } else { lastStart = day }
                }
            }
        }
        for punch in pending {
            if let until = punch.snoozedUntil, until > now { next = min(next, until) }
        }
        return next
    }
}

@MainActor @Observable final class AttendanceReminder {
    private let store: Store
    private let calendar: WorkdayCalendar
    private let now: () -> Date
    private var active = false
    private var timer: Timer?
    private var panel: AttendancePanel?
    private(set) var schedule = AttendanceSchedule()
    private(set) var error: String?
    private(set) var dayStatus = ""

    init(store: Store, calendar: WorkdayCalendar? = nil, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.now = now
        self.calendar = calendar ?? WorkdayCalendar(store: store)
        do { schedule = try AttendanceSchedule(store: store) }
        catch { self.error = "无法读取打卡提醒，请重新设置班次。" }
    }

    func setActive(_ active: Bool) {
        self.active = active
        check()
    }

    func configure(start: String, end: String, enabled: Bool) throws {
        guard let start = AttendanceSchedule.minutes(start), let end = AttendanceSchedule.minutes(end) else {
            throw LumenError("请用 24 小时制填写时间，例如 09:00。")
        }
        guard start != end else { throw LumenError("上班和下班时间不能相同。") }
        var next = schedule
        next.start = start
        next.end = end
        next.since = enabled ? now() : nil
        if !enabled { next.pending.removeAll() }
        try save(next)
        check()
    }

    private func save(_ next: AttendanceSchedule) throws {
        try store.set("attendance", next.encoded)
        schedule = next
        error = nil
    }

    func respond(to punch: AttendanceSchedule.Punch? = nil, snooze: Bool) {
        var next = schedule
        let now = now()
        if snooze {
            let ids = Set((punch.map { [$0] } ?? schedule.visible(at: now)).map(\.id))
            for index in next.pending.indices where ids.contains(next.pending[index].id) {
                next.pending[index].snoozedUntil = now.addingTimeInterval(300)
            }
        } else if let punch {
            next.pending.removeAll { $0.id == punch.id }
        }
        do { try save(next); check() }
        catch { self.error = "无法保存打卡状态，请重试。" }
    }

    func check() {
        timer?.invalidate()
        timer = nil
        guard active, schedule.since != nil else {
            calendar.stop()
            hide()
            return
        }
        let now = now()
        calendar.refresh(around: now) { [weak self] in self?.check() }
        dayStatus = calendar.status(on: now)
        var next = schedule
        var fire = next.advance(at: now, isWorkday: calendar.isWorkday)
        if next != schedule {
            do { try save(next) }
            catch {
                self.error = "无法保存打卡提醒，稍后重试。"
                fire = min(fire, now.addingTimeInterval(10))
            }
        }
        let alarm = Timer(fire: fire, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer = alarm
        RunLoop.main.add(alarm, forMode: .common)
        let visible = schedule.visible(at: now)
        guard !visible.isEmpty else { hide(); return }
        if let panel {
            panel.show(visible)
        } else {
            let window = AttendancePanel(reminder: self)
            panel = window
            window.show(visible)
            window.makeKey()
        }
    }

    private func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}
