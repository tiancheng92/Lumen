import SwiftUI

final class AttendancePanel: NSPanel {
    private let reminder: AttendanceReminder
    override var canBecomeKey: Bool { true }

    init(reminder: AttendanceReminder) {
        self.reminder = reminder
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "上下班打卡提醒"
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        worksWhenModal = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            reminder.respond(snooze: true)
        } else {
            super.sendEvent(event)
        }
    }

    func show(_ punches: [AttendanceSchedule.Punch]) {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let width = min(728, area.width - 24)
        let height = min(area.height - 24, 178 + CGFloat(min(punches.count, 2)) * 142)
        let frame = NSRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height)
        contentView = NSHostingView(rootView: AttendanceCard(reminder: reminder, punches: punches))
        setFrame(frame, display: true)
        orderFrontRegardless()
    }
}

private struct AttendanceCard: View {
    let reminder: AttendanceReminder
    let punches: [AttendanceSchedule.Punch]

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = WorkdayCalendar.beijing.timeZone
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var evening: Bool { punches.last?.leaving == true }
    private var accent: Color { evening ? .neonPink : .neonBlue }
    private var edge: Color { evening ? .neonBlue : .neonPink }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(punches) { punch in
                        row(punch).frame(height: 142)
                    }
                }
            }.scrollBounceBehavior(.basedOnSize)
            if let error = reminder.error {
                Text(error).font(.caption).foregroundStyle(LumenStyle.coral).padding(.bottom, 8)
            }
        }
        .foregroundStyle(.white)
        .background {
            AttendanceOrbit(accent: accent, edge: edge)
                .frame(height: 320).frame(maxHeight: .infinity, alignment: .top)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0.3), .init(color: .white, location: 0.6)],
                                     startPoint: .leading, endPoint: .trailing))
        }
        .background(LinearGradient(colors: [accent.opacity(0.10), .clear, edge.opacity(0.07)], startPoint: .topLeading, endPoint: .bottomTrailing))
        .background(Color.night)
        .clipShape(Bevel(cut: 26))
        .overlay {
            Bevel(cut: 26).stroke(LinearGradient(colors: [accent, accent.opacity(0.24), edge],
                                                startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 2)
            HStack {
                Capsule().fill(accent).frame(width: 3, height: 72).shadow(color: accent, radius: 7)
                Spacer()
                Capsule().fill(edge).frame(width: 3, height: 72).shadow(color: edge, radius: 7)
            }.allowsHitTesting(false)
        }
        .environment(\.colorScheme, .dark)
    }

    private var stripes: some View {
        HStack(spacing: 3) {
            ForEach(0..<4) { i in
                Rectangle().fill(accent.opacity(1 - 0.19 * Double(i))).frame(width: 5, height: 12)
            }
        }
        .transformEffect(CGAffineTransform(a: 1, b: 0, c: -0.35, d: 1, tx: 2, ty: 0))
        .accessibilityHidden(true)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 12) {
                stripes
                Text("LUMEN").font(.system(size: 14, weight: .black, design: .rounded).italic()).tracking(3)
                Text("/").foregroundStyle(accent.opacity(0.65))
                Text("北京时间").font(.system(size: 13, weight: .semibold))
                Text("UTC+8").font(.system(size: 11, design: .monospaced)).foregroundStyle(accent)
            }
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let time = Self.clock.string(from: tick.date)
                luminousDigits(time)
                    .frame(width: 332, height: 86)
                    .accessibilityElement().accessibilityLabel(time)
            }
        }
        .padding(.leading, 34).frame(maxWidth: .infinity, minHeight: 178, alignment: .leading)
        .clipped()
    }

    private func luminousDigits(_ time: String) -> some View {
        let color = accent
        return Canvas { context, _ in
            let segments = [0x3f, 0x06, 0x5b, 0x4f, 0x66, 0x6d, 0x7d, 0x07, 0x7f, 0x6f]
            let bar = Path { path in
                path.addLines([CGPoint(x: 0, y: 0), CGPoint(x: 4, y: -4), CGPoint(x: 26, y: -4),
                               CGPoint(x: 30, y: 0), CGPoint(x: 26, y: 4), CGPoint(x: 4, y: 4)])
                path.closeSubpath()
            }
            let origins = [(1, 0), (32, 1), (32, 33), (1, 64), (0, 33), (0, 1), (1, 32)]
            var digits = Path()
            var x: CGFloat = 4
            for character in time {
                if let digit = character.wholeNumberValue {
                    for (i, point) in origins.enumerated() where segments[digit] & (1 << i) != 0 {
                        let horizontal = i == 0 || i == 3 || i == 6
                        let transform = CGAffineTransform(translationX: x + CGFloat(point.0), y: 4 + CGFloat(point.1))
                        digits.addPath(bar, transform: horizontal ? transform : transform.rotated(by: .pi / 2))
                    }
                    x += 48
                } else {
                    for y in [18, 45] {
                        digits.addRect(CGRect(x: x, y: CGFloat(y), width: 8, height: 8))
                    }
                    x += 16
                }
            }
            let slanted = digits.applying(CGAffineTransform(a: 1, b: 0, c: -0.10, d: 1, tx: 8, ty: 0))
            context.fill(slanted, with: .linearGradient(Gradient(colors: [.white, color]),
                                                       startPoint: .zero, endPoint: CGPoint(x: 0, y: 72)))
            let second = Int(time.suffix(2)) ?? 0
            for i in 0..<60 {
                let mark = CGRect(x: CGFloat(i) * 5.25 + 1, y: 81, width: 3, height: i % 5 == 0 ? 5 : 3)
                context.fill(Path(mark), with: .color(i <= second ? color : color.opacity(0.28)))
            }
        }
        .shadow(color: color.opacity(0.55), radius: 7)
    }

    private func row(_ punch: AttendanceSchedule.Punch) -> some View {
        let calendar = WorkdayCalendar.beijing
        let day = calendar.dateComponents([.month, .day], from: punch.day)
        let time = Self.clock.string(from: punch.at).prefix(5)
        let overnight = !calendar.isDate(punch.day, inSameDayAs: punch.at)
        return VStack(spacing: 22) {
            HStack(spacing: 14) {
                Text(punch.leaving ? "下班打卡" : "上班打卡")
                    .font(.system(size: 26, weight: .heavy)).tracking(2)
                Text("//").foregroundStyle(accent).font(.system(size: 20, weight: .black).italic())
                Text("\(day.month!) 月 \(day.day!) 日 · \(overnight ? "次日 " : "")\(time)")
                    .font(.system(size: 16, weight: .semibold).monospacedDigit()).foregroundStyle(.white.opacity(0.9))
                Spacer()
            }
            HStack(spacing: 12) {
                Button { reminder.respond(to: punch, snooze: true) } label: {
                    HStack(spacing: 10) {
                        Text("稍后 5 分钟")
                        if punches.count == 1 {
                            Text("ESC").font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 4).padding(.vertical, 2)
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke(.white.opacity(0.45)))
                        }
                    }
                }
                .help("按 Esc 将全部提醒延后 5 分钟")
                Button("跳过本次") { reminder.respond(to: punch, snooze: false) }
                Spacer(minLength: 0)
                Button { reminder.respond(to: punch, snooze: false) } label: {
                    HStack(spacing: 24) {
                        Text("我已打卡").font(.system(size: 17, weight: .heavy)).tracking(2)
                        Text("❯❯").font(.system(size: 13, weight: .black)).accessibilityHidden(true)
                    }.padding(.horizontal, 8)
                }.buttonStyle(NeonButton(color: accent, primary: true))
            }.buttonStyle(NeonButton(color: accent))
        }
        .padding(.horizontal, 34).padding(.bottom, 22)
    }
}

private extension Color {
    static let neonBlue = Color(red: 0.12, green: 0.97, blue: 1)
    static let neonPink = Color(red: 1, green: 0.22, blue: 0.69)
    static let night = Color(red: 0.018, green: 0.022, blue: 0.068)
}

private struct NeonButton: ButtonStyle {
    let color: Color
    var primary = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var sweep = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = Bevel(cut: 10)
        return configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(primary ? Color.night : .white)
            .padding(.horizontal, 20).frame(height: 44)
            .background {
                shape.fill(primary ? color : color.opacity(hovered ? 0.23 : 0.08))
                if primary && !reduceMotion {
                    LinearGradient(colors: [.white.opacity(0), .white.opacity(0.52), .white.opacity(0)],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: 48).rotationEffect(.degrees(22)).offset(x: sweep ? 280 : -130)
                        .animation(.linear(duration: 2.8).repeatForever(autoreverses: false), value: sweep)
                        .onAppear { sweep = true }
                }
            }
            .clipShape(shape)
            .overlay(shape.stroke(hovered ? .white : color.opacity(0.55), lineWidth: 1))
            .shadow(color: color.opacity(primary ? 0.45 : 0), radius: hovered ? 15 : 8)
            .contentShape(shape)
            .onHover { hovered = $0 }
            .opacity(configuration.isPressed ? 0.66 : 1)
    }
}

private struct Bevel: Shape {
    var cut: CGFloat = 18
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var path = Path()
        path.addLines([.zero, CGPoint(x: w - cut, y: 0), CGPoint(x: w, y: cut),
                       CGPoint(x: w, y: h), CGPoint(x: cut, y: h), CGPoint(x: 0, y: h - cut)])
        path.closeSubpath()
        return path
    }
}
