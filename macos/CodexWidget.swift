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
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        let (bytes, feed) = AsyncStream<UInt8>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(12))
            feed.finish()
            guard process.isRunning else { return }
            process.terminate()
            try await Task.sleep(for: .seconds(1))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        process.terminationHandler = { _ in timeout.cancel() }
        try process.run()
        // FileHandle.bytes shares a serial reader with the long-lived Now Playing stream.
        reader.readabilityHandler = { file in
            let data = file.availableData
            if data.isEmpty { feed.finish() }
            for byte in data { feed.yield(byte) }
        }
        defer {
            reader.readabilityHandler = nil
            try? writer.close()
        }
        func send(_ message: String) throws {
            try writer.write(contentsOf: Data((message + "\n").utf8))
        }
        // Keep stdin open until the reply. Codex shuts down on EOF.
        try send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"lumen","title":"Lumen","version":"1"}}}"#)
        let decoder = JSONDecoder()
        for try await line in bytes.lines {
            guard let reply = try? decoder.decode(Self.self, from: Data(line.utf8)) else { continue }
            if reply.id == 1, reply.result != nil {
                try send(#"{"method":"initialized"}"#)
                try send(#"{"id":2,"method":"account/rateLimits/read"}"#)
            } else if reply.id == 2 {
                let windows = reply.windows
                guard !windows.isEmpty else { throw LumenError("请检查登录或额度") }
                return windows
            } else if reply.id == 1 { break }
        }
        throw LumenError("暂时无法读取用量")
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

    func refresh(force: Bool = false, fetch: @escaping @Sendable () async throws -> [CodexWindow] = CodexReply.fetch) async {
        guard !loading, force || Date.now >= nextRefresh else { return }
        loading = true
        error = nil
        do {
            let fresh = try await Task.detached(priority: .utility, operation: fetch).value.filter(\.active)
            guard !fresh.isEmpty else { throw LumenError("等待额度重置") }
            let snapshot = Snapshot(windows: fresh, updatedAt: .now)
            last = snapshot
            do {
                try store.set("codex_usage_cache", String(decoding: JSONEncoder().encode(snapshot), as: UTF8.self))
            } catch {
                self.error = "无法保存用量缓存"
            }
        } catch {
            self.error = (error as? LumenError)?.message ?? "暂时无法读取用量"
        }
        let now = Date.now
        nextRefresh = now.addingTimeInterval(60)
        for reset in windows.compactMap(\.reset) {
            nextRefresh = min(nextRefresh, reset)
        }
        loading = false
    }
}

struct CodexWidget: View {
    let usage: CodexUsage
    let preview: Bool

    var body: some View {
        let windows = usage.windows
        Button { Task { await usage.refresh(force: true) } } label: {
            Group {
                if preview {
                    CodexCard(windows: [CodexWindow(remaining: 78, minutes: 10080, reset: nil)], preview: true)
                } else if !windows.isEmpty {
                    CodexCard(windows: windows, warning: usage.error != nil)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Codex 用量", systemImage: WidgetKind.codex.symbol)
                        Text(usage.error ?? "正在读取…").foregroundStyle(.secondary)
                    }
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8).widgetRow()
        }
        .buttonStyle(.plain).focusable(false)
        .help(preview ? "Codex 用量示例" : usage.help)
        .searchTask(id: preview) {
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
            HStack(spacing: 8) {
                ZStack {
                    Circle().stroke(Color.primary.opacity(0.12), lineWidth: 4)
                    Circle().trim(from: 0, to: CGFloat(window.remaining) / 100)
                        .stroke(window.remaining <= 10 ? Color.orange : .mint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(window.remaining)%").font(.system(size: 12, weight: .bold, design: .rounded))
                        .contentTransition(.numericText())
                }
                .frame(width: 40, height: 40).padding(2).accessibilityHidden(true)
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: window.remaining)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Codex · \(window.period)剩余").font(.system(size: 12, weight: .semibold))
                    HStack(spacing: 3) {
                        if warning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        Text(detail)
                    }.font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Codex \(window.period)剩余 \(window.remaining)%，\(detail)")
            .accessibilityHint(warning ? "请点按重试" : "")
        } else {
            VStack(spacing: 2) {
                HStack {
                    Text("Codex 剩余").fontWeight(.semibold)
                    if warning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Spacer()
                    Text("重置时间").foregroundStyle(.secondary)
                }
                Grid(alignment: .trailing, horizontalSpacing: 4, verticalSpacing: 2) {
                    ForEach(windows.indices, id: \.self) { i in
                        let window = windows[i]
                        let color = window.remaining <= 10 ? Color.orange : LumenStyle.accent
                        GridRow {
                            Text(window.period).gridColumnAlignment(.leading)
                            Text("\(window.remaining)%").bold().foregroundStyle(color).contentTransition(.numericText())
                            GeometryReader { bar in
                                if bar.size.width >= 20 {
                                    Capsule().fill(Color.primary.opacity(0.1))
                                    Capsule().fill(color.gradient).frame(width: bar.size.width * CGFloat(window.remaining) / 100)
                                }
                            }.frame(height: 3).layoutPriority(-1).accessibilityHidden(true)
                            Text(window.resetTime).foregroundStyle(.secondary)
                        }
                    }
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: windows.map(\.remaining))
            }.font(.system(size: 11)).monospacedDigit()
        }
    }
}
