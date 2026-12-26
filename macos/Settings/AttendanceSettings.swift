import SwiftUI

struct AttendanceSettings: View {
    let reminder: AttendanceReminder
    @State private var editing = false
    @State private var start = ""
    @State private var end = ""
    @State private var error: String?

    private var enabled: Bool { reminder.schedule.since != nil }
    private var arrival: String { AttendanceSchedule.time(reminder.schedule.start) }
    private var departure: String { AttendanceSchedule.time(reminder.schedule.end) }

    var body: some View {
        SettingsSection(title: "上下班提醒") {
            HStack(spacing: 12) {
                settingsCaption("工作日打卡", "北京时间上班前 10 分钟、下班前 10 秒提醒。周末和节假日休息，调休补班照常提醒。")
                Spacer()
                Toggle("工作日打卡", isOn: Binding(get: { enabled || editing }, set: { on in
                    if on { edit() }
                    else if enabled { save(enabled: false) }
                    else { cancel() }
                }))
                .labelsHidden().toggleStyle(.switch).tint(LumenStyle.primary)
            }
            .padding(.vertical, 8).frame(minHeight: SettingsLayout.rowHeight)
            if editing {
                Divider()
                HStack(spacing: 10) {
                    Text("上班")
                    TextField("HH:mm", text: $start).accessibilityLabel("上班时间").frame(width: 76)
                    Text("下班")
                    TextField("HH:mm", text: $end).accessibilityLabel("下班时间").frame(width: 76)
                    Spacer()
                    Button("取消", action: cancel).buttonStyle(LumenButton(.secondary))
                    Button("保存") { save(enabled: true) }.buttonStyle(LumenButton(.primary))
                }
                .monospacedDigit().textFieldStyle(.roundedBorder)
                .onSubmit { save(enabled: true) }
                .frame(minHeight: SettingsLayout.rowHeight)
            } else if enabled {
                Divider()
                HStack {
                    settingsCaption("上班 \(arrival)    下班 \(reminder.schedule.end < reminder.schedule.start ? "次日 " : "")\(departure)",
                                    reminder.dayStatus).monospacedDigit()
                    Spacer()
                    Button("修改时间", action: edit).buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }.padding(.vertical, 8).frame(minHeight: SettingsLayout.rowHeight)
            }
            if let message = error ?? reminder.error {
                settingsNotice(message, kind: .error).padding(.bottom, 10)
            }
        }
    }

    private func edit() {
        start = arrival
        end = departure
        error = nil
        editing = true
    }

    private func cancel() {
        editing = false
        error = nil
    }

    private func save(enabled: Bool) {
        do {
            try reminder.configure(start: enabled ? start : arrival, end: enabled ? end : departure, enabled: enabled)
            cancel()
        } catch { self.error = error.localizedDescription }
    }
}
