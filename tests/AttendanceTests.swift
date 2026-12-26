import AppKit

extension Integration {
    @MainActor static func testAttendance(_ store: Store) throws {
        func at(_ time: String) -> Date { try! Date.ISO8601FormatStyle().parse("2026-01-" + time + "+08:00") }
        let sunday = at("04T00:00:00")
        let workday: (Date) -> Bool? = { $0 == sunday }
        precondition(AttendanceSchedule.minutes(" 9:00 ") == 540 && AttendanceSchedule.minutes("18:30") == 1110)
        for invalid in ["", "9:5", "24:00", "12:60", "-1:00", "09:00:00"] {
            precondition(AttendanceSchedule.minutes(invalid) == nil)
        }

        var schedule = try AttendanceSchedule(store: store)
        precondition(schedule.since == nil && schedule.pending.isEmpty)
        schedule.start = 600
        schedule.end = 1110
        schedule.since = at("03T00:00:00")
        let morning = at("04T09:50:00"), evening = at("04T18:29:50")
        _ = schedule.advance(at: at("03T20:00:00"), isWorkday: workday)
        precondition(schedule.advance(at: morning - 1, isWorkday: workday) == morning)
        precondition(schedule.pending.isEmpty)
        precondition(schedule.advance(at: morning, isWorkday: workday) == evening)
        precondition(schedule.pending.count == 1 && !schedule.pending[0].leaving)
        precondition(schedule.pending[0].at == at("04T10:00:00"))
        schedule.pending[0].snoozedUntil = morning + 300
        try store.set("attendance", schedule.encoded)
        schedule = try AttendanceSchedule(store: store)
        precondition(schedule.advance(at: morning + 299, isWorkday: workday) == morning + 300)
        precondition(schedule.visible(at: morning + 299).isEmpty && schedule.visible(at: morning + 300).count == 1)
        schedule.pending.removeAll()
        precondition(schedule.advance(at: evening - 1, isWorkday: workday) == evening)
        precondition(schedule.pending.isEmpty)
        _ = schedule.advance(at: evening, isWorkday: workday)
        precondition(schedule.pending.count == 1 && schedule.pending[0].leaving)
        precondition(schedule.pending[0].at == at("04T18:30:00"))
        schedule.pending.removeAll()
        try store.set("attendance", schedule.encoded)
        schedule = try AttendanceSchedule(store: store)
        _ = schedule.advance(at: evening + 60, isWorkday: workday)
        precondition(schedule.pending.isEmpty)

        var late = AttendanceSchedule()
        late.since = at("04T12:00:00")
        _ = late.advance(at: at("04T20:00:00"), isWorkday: workday)
        precondition(late.pending.count == 1 && late.pending[0].leaving)

        var night = AttendanceSchedule()
        night.since = sunday
        night.start = 22 * 60
        night.end = 6 * 60
        _ = night.advance(at: at("05T05:59:50"), isWorkday: workday)
        precondition(night.pending.count == 1 && night.pending[0].leaving && night.pending[0].day == sunday)

        var early = AttendanceSchedule()
        early.since = at("03T12:00:00")
        early.start = 5
        let trigger = at("03T23:55:00")
        precondition(early.advance(at: trigger - 1, isWorkday: workday) == trigger)
        _ = early.advance(at: trigger, isWorkday: workday)
        precondition(early.pending.count == 1 && early.pending[0].day == sunday && !early.pending[0].leaving)
        _ = early.advance(at: sunday, isWorkday: workday)
        precondition(early.pending.count == 1)

        let app = NSApplication.shared
        func panel() -> AttendancePanel? {
            app.windows.compactMap { $0 as? AttendancePanel }.first { $0.isVisible }
        }
        var queued = AttendanceSchedule()
        queued.since = sunday
        _ = queued.advance(at: evening, isWorkday: workday)
        var expired = queued
        _ = expired.advance(at: at("05T10:00:00"), isWorkday: workday)
        precondition(expired.pending.isEmpty)
        try store.set("attendance", queued.encoded)
        let offline = WorkdayCalendar(store: store) { _ in throw URLError(.notConnectedToInternet) }
        let reminder = AttendanceReminder(store: store, calendar: offline, now: { evening })
        precondition(reminder.schedule.pending.count == 2 && panel() == nil)
        reminder.setActive(true)
        precondition(panel() != nil)
        reminder.setActive(false)
        precondition(panel() == nil && reminder.schedule == queued)
        reminder.setActive(true)
        precondition(panel() != nil)
        reminder.respond(to: queued.pending[0], snooze: false)
        precondition(reminder.schedule.pending == [queued.pending[1]])
        let window = panel()!
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        window.sendEvent(escape)
        let saved = try AttendanceSchedule(store: store)
        precondition(panel() == nil && saved.pending.count == 1 && saved.pending[0].id == queued.pending[1].id)
        precondition(saved.pending[0].snoozedUntil == evening + 300)
        try reminder.configure(start: "09:00", end: "18:00", enabled: false)
        let disabled = try AttendanceSchedule(store: store)
        precondition(disabled.pending.isEmpty && disabled.since == nil && panel() == nil)
        print("Attendance trigger boundaries, overnight shifts, session visibility, Esc snooze and SQLite deduplication OK")
    }
}
