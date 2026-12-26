import Foundation

extension Hit {
    var developerTool: DeveloperTool? {
        guard kind == .command, path.hasPrefix("lumen:") else { return nil }
        return DeveloperTool(rawValue: String(path.dropFirst("lumen:".count)))
    }
}

enum DeveloperTool: String, CaseIterable, Sendable {
    case timestamp = "ts", json, base64 = "b64", jwt, cron

    var hit: Hit {
        let title = switch self {
        case .timestamp: "时间戳转换"
        case .json: "JSON 格式化"
        case .base64: "Base64 编解码"
        case .jwt: "JWT 解码"
        case .cron: "Cron 表达式解析"
        }
        return Hit(title: title, path: "lumen:" + rawValue, kind: .command)
    }

    var aliases: [String] {
        switch self {
        case .timestamp: [rawValue, "timestamp", "时间戳"]
        case .json: [rawValue]
        case .base64: [rawValue, "base64"]
        case .jwt: [rawValue, "jwt解码", "jwt解析"]
        case .cron: [rawValue, "crontab", "cron表达式", "定时任务"]
        }
    }

    var icon: String {
        switch self {
        case .timestamp: "clock"
        case .json: "curlybraces"
        case .base64: "chevron.left.forwardslash.chevron.right"
        case .jwt: "key.fill"
        case .cron: "timer"
        }
    }

    var help: String {
        switch self {
        case .timestamp: "转换秒、毫秒、北京时间和 UTC"
        case .json: "校验、格式化、折叠或压缩 JSON"
        case .base64: "在 UTF-8 文本和 Base64 之间转换"
        case .jwt: "本地解码 JWT Header、Payload 与过期状态"
        case .cron: "解析 5/6 段 Cron 表达式并预测未来 5 次触发时间"
        }
    }

    static func query(_ text: String) -> (tool: Self, input: String?)? {
        guard let word = Search.commandWord(in: text[...]) else { return nil }
        let command = word.lowercased()
        let options = Search.commandOptionsSnapshot()
        let hasInput = word.endIndex != text.endIndex
        if hasInput {
            guard let tool = allCases.first(where: { tool in
                let opt = options[tool.hit.path] ?? .default
                return Search.activeInlineTriggers(for: tool.hit, option: opt).contains(command)
            }) else { return nil }
            return (tool, String(text[text.index(after: word.endIndex)...]))
        }
        guard let tool = allCases.first(where: { tool in
            let opt = options[tool.hit.path] ?? .default
            guard opt.enabled else { return false }
            if tool.hit.title.lowercased() == command { return true }
            if opt.inlineEnabled && !opt.inlineTrigger.isEmpty && opt.inlineTrigger == command { return true }
            if opt.aliasesCustomized {
                return opt.aliases.contains { $0.lowercased() == command }
            }
            return tool.aliases.contains(command)
        }) else { return nil }
        return (tool, nil)
    }

    static func detect(_ text: String) -> Hit? {
        guard (2...1_048_576).contains(text.utf8.count) else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: Hit
        if (value.first == "{" && value.last == "}") || (value.first == "[" && value.last == "]") {
            guard (try? Self.json.convert(value, mode: .compact)) != nil else { return nil }
            result = Self.json.hit
        } else if value.utf8.count == 10 || value.utf8.count == 13,
                  value.first != "0", value.utf8.allSatisfy({ (48...57).contains($0) }) {
            result = Self.timestamp.hit
        } else if JWTDecoded.looksLikeJWT(value) {
            result = Self.jwt.hit
        } else if CronExpression.looksLikeCron(value) {
            result = Self.cron.hit
        } else {
            guard value.utf8.count >= 4, value.utf8.count.isMultiple(of: 4),
                  value.utf8.contains(where: { (65...90).contains($0) || $0 == 61 || $0 == 43 || $0 == 47 }),
                  let bytes = base64Bytes(value), let decoded = String(data: bytes, encoding: .utf8),
                  !decoded.isEmpty, decoded.unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\r" || $0 == "\t"
                  }) else { return nil }
            result = Self.base64.hit
        }
        guard Search.commandOption(for: result).enabled else { return nil }
        result.detectedInput = value
        return result
    }

    private static func base64Bytes(_ source: String) -> Data? {
        guard !source.isEmpty, let bytes = Data(base64Encoded: source),
              bytes.base64EncodedString() == source else { return nil }
        return bytes
    }

    enum Mode: String, Sendable {
        case pretty = "格式化", compact = "压缩", auto = "自动", encode = "编码", decode = "解码",
             beijing = "北京时间", utc = "UTC"
    }

    struct Output: Sendable {
        let title: String
        let text: String
        var times: [(label: String, value: String)] = []
        var json: JSONLines?
        var language: String?
        var jwt: JWTDecoded?
        var cron: CronResult?
    }

    func convert(_ text: String, mode: Mode, now: Date = Date()) throws -> Output {
        guard text.utf8.count <= 1024 * 1024 else { throw LumenError("请将输入控制在 1 MiB 以内") }
        switch self {
        case .timestamp:
            return try Self.timestamp(text, now: now)
        case .json:
            var valid = false
            guard !text.utf8.contains(0), let result = lumen_format_json(text, mode != .compact, &valid)
            else { throw LumenError("JSON 含有无效字符") }
            defer { lumen_free(result) }
            let output = String(cString: result)
            guard valid else { throw LumenError(output) }
            return Output(title: "JSON 校验通过", text: output,
                          json: mode == .compact ? nil : JSONLines(output), language: "JSON")
        case .base64:
            if mode != .encode {
                let source = text.filter { !$0.isWhitespace }
                if let bytes = Self.base64Bytes(source) {
                    if let decoded = String(data: bytes, encoding: .utf8) {
                        return Output(title: "已解码为 UTF-8", text: decoded,
                                      language: CodeHighlight.language(for: decoded))
                    }
                    if mode == .decode { throw LumenError("解码结果不是 UTF-8 文本") }
                } else if mode == .decode {
                    throw LumenError("无效的 Base64，请检查字符和末尾的填充")
                }
            }
            return Output(title: "已编码为 Base64", text: Data(text.utf8).base64EncodedString())
        case .jwt:
            let decoded = try JWTDecoded.decode(text, now: now)
            return Output(title: "\(decoded.algorithm) · \(decoded.status.label)",
                          text: decoded.copyText, jwt: decoded)
        case .cron:
            let expression = try CronExpression.parse(text)
            let evaluated = expression.evaluate(now: now, useUTC: mode == .utc)
            return Output(title: evaluated.summary, text: evaluated.copyText, cron: evaluated)
        }
    }

    private static func timestamp(_ input: String, now: Date) throws -> Output {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let millis: Int64
        let fromNumber: Bool
        if text.isEmpty || text.lowercased() == "now" {
            millis = Int64((now.timeIntervalSince1970 * 1000).rounded())
            fromNumber = false
        } else if let date = formatter.date(from: text), formatter.string(from: date) == text {
            millis = Int64((date.timeIntervalSince1970 * 1000).rounded())
            fromNumber = false
        } else {
            let suffix = text.hasSuffix("ms") ? 2 : text.hasSuffix("s") ? 1 : 0
            let digits = text.dropLast(suffix)
            guard let n = Int64(digits) else {
                throw LumenError("请输入秒、毫秒、now 或北京时间 yyyy-MM-dd HH:mm:ss")
            }
            let isMillis = suffix == 2 || (suffix == 0 && n.magnitude >= 100_000_000_000)
            let (value, overflow) = n.multipliedReportingOverflow(by: isMillis ? 1 : 1000)
            guard !overflow, (-62_135_596_800_000...253_402_300_799_999).contains(value) else {
                throw LumenError("时间戳超出可显示范围")
            }
            millis = value
            fromNumber = true
        }
        let date = Date(timeIntervalSince1970: Double(millis) / 1000)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let beijing = formatter.string(from: date)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let seconds = String(millis / 1000 - (millis % 1000 < 0 ? 1 : 0))
        return Output(title: fromNumber ? "北京时间" : "秒级时间戳", text: fromNumber ? beijing : seconds,
                      times: [("北京时间", beijing), ("UTC", formatter.string(from: date)),
                              ("秒级时间戳", seconds), ("毫秒时间戳", String(millis))])
    }
}

struct JSONLines: Sendable {
    let text: [Substring]
    private(set) var end: [Int: Int] = [:]

    init(_ pretty: String) {
        text = pretty.split(separator: "\n")
        var stack = [Int]()
        for (i, line) in text.enumerated() {
            if line.last == "{" || line.last == "[" {
                stack.append(i)
            } else if let first = line.first(where: { $0 != " " }), first == "}" || first == "]",
                      let start = stack.popLast() {
                end[start] = i
            }
        }
    }

    func visible(_ folded: Set<Int>) -> [Int] {
        var rows = [Int]()
        var index = 0
        while index < text.count {
            rows.append(index)
            if folded.contains(index), let last = end[index] { index = last }
            index += 1
        }
        return rows
    }
}
