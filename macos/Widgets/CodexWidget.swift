import SwiftUI

struct CodexWindow: Codable, Sendable {
    let remaining: Int
    let minutes: Int?
    let reset: Date?

    var active: Bool { (reset ?? .distantFuture) > .now }

    var period: String {
        guard let minutes, minutes > 0 else { return "额度" }
        if minutes == 10080 { return "每周" }
        if minutes == 1440 { return "每天" }
        if minutes.isMultiple(of: 60) { return "\(minutes / 60) 小时" }
        return "\(minutes) 分钟"
    }

    var resetTime: String {
        guard let reset else { return "时间未知" }
        let calendar = Calendar.current
        let time = String(format: "%02d:%02d", calendar.component(.hour, from: reset), calendar.component(.minute, from: reset))
        if calendar.isDateInToday(reset) { return time }
        return "\(calendar.component(.month, from: reset))/\(calendar.component(.day, from: reset)) " + time
    }
}

struct CodexReply: Decodable {
    private struct Window: Decodable {
        let usedPercent: Int?
        let windowDurationMins: Int?
        let resetsAt: TimeInterval?
    }
    private struct Limits: Decodable {
        let limitId: String?
        let primary: Window?
        let secondary: Window?
    }
    private struct Result: Decodable {
        struct Buckets: Decodable { let codex: Limits? }
        let rateLimitsByLimitId: Buckets?
        let rateLimits: Limits?
    }

    let id: Int
    private let method: String?
    private let result: Result?
    var windows: [CodexWindow] {
        guard let limits = result?.rateLimitsByLimitId?.codex ?? result?.rateLimits,
              limits.limitId == nil || limits.limitId == "codex" else { return [] }
        return [limits.primary, limits.secondary].compactMap { window in
            guard let window, let used = window.usedPercent else { return nil }
            let reset = window.resetsAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            return CodexWindow(remaining: 100 - min(100, max(0, used)), minutes: window.windowDurationMins, reset: reset)
        }
    }

    static func fetch() async throws -> [CodexWindow] {
        let paths = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex"
        ]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw LumenError("未找到 Codex CLI")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["app-server"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.environment = ["HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(),
                               "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"]
        return try await readLimits(using: process)
    }

    static func readLimits(using process: Process) async throws -> [CodexWindow] {
        let session = try ProcessSession<Self>(process, limit: 1024 * 1024) { data in
            // Server requests can reuse our numeric IDs but always have a method.
            guard let reply = try? JSONDecoder().decode(Self.self, from: data),
                  reply.method == nil, reply.id == 1 || reply.id == 2 else { return nil }
            return reply
        }
        defer { session.stop() }
        let deadline = ContinuousClock.now + .seconds(12)
        func send(_ message: String) async throws -> Self {
            try await session.request(Data((message + "\n").utf8), deadline: deadline)
        }
        let ready = try await send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"lumen","title":"Lumen","version":"1"}}}"#)
        guard ready.id == 1, ready.result != nil else { throw LumenError("暂时无法读取用量") }
        let reply = try await send("""
        {"method":"initialized"}
        {"id":2,"method":"account/rateLimits/read"}
        """)
        guard reply.id == 2, !reply.windows.isEmpty else { throw LumenError("请检查登录或额度") }
        return reply.windows
    }
}

@MainActor @Observable
final class CodexUsage {
    private struct Snapshot: Codable {
        let windows: [CodexWindow]
        let updatedAt: Date
    }

    private let store: Store
    private var last: Snapshot?
    private(set) var error: String?
    private var loading = false
    private(set) var nextRefresh = Date.distantPast

    init(store: Store) throws {
        self.store = store
        let raw = try store.get("codex_usage_cache")
        if let saved = try? JSONDecoder().decode(Snapshot.self, from: Data(raw.utf8)),
           saved.updatedAt <= .now, (1...2).contains(saved.windows.count),
           saved.windows.allSatisfy({ (0...100).contains($0.remaining) && ($0.minutes ?? 1) > 0 }) {
            last = saved
        }
    }

    var windows: [CodexWindow] { last?.windows.filter(\.active) ?? [] }

    var help: String {
        let action = error.map { "\($0)，点按重试" } ?? (loading ? "正在后台刷新" : "刷新 Codex 剩余用量")
        guard let last, !windows.isEmpty else { return action }
        return "上次更新 \(last.updatedAt.formatted(date: .abbreviated, time: .shortened)) · \(action)"
    }

    func retry() { nextRefresh = .distantPast }

    func refresh(force: Bool = false, fetch: @escaping @Sendable () async throws -> [CodexWindow] = CodexReply.fetch) async {
        guard !Task.isCancelled, !loading, force || Date.now >= nextRefresh else { return }
        loading = true
        defer { loading = false }
        error = nil
        do {
            let fresh = try await fetch().filter(\.active)
            try Task.checkCancellation()
            guard !fresh.isEmpty else { throw LumenError("等待额度重置") }
            let snapshot = Snapshot(windows: fresh, updatedAt: .now)
            last = snapshot
            do {
                try store.set("codex_usage_cache", String(decoding: JSONEncoder().encode(snapshot), as: UTF8.self))
            } catch {
                self.error = "无法保存用量缓存"
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            LumenLog.codex.error("Usage request failed, code \((error as NSError).code)")
            self.error = (error as? LumenError)?.message ?? "暂时无法读取用量"
        }
        let now = Date.now
        nextRefresh = now.addingTimeInterval(60)
        for reset in windows.compactMap(\.reset) {
            nextRefresh = min(nextRefresh, reset)
        }
    }
}

struct CodexWidget: View {
    let usage: CodexUsage
    let preview: Bool
    @State private var refreshID = 0

    var body: some View {
        let windows = usage.windows
        Button { usage.retry(); refreshID &+= 1 } label: {
            Group {
                if preview {
                    CodexCard(windows: [CodexWindow(remaining: 78, minutes: 10080, reset: nil)], preview: true)
                } else if !windows.isEmpty {
                    CodexCard(windows: windows, warning: usage.error != nil)
                } else if let error = usage.error {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Image(systemName: WidgetKind.codex.symbol).foregroundStyle(WidgetKind.codex.tint)
                            Text("Codex 用量").font(.system(size: 12, weight: .semibold)).foregroundStyle(LumenStyle.ink)
                        }
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
                            Text(verbatim: error)
                        }.font(.system(size: 11)).foregroundStyle(LumenStyle.amber)
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Codex 用量").font(.system(size: 12, weight: .semibold)).foregroundStyle(LumenStyle.ink)
                            Text("正在读取…").font(.system(size: 11)).foregroundStyle(LumenStyle.secondary)
                        }
                    }
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8).widgetRow()
        }
        .buttonStyle(.plain).focusable(false)
        .help(preview ? "Codex 用量示例" : usage.help)
        .searchTask(id: preview ? nil : refreshID) {
            guard !preview else { return }
            while !Task.isCancelled {
                await usage.refresh()
                try? await Task.sleep(for: .seconds(max(1, usage.nextRefresh.timeIntervalSinceNow)))
            }
        }
    }
}

struct CodexCard: View {
    let windows: [CodexWindow]
    var preview = false
    var warning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if windows.count == 1, let window = windows.first {
            let reset = window.reset == nil ? "未提供重置时间" : "\(window.resetTime) 重置"
            let detail = preview ? "示例 · 添加后自动刷新" : reset
            let tint = window.remaining <= 10 ? LumenStyle.amber : LumenStyle.mint
            HStack(spacing: 8) {
                ZStack {
                    Circle().stroke(Color.primary.opacity(0.12), lineWidth: 4)
                    Circle().trim(from: 0, to: CGFloat(window.remaining) / 100)
                        .stroke(tint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(window.remaining)%").font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(LumenStyle.ink)
                        .contentTransition(.numericText())
                }
                .frame(width: 40, height: 40).padding(2).accessibilityHidden(true)
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: window.remaining)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Codex · \(window.period)剩余").font(.system(size: 12, weight: .semibold)).foregroundStyle(LumenStyle.ink)
                    HStack(spacing: 3) {
                        if warning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LumenStyle.amber) }
                        Text(detail)
                    }.font(.system(size: 11)).monospacedDigit().foregroundStyle(LumenStyle.secondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Codex \(window.period)剩余 \(window.remaining)%，\(detail)")
            .accessibilityHint(warning ? "请点按重试" : "")
        } else {
            VStack(spacing: 2) {
                HStack {
                    Text("Codex 剩余").fontWeight(.semibold).foregroundStyle(LumenStyle.ink)
                    if warning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LumenStyle.amber) }
                    Spacer()
                    Text("重置时间").foregroundStyle(LumenStyle.secondary)
                }
                Grid(alignment: .trailing, horizontalSpacing: 4, verticalSpacing: 2) {
                    ForEach(windows.indices, id: \.self) { i in
                        let window = windows[i]
                        let color = window.remaining <= 10 ? LumenStyle.amber : LumenStyle.mint
                        GridRow {
                            Text(window.period).foregroundStyle(LumenStyle.ink).gridColumnAlignment(.leading)
                            Text("\(window.remaining)%").bold().foregroundStyle(color).contentTransition(.numericText())
                            GeometryReader { bar in
                                if bar.size.width >= 20 {
                                    Capsule().fill(Color.primary.opacity(0.12))
                                    Capsule().fill(color.gradient).frame(width: bar.size.width * CGFloat(window.remaining) / 100)
                                }
                            }.frame(height: 3.5).layoutPriority(-1).accessibilityHidden(true)
                            Text(window.resetTime).foregroundStyle(LumenStyle.secondary)
                        }
                    }
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: windows.map(\.remaining))
            }.font(.system(size: 11)).monospacedDigit()
        }
    }
}
