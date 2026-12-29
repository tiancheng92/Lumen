import Foundation

enum WallpaperValue: Codable, Hashable, Sendable {
    case bool(Bool), number(Double), string(String)

    var raw: Any {
        switch self {
        case .bool(let value): value
        case .number(let value): value
        case .string(let value): value
        }
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else { self = .string(try value.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }

    init?(_ raw: Any?) {
        if let n = raw as? NSNumber, n.doubleValue.isFinite {
            self = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
        } else if let s = raw as? String, s.utf8.count <= 2048 { self = .string(s) }
        else { return nil }
    }
}

struct WallpaperProperty: Identifiable, Sendable {
    enum Kind: String, Sendable {
        case bool, slider, combo, color, textinput, text, group, file, scenetexture, directory, usershortcut
    }
    let id: String
    let title: String
    let kind: Kind
    let initial: WallpaperValue
    let order: Double
    let condition: String
    var bounds: ClosedRange<Double> = 0...100
    var step: Double = 1
    var options: [(title: String, value: WallpaperValue)] = []
    var isPath: Bool { [.file, .directory, .scenetexture, .usershortcut].contains(kind) }
    var heading: Bool { kind == .text || kind == .group }

    static func load(for item: WallpaperItem) -> [Self] {
        guard item.kind == .scene || item.kind == .web else { return [] }
        let url = item.directory.appending(path: "project.json")
        guard url.resolvingSymlinksInPath().path == url.path,
              let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              info.isRegularFile == true, let size = info.fileSize, size < 4 * 1024 * 1024,
              let data = try? Data(contentsOf: url) else { return [] }
        return parse(data).filter { item.kind == .scene || $0.kind != .usershortcut }
    }

    static func parse(_ data: Data) -> [Self] {
        guard let project = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let general = project["general"] as? [String: Any],
              let properties = general["properties"] as? [String: Any], properties.count <= 512 else { return [] }
        let languages = general["localization"] as? [String: Any] ?? [:]
        let tables = ["zh-chs", "zh-cn", "zh-hans", "zh-cht", "en-us"].compactMap { languages[$0] as? [String: Any] }
        func label(_ raw: Any?, _ fallback: String) -> String {
            let key = raw as? String ?? ""
            let text = tables.lazy.compactMap { $0[key] as? String }.first ?? key
            if text.isEmpty || text == "ui_browse_properties_scheme_color" { return fallback }
            return String(text.prefix(160)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func number(_ value: Any?) -> Double? {
            let result = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
            return result?.isFinite == true ? result : nil
        }
        return properties.compactMap { key, raw -> Self? in
            guard !key.isEmpty, key.utf8.count <= 128, !key.contains("\0"),
                  let p = raw as? [String: Any], let type = p["type"] as? String,
                  let kind = Kind(rawValue: type.lowercased()) else { return nil }
            let title = label(p["text"], key == "schemecolor" ? "主题色" : key)
            let initial: WallpaperValue
            switch kind {
            case .text, .group, .usershortcut: initial = .string("")
            case .file, .directory, .scenetexture:
                let path = (p["value"] as? String ?? "").replacingOccurrences(of: "\\", with: "/")
                guard !path.hasPrefix("/"), !path.contains(":"), !path.split(separator: "/").contains("..") else { return nil }
                initial = .string(path)
            case .slider:
                guard let value = number(p["value"]) else { return nil }
                initial = .number(value)
            case .bool:
                guard let value = p["value"] as? Bool else { return nil }
                initial = .bool(value)
            default:
                guard let value = WallpaperValue(p["value"]) else { return nil }
                initial = value
            }
            var item = Self(id: key, title: title, kind: kind, initial: initial,
                            order: number(p["order"]) ?? number(p["index"]) ?? 0,
                            condition: String((p["condition"] as? String ?? "").prefix(512)))
            if kind == .slider {
                let low = number(p["min"]) ?? 0, high = number(p["max"]) ?? 100
                guard low < high, (high - low).isFinite else { return nil }
                item.bounds = low...high
                let step = number(p["step"]) ?? pow(10, -min(6, max(0, number(p["precision"]) ?? 0)))
                guard step > 0, (high - low) / step <= 1e9 else { return nil }
                item.step = min(step, high - low)
            } else if kind == .combo {
                guard let options = p["options"] as? [[String: Any]], options.count <= 256 else { return nil }
                var seen = Set<WallpaperValue>()
                for option in options {
                    guard let value = WallpaperValue(option["value"]), seen.insert(value).inserted else { continue }
                    item.options.append((label(option["label"], String(describing: value.raw)), value))
                }
            }
            return item.heading || item.accepts(initial) ? item : nil
        }.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
    }

    static func rgb(_ text: String) -> [Double]? {
        let parts = text.split(whereSeparator: \.isWhitespace)
        let values = parts.compactMap { Double($0) }
        return parts.count == 3 && values.count == 3 && values.allSatisfy { (0...1).contains($0) } ? values : nil
    }

    func accepts(_ value: WallpaperValue) -> Bool {
        return switch (kind, value) {
        case (.bool, .bool): true
        case (.slider, .number(let n)): bounds.contains(n)
        case (.combo, _): options.contains { $0.value == value }
        case (_, .string(let path)) where isPath:
            path.utf8.count <= 4096 && !path.contains("\0") &&
                (value == initial || (path.hasPrefix("/") && path != "/" && !path.split(separator: "/").contains("..")))
        case (.textinput, .string(let s)): s.utf8.count <= 2048
        case (.color, .string(let s)): Self.rgb(s) != nil
        default: false
        }
    }

    // Treat conditions as data. Unknown expressions leave the control accessible.
    func visible(in values: [String: WallpaperValue]) -> Bool {
        guard !condition.isEmpty else { return true }
        var parser = PropertyCondition(input: condition[...], values: values)
        let result = parser.expression()
        return !parser.input.isEmpty || (result ?? true)
    }
}

extension WallpaperPlan {
    func overrides(for id: String, fields: [WallpaperProperty]) -> [String: WallpaperValue] {
        guard let saved = properties[id] else { return [:] }
        var result = [String: WallpaperValue]()
        for field in fields {
            if let value = saved[field.id], field.accepts(value), value != field.initial { result[field.id] = value }
        }
        return result
    }
}


private struct PropertyCondition {
    var input: Substring
    let values: [String: WallpaperValue]

    mutating func take(_ token: String) -> Bool {
        input = input.drop(while: \.isWhitespace)
        guard input.hasPrefix(token) else { return false }
        input = input.dropFirst(token.count)
        return true
    }

    mutating func expression(_ level: Int = 0) -> Bool? {
        guard level <= 32 else { return nil }
        var value = conjunction(level)
        while take("||") {
            guard let lhs = value, let rhs = conjunction(level) else { return nil }
            value = lhs || rhs
        }
        return value
    }

    mutating func conjunction(_ level: Int) -> Bool? {
        var value = atom(level)
        while take("&&") {
            guard let lhs = value, let rhs = atom(level) else { return nil }
            value = lhs && rhs
        }
        return value
    }

    mutating func atom(_ level: Int) -> Bool? {
        let negate = take("!")
        if take("(") {
            guard let nested = expression(level + 1), take(")") else { return nil }
            return nested != negate
        }
        var key = String(input.prefix { $0.isLetter || $0.isNumber || "_.-".contains($0) })
        input = input.dropFirst(key.count)
        if key.hasSuffix(".value") { key.removeLast(6) }
        guard let value = values[key] else { return nil }
        guard let op = ["!==", "===", "!=", "==", ">=", "<=", ">", "<"].first(where: { take($0) }) else {
            return (value != .bool(false) && value != .number(0) && value != .string("")) != negate
        }
        let rhs: String
        if take("'") {
            rhs = String(input.prefix { $0 != "'" })
            guard input.count > rhs.count else { return nil }
            input = input.dropFirst(rhs.count + 1)
        } else if take("\"") {
            rhs = String(input.prefix { $0 != "\"" })
            guard input.count > rhs.count else { return nil }
            input = input.dropFirst(rhs.count + 1)
        } else {
            rhs = String(input.prefix { !$0.isWhitespace && !"&|)".contains($0) })
            guard !rhs.isEmpty else { return nil }
            input = input.dropFirst(rhs.count)
        }
        let lhs = String(describing: value.raw)
        if let a = Double(lhs), let b = Double(rhs) {
            switch op {
            case ">": return (a > b) != negate
            case ">=": return (a >= b) != negate
            case "<": return (a < b) != negate
            case "<=": return (a <= b) != negate
            default: if case .number = value { return ((a == b) != op.hasPrefix("!")) != negate }
            }
        }
        guard op.contains("="), !op.contains(">"), !op.contains("<") else { return nil }
        return ((lhs == rhs) != op.hasPrefix("!")) != negate
    }
}
