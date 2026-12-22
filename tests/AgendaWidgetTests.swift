import SwiftUI
import EventKit

@MainActor
func testAgendaWidget() {
    precondition(AgendaAccess.resolve(.notDetermined) == .request)
    precondition(AgendaAccess.resolve(.notDetermined, requested: true) == .failed)
    precondition(AgendaAccess.resolve(.denied) == .settings)
    precondition(AgendaAccess.resolve(.writeOnly) == .settings)
    precondition(AgendaAccess.resolve(.restricted) == .restricted)
    precondition(AgendaAccess.resolve(.fullAccess) == .granted)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 9))!
    let midnight = calendar.dateInterval(of: .day, for: now)!.end
    let week = calendar.date(byAdding: .day, value: 7, to: now)!
    func entry(_ title: String, _ start: Date, _ end: Date, allDay: Bool = false) -> AgendaEntry {
        AgendaEntry(title: title, start: start, end: end, allDay: allDay, color: .blue)
    }
    func selected(_ events: [AgendaEntry], schedule: Bool) -> String? {
        AgendaEntry.next(in: events, schedule: schedule, now: now, until: schedule ? midnight : week)?.title
    }
    let ended = entry("已结束", now - 3600, now)
    let ongoing = entry("进行中", now - 1800, now + 1800)
    let upcoming = entry("即将开始", now + 3600, now + 5400)
    let holiday = entry("全天", calendar.startOfDay(for: now), midnight, allDay: true)
    let tomorrow = entry("明天", midnight, midnight + 86400, allDay: true)
    let later = entry("一周后", week, week + 3600)
    let events = [later, tomorrow, ended, holiday, upcoming, ongoing]
    precondition(selected(events, schedule: true) == "进行中")
    precondition(selected(events, schedule: false) == "即将开始")
    precondition(selected([ended, holiday, upcoming], schedule: true) == "即将开始")
    precondition(selected([holiday], schedule: true) == "全天")
    precondition(selected([ended, tomorrow], schedule: true) == nil)
    precondition(selected([ongoing, later], schedule: false) == nil)
    precondition(selected([entry("现在", now, now + 60)], schedule: false) == "现在")
    precondition(ongoing.time(schedule: true, now: now, calendar: calendar) == "进行中 · 至 09:30")
    precondition(upcoming.time(schedule: false, now: now, calendar: calendar) == "今天 10:00 – 10:30")
    precondition(tomorrow.time(schedule: false, now: now, calendar: calendar) == "明天 全天")
    precondition(later.time(schedule: false, now: now, calendar: calendar) == "1月7日 09:00 – 10:00")

    // Only the gallery branch may run in tests. No live EventKit store or permission prompt.
    for schedule in [false, true] {
        for width: CGFloat in [140, 218, 700] {
            let view = AgendaWidget(schedule: schedule, preview: true).frame(width: width, height: 64)
            let image = ImageRenderer(content: view).nsImage
            precondition(image?.size == NSSize(width: width, height: 64))
        }
    }
}
