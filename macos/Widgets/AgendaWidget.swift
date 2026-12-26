import EventKit
import SwiftUI

struct AgendaEntry: Sendable {
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let color: Color

    static func next(in entries: [Self], schedule: Bool, now: Date, until limit: Date) -> Self? {
        entries.lazy.filter {
            $0.start < limit && (schedule ? $0.end > now : $0.start >= now)
        }.min {
            // A holiday shouldn't hide today's next appointment.
            if schedule && $0.allDay != $1.allDay { return !$0.allDay }
            return $0.start < $1.start
        }
    }

    func time(schedule: Bool, now: Date, calendar: Calendar) -> String {
        func clock(_ date: Date) -> String {
            String(format: "%02d:%02d", calendar.component(.hour, from: date),
                   calendar.component(.minute, from: date))
        }
        let day: String
        if schedule {
            day = ""
        } else if calendar.isDate(start, inSameDayAs: now) {
            day = "今天 "
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
                  calendar.isDate(start, inSameDayAs: tomorrow) {
            day = "明天 "
        } else {
            day = "\(calendar.component(.month, from: start))月\(calendar.component(.day, from: start))日 "
        }
        if allDay { return day + "全天" }
        if schedule && start < now {
            return calendar.isDate(end, inSameDayAs: now) ? "进行中 · 至 " + clock(end) : "进行中"
        }
        let sameDay = end > start && calendar.isDate(start, inSameDayAs: end)
        return day + clock(start) + (sameDay ? " – " + clock(end) : "")
    }
}

@MainActor @Observable
final class AgendaAccess {
    static let shared = AgendaAccess()
    enum State { case request, pending, settings, restricted, failed, granted }
    private(set) var state: State = .request

    static func resolve(_ status: EKAuthorizationStatus, requested: Bool = false) -> State {
        switch status {
        case .notDetermined: requested ? .failed : .request
        case .denied, .writeOnly: .settings
        case .restricted: .restricted
        case .fullAccess: .granted
        @unknown default: .restricted
        }
    }

    func refresh() async {
        guard state != .pending else { return }
        let previous = state
        let status = await AgendaReader.shared.authorizationStatus()
        guard !Task.isCancelled, state == previous else { return }
        state = Self.resolve(status, requested: state == .failed)
    }

    func requestIfNeeded() async {
        await refresh()
        guard !Task.isCancelled, state == .request || state == .failed, SessionActivity.current.active else { return }
        state = .pending
        let granted = try? await EKEventStore().requestFullAccessToEvents()
        state = granted == true ? .granted : Self.resolve(await AgendaReader.shared.authorizationStatus(), requested: true)
    }
}

// EventKit queries are synchronous. Return only value snapshots to the UI.
private actor AgendaReader {
    static let shared = AgendaReader()
    private lazy var store = EKEventStore()

    func authorizationStatus() -> EKAuthorizationStatus { EKEventStore.authorizationStatus(for: .event) }

    func read(schedule: Bool) -> (AgendaEntry?, Date)? {
        guard authorizationStatus() == .fullAccess else { return nil }
        let now = Date()
        let calendar = Calendar.current
        let limit = schedule ? calendar.dateInterval(of: .day, for: now)?.end
            : calendar.date(byAdding: .day, value: 7, to: now)
        guard let limit, !Task.isCancelled else { return nil }
        let predicate = store.predicateForEvents(withStart: now, end: limit, calendars: nil)
        let entries = store.events(matching: predicate).compactMap { event -> AgendaEntry? in
            guard event.status != .canceled, let start = event.startDate, let end = event.endDate,
                  event.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) != true
            else { return nil }
            let title = event.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return AgendaEntry(title: title.isEmpty ? "无标题日程" : title, start: start, end: end,
                               allDay: event.isAllDay, color: Color(nsColor: event.calendar?.color ?? .systemBlue))
        }
        return (AgendaEntry.next(in: entries, schedule: schedule, now: now, until: limit), now)
    }
}

struct AgendaWidget: View {
    @Environment(\.searchPaused) private var paused
    let schedule: Bool
    let preview: Bool
    private let access = AgendaAccess.shared
    @State private var result: (AgendaEntry?, Date)?
    @State private var refresh = 0

    var body: some View {
        Group {
            if preview {
                row(date: .now, color: LumenStyle.amber, title: "示例 · 项目例会",
                    detail: schedule ? "10:00 – 10:30" : "明天 10:00 – 10:30")
            } else {
                live
                    .searchTask(id: refresh) {
                        if access.state != .granted { await access.refresh() }
                    }
                    .onChange(of: schedule) {
                        result = nil
                        refresh += 1
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)
                        .debounce(for: .milliseconds(250), scheduler: RunLoop.main)) { _ in refresh += 1 }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        refresh += 1
                    }
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var name: String { schedule ? "我的日程" : "下个日程" }

    private enum DetailTone { case normal, actionable, warning, loading }

    @ViewBuilder private var live: some View {
        switch access.state {
        case .pending:
            row(title: name, detail: "等待日历授权…", tone: .loading)
        case .restricted:
            row(title: name, detail: "日历访问受限", tone: .warning)
        case .settings:
            Button {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Calendars")!)
            } label: {
                row(title: name, detail: "打开日历权限设置 ↗", tone: .actionable)
            }.buttonStyle(.plain).focusable(false)
        case .request, .failed:
            Button {
                Task { await access.requestIfNeeded() }
            } label: {
                row(title: name,
                    detail: access.state == .failed ? "授权失败，点按重试" : "点按允许访问日历",
                    tone: access.state == .failed ? .warning : .actionable)
            }.buttonStyle(.plain).focusable(false)
        case .granted:
            events.searchTask(id: refresh) {
                repeat {
                    let next = await AgendaReader.shared.read(schedule: schedule)
                    guard !Task.isCancelled else { return }
                    result = next
                    if next == nil { await access.refresh() }
                    try? await Task.sleep(for: .seconds(60))
                } while !Task.isCancelled
            }
            .onChange(of: paused) { if paused { result = nil } }
            .onDisappear { result = nil }
        }
    }

    @ViewBuilder private var events: some View {
        if let (entry, now) = result {
            if let entry {
                row(date: now, color: entry.color, title: entry.title,
                    detail: entry.time(schedule: schedule, now: now, calendar: .current))
            } else {
                row(date: now, title: name, detail: schedule ? "今天暂无后续日程" : "未来 7 天暂无日程")
            }
        } else {
            row(title: name, detail: "正在读取…", tone: .loading)
        }
    }

    private func row(date: Date = .now, color: Color? = nil, title: String, detail: String,
                     tone: DetailTone = .normal) -> some View {
        let barColor: Color = switch tone {
        case .warning: LumenStyle.amber
        case .actionable: LumenStyle.accent
        case .normal, .loading: color ?? LumenStyle.secondary.opacity(0.45)
        }
        let detailColor: Color = switch tone {
        case .normal, .loading: LumenStyle.secondary
        case .actionable: LumenStyle.accent
        case .warning: LumenStyle.amber
        }
        return HStack(spacing: 9) {
            if tone == .loading {
                ProgressView().controlSize(.small).frame(width: schedule ? 30 : 18)
            } else if schedule {
                VStack(spacing: 0) {
                    Text("\(Calendar.current.component(.month, from: date))月")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(LumenStyle.coral)
                    Text("\(Calendar.current.component(.day, from: date))")
                        .font(.system(size: 23, weight: .medium, design: .rounded))
                        .foregroundStyle(LumenStyle.ink)
                }
                .frame(width: 30)
            } else {
                Capsule().fill(barColor).frame(width: 3, height: 36)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).font(.system(size: 12, weight: .semibold)).foregroundStyle(LumenStyle.ink)
                HStack(spacing: 3) {
                    if tone == .warning {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
                    }
                    Text(verbatim: detail).monospacedDigit().minimumScaleFactor(0.85)
                }
                .font(.system(size: 11, weight: tone == .actionable ? .medium : .regular))
                .foregroundStyle(detailColor)
            }
        }
        .widgetRow()
        .accessibilityElement(children: .combine)
    }
}
