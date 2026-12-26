import Foundation

enum SmartCalculator {
    static func evaluate(
        _ raw: String,
        now: Date = Date(),
        localTimeZone: TimeZone = .current
    ) -> Calculation? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 256 else { return nil }

        // 1. Base conversion & bitwise operations (checked before Rust so `0x10 ^ 0x03` is XOR)
        if let result = evaluateBaseConversion(text) { return result }
        if let result = evaluateBaseLiteral(text) { return result }
        if let result = evaluateBitwise(text) { return result }

        // 2. Developer quick tools (CIDR, chmod, transfer time, CSS px/rem/em/pt)
        if let result = evaluateCIDR(text) { return result }
        if let result = evaluateChmod(text) { return result }
        if let result = evaluateTransferTime(text) { return result }
        if let result = evaluateCSS(text) { return result }

        // 3. RMB uppercase
        if let result = evaluateRMBUppercase(text) { return result }

        // 4. Natural-language percentage, discount, growth rate & tax
        if let result = evaluatePercentage(text) { return result }

        // 5. Timezone & duration arithmetic
        if let result = evaluateTimezone(text, now: now, localTimeZone: localTimeZone) { return result }
        if let result = evaluateDuration(text) { return result }

        // 6. Aspect ratio & screen dimensions
        if let result = evaluateAspectRatio(text) { return result }

        return nil
    }

    // MARK: - 1. Base Conversion & Bitwise Operations

    private enum NumberBase {
        case dec, hex, bin, oct

        var title: String {
            switch self {
            case .dec: "十进制"
            case .hex: "十六进制"
            case .bin: "二进制"
            case .oct: "八进制"
            }
        }

        static func parseTarget(_ raw: String) -> NumberBase? {
            switch raw.lowercased() {
            case "dec", "decimal", "十进制", "10进制": .dec
            case "hex", "hexadecimal", "十六进制", "16进制": .hex
            case "bin", "binary", "二进制", "2进制": .bin
            case "oct", "octal", "八进制", "8进制": .oct
            default: nil
            }
        }
    }

    private struct IntNumber {
        let negative: Bool
        let magnitude: UInt64

        var int64Value: Int64? {
            if negative {
                if magnitude == UInt64(Int64.max) + 1 { return Int64.min }
                guard magnitude <= UInt64(Int64.max) else { return nil }
                return -Int64(magnitude)
            }
            guard magnitude <= UInt64(Int64.max) else { return nil }
            return Int64(magnitude)
        }

        var bitPattern: UInt64 {
            if negative {
                return 0 &- magnitude
            }
            return magnitude
        }

        func formatted(in base: NumberBase, grouped: Bool) -> String {
            let sign = negative ? "-" : ""
            switch base {
            case .dec:
                if grouped {
                    return sign + formatUnsignedDec(magnitude)
                }
                return sign + String(magnitude)
            case .hex:
                return sign + "0x" + String(magnitude, radix: 16, uppercase: true)
            case .bin:
                let raw = String(magnitude, radix: 2)
                if grouped && raw.count > 4 {
                    return sign + "0b" + groupBits(raw)
                }
                return sign + "0b" + raw
            case .oct:
                return sign + "0o" + String(magnitude, radix: 8)
            }
        }

        func multiBaseDetail(excluding primary: NumberBase? = nil) -> String {
            var parts: [String] = []
            if primary != .dec { parts.append("DEC \(formatted(in: .dec, grouped: true))") }
            if primary != .hex { parts.append("HEX \(formatted(in: .hex, grouped: false))") }
            if primary != .bin {
                let raw = String(magnitude, radix: 2)
                let binStr = raw.count <= 24 ? formatted(in: .bin, grouped: true) : "(\(raw.count) bit)"
                parts.append("BIN \(binStr)")
            }
            if primary != .oct { parts.append("OCT \(formatted(in: .oct, grouped: false))") }
            if !negative, magnitude >= 1024, (magnitude & (magnitude - 1)) == 0 {
                parts.append(formatIECBytes(magnitude))
            }
            return parts.joined(separator: "  ·  ")
        }

        static func parse(_ raw: String) -> (value: IntNumber, base: NumberBase)? {
            var s = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "")
            guard !s.isEmpty else { return nil }
            var negative = false
            if s.hasPrefix("-") || s.hasPrefix("−") {
                negative = true
                s.removeFirst()
            } else if s.hasPrefix("+") {
                s.removeFirst()
            }
            let lower = s.lowercased()
            let base: NumberBase
            let digits: String
            let radix: Int
            if lower.hasPrefix("0x") {
                base = .hex; digits = String(lower.dropFirst(2)); radix = 16
            } else if lower.hasPrefix("0b") {
                base = .bin; digits = String(lower.dropFirst(2)); radix = 2
            } else if lower.hasPrefix("0o") {
                base = .oct; digits = String(lower.dropFirst(2)); radix = 8
            } else {
                base = .dec; digits = lower; radix = 10
            }
            guard !digits.isEmpty, let mag = UInt64(digits, radix: radix) else { return nil }
            return (IntNumber(negative: negative && mag != 0, magnitude: mag), base)
        }
    }

    private static let baseConvertRegex = try! NSRegularExpression(
        pattern: #"^([+\-−]?(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+|\d[\d_]*))\s*(?:to|in|as|转|换算成?)\s*(dec|decimal|hex|hexadecimal|bin|binary|oct|octal|十进制|10进制|十六进制|16进制|二进制|2进制|八进制|8进制)$"#,
        options: .caseInsensitive
    )

    private static let baseLiteralRegex = try! NSRegularExpression(
        pattern: #"^([+\-−]?)(0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+)$"#
    )

    private static func evaluateBaseConversion(_ text: String) -> Calculation? {
        let ns = text as NSString
        guard let m = baseConvertRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let numText = ns.substring(with: m.range(at: 1))
        let targetText = ns.substring(with: m.range(at: 2))
        guard let parsed = IntNumber.parse(numText),
              let target = NumberBase.parseTarget(targetText) else { return nil }
        let display = parsed.value.formatted(in: target, grouped: target == .dec)
        let copy = parsed.value.formatted(in: target, grouped: false)
        return Calculation(
            title: "进制转换",
            source: parsed.value.formatted(in: parsed.base, grouped: parsed.base == .dec),
            from: parsed.base.title,
            to: target.title,
            output: display,
            customCopyText: copy,
            detail: parsed.value.multiBaseDetail(excluding: target)
        )
    }

    private static func evaluateBaseLiteral(_ text: String) -> Calculation? {
        let ns = text as NSString
        guard baseLiteralRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil,
              let parsed = IntNumber.parse(text), parsed.base != .dec else {
            return nil
        }
        let decDisplay = parsed.value.formatted(in: .dec, grouped: true)
        let decCopy = parsed.value.formatted(in: .dec, grouped: false)
        return Calculation(
            title: "进制转换",
            source: parsed.value.formatted(in: parsed.base, grouped: false),
            from: parsed.base.title,
            to: "十进制",
            output: decDisplay,
            customCopyText: decCopy,
            detail: parsed.value.multiBaseDetail(excluding: .dec)
        )
    }

    private static func evaluateBitwise(_ text: String) -> Calculation? {
        let lower = text.lowercased()
        let hasBasePrefix = lower.contains("0x") || lower.contains("0b") || lower.contains("0o")
        let hasBitwiseOp = text.contains("<<") || text.contains(">>") || text.contains("&")
            || text.contains("|") || text.contains("~")
            || lower.range(of: #"\b(xor|and|or|shl|shr)\b"#, options: .regularExpression) != nil
        guard hasBitwiseOp || hasBasePrefix else { return nil }
        // Require at least one operator so bare numbers don't hit here.
        let hasAnyOp = hasBitwiseOp || text.contains("^") || text.contains("+") || text.contains("-")
            || text.contains("−") || text.contains("*") || text.contains("×")
            || text.contains("/") || text.contains("÷") || text.contains("%")
            || lower.range(of: #"\bmod\b"#, options: .regularExpression) != nil
        guard hasAnyOp else { return nil }

        var parser = BitwiseParser(text)
        guard let result = parser.parseAll() else { return nil }
        switch result {
        case .failure(let err):
            return Calculation(title: "位运算", source: text, from: "位运算表达式", to: "结果", error: err.message)
        case .success(let value):
            let num = value < 0
                ? IntNumber(negative: true, magnitude: value == Int64.min ? UInt64(Int64.max) + 1 : UInt64(-value))
                : IntNumber(negative: false, magnitude: UInt64(value))
            let hexRep = value < 0
                ? "0x" + String(UInt64(bitPattern: value), radix: 16, uppercase: true)
                : num.formatted(in: .hex, grouped: false)
            var detailParts = ["HEX \(hexRep)"]
            if value >= 0 {
                let rawBin = String(UInt64(value), radix: 2)
                if rawBin.count <= 24 {
                    detailParts.append("BIN 0b\(rawBin.count > 4 ? groupBits(rawBin) : rawBin)")
                } else {
                    detailParts.append("BIN (\(rawBin.count) bit)")
                }
                detailParts.append("OCT \(num.formatted(in: .oct, grouped: false))")
                let u = UInt64(value)
                if u >= 1024 && (u & (u - 1)) == 0 {
                    detailParts.append(formatIECBytes(u))
                }
            }
            return Calculation(
                title: "位运算",
                source: text,
                from: "位运算",
                to: "十进制",
                output: num.formatted(in: .dec, grouped: true),
                customCopyText: String(value),
                detail: detailParts.joined(separator: "  ·  ")
            )
        }
    }

    private struct BitwiseParser {
        enum Token: Equatable {
            case number(Int64)
            case lparen, rparen
            case bitOr, bitXor, bitAnd, bitNot
            case shl, shr
            case add, sub, mul, div, mod
        }

        private let tokens: [Token]
        private var index = 0
        private var calculated = false
        private var error: String?

        init(_ input: String) {
            self.tokens = Self.tokenize(input) ?? []
        }

        private static func tokenize(_ input: String) -> [Token]? {
            var out: [Token] = []
            var i = input.startIndex
            while i < input.endIndex {
                let ch = input[i]
                if ch.isWhitespace { i = input.index(after: i); continue }
                let next = input.index(after: i)
                if ch == "(" { out.append(.lparen); i = next; continue }
                if ch == ")" { out.append(.rparen); i = next; continue }
                if ch == "|" { out.append(.bitOr); i = next; continue }
                if ch == "^" { out.append(.bitXor); i = next; continue }
                if ch == "&" { out.append(.bitAnd); i = next; continue }
                if ch == "~" { out.append(.bitNot); i = next; continue }
                if ch == "+" { out.append(.add); i = next; continue }
                if ch == "-" || ch == "−" { out.append(.sub); i = next; continue }
                if ch == "*" || ch == "×" { out.append(.mul); i = next; continue }
                if ch == "/" || ch == "÷" { out.append(.div); i = next; continue }
                if ch == "%" { out.append(.mod); i = next; continue }
                if ch == "<", next < input.endIndex, input[next] == "<" {
                    out.append(.shl); i = input.index(after: next); continue
                }
                if ch == ">", next < input.endIndex, input[next] == ">" {
                    out.append(.shr); i = input.index(after: next); continue
                }
                if ch.isASCII && ch.isNumber {
                    var end = i
                    while end < input.endIndex {
                        let c = input[end]
                        if c.isASCII && (c.isHexDigit || c == "x" || c == "X" || c == "b" || c == "B" || c == "o" || c == "O" || c == "_") {
                            end = input.index(after: end)
                        } else {
                            break
                        }
                    }
                    let slice = String(input[i..<end])
                    guard let parsed = IntNumber.parse(slice) else { return nil }
                    let signed: Int64
                    if let s = parsed.value.int64Value {
                        signed = s
                    } else if parsed.base != .dec && !parsed.value.negative {
                        signed = Int64(bitPattern: parsed.value.magnitude)
                    } else {
                        return nil
                    }
                    out.append(.number(signed))
                    i = end
                    continue
                }
                if ch.isASCII && ch.isLetter {
                    var end = i
                    while end < input.endIndex, input[end].isASCII && input[end].isLetter {
                        end = input.index(after: end)
                    }
                    switch input[i..<end].lowercased() {
                    case "xor": out.append(.bitXor)
                    case "and": out.append(.bitAnd)
                    case "or": out.append(.bitOr)
                    case "shl": out.append(.shl)
                    case "shr": out.append(.shr)
                    case "mod": out.append(.mod)
                    default: return nil
                    }
                    i = end
                    continue
                }
                return nil
            }
            return out
        }

        private var current: Token? { index < tokens.count ? tokens[index] : nil }

        mutating func parseAll() -> Result<Int64, LumenError>? {
            guard !tokens.isEmpty else { return nil }
            guard let val = parseOr(), index == tokens.count, calculated else { return nil }
            if let error { return .failure(LumenError(error)) }
            return .success(val)
        }

        private mutating func parseOr() -> Int64? {
            guard var lhs = parseXor() else { return nil }
            while current == .bitOr {
                index += 1; calculated = true
                guard let rhs = parseXor() else { return nil }
                lhs = lhs | rhs
            }
            return lhs
        }

        private mutating func parseXor() -> Int64? {
            guard var lhs = parseAnd() else { return nil }
            while current == .bitXor {
                index += 1; calculated = true
                guard let rhs = parseAnd() else { return nil }
                lhs = lhs ^ rhs
            }
            return lhs
        }

        private mutating func parseAnd() -> Int64? {
            guard var lhs = parseShift() else { return nil }
            while current == .bitAnd {
                index += 1; calculated = true
                guard let rhs = parseShift() else { return nil }
                lhs = lhs & rhs
            }
            return lhs
        }

        private mutating func parseShift() -> Int64? {
            guard var lhs = parseAddSub() else { return nil }
            while current == .shl || current == .shr {
                let op = current!
                index += 1; calculated = true
                guard let rhs = parseAddSub() else { return nil }
                if rhs < 0 || rhs >= 64 {
                    error = error ?? "移位位数需在 0 到 63 之间"
                    lhs = 0
                } else if op == .shl {
                    lhs = lhs &<< rhs
                } else {
                    lhs = lhs &>> rhs
                }
            }
            return lhs
        }

        private mutating func parseAddSub() -> Int64? {
            guard var lhs = parseMulDiv() else { return nil }
            while current == .add || current == .sub {
                let op = current!
                index += 1; calculated = true
                guard let rhs = parseMulDiv() else { return nil }
                let (next, overflow) = op == .add ? lhs.addingReportingOverflow(rhs) : lhs.subtractingReportingOverflow(rhs)
                if overflow { error = error ?? "数值超出 64 位整数范围" }
                lhs = next
            }
            return lhs
        }

        private mutating func parseMulDiv() -> Int64? {
            guard var lhs = parseUnary() else { return nil }
            while current == .mul || current == .div || current == .mod {
                let op = current!
                index += 1; calculated = true
                guard let rhs = parseUnary() else { return nil }
                if op == .mul {
                    let (next, overflow) = lhs.multipliedReportingOverflow(by: rhs)
                    if overflow { error = error ?? "数值超出 64 位整数范围" }
                    lhs = next
                } else if rhs == 0 {
                    error = error ?? "除数不能为零"
                    lhs = 0
                } else if op == .div {
                    let (next, overflow) = lhs.dividedReportingOverflow(by: rhs)
                    if overflow { error = error ?? "数值超出 64 位整数范围" }
                    lhs = next
                } else {
                    let (next, overflow) = lhs.remainderReportingOverflow(dividingBy: rhs)
                    if overflow { error = error ?? "数值超出 64 位整数范围" }
                    lhs = next
                }
            }
            return lhs
        }

        private mutating func parseUnary() -> Int64? {
            if current == .bitNot {
                index += 1; calculated = true
                guard let val = parseUnary() else { return nil }
                return ~val
            }
            if current == .sub {
                index += 1
                guard let val = parseUnary() else { return nil }
                if val == Int64.min {
                    error = error ?? "数值超出 64 位整数范围"
                    return Int64.min
                }
                return -val
            }
            if current == .add {
                index += 1
                return parseUnary()
            }
            if current == .lparen {
                index += 1
                guard let inner = parseOr(), current == .rparen else { return nil }
                index += 1
                return inner
            }
            if case .number(let n) = current {
                index += 1
                return n
            }
            return nil
        }
    }

    // MARK: - 2. Natural-Language Percentage, Discount, Growth & Tax

    private static let percentOfENRegex = try! NSRegularExpression(
        pattern: #"^(\d+(?:\.\d+)?)\s*%\s*(of|off)\s*([\d,]+(?:\.\d+)?)$"#,
        options: .caseInsensitive
    )
    private static let percentOfCNRegex = try! NSRegularExpression(
        pattern: #"^([\d,]+(?:\.\d+)?)\s*的\s*(\d+(?:\.\d+)?)\s*%$"#
    )
    private static let whatPercentRegex = try! NSRegularExpression(
        pattern: #"^([\d,]+(?:\.\d+)?)\s*(?:占|is\s+what\s*%\s*of)\s*([\d,]+(?:\.\d+)?)(?:\s*(?:的?百分之几|的百分比))?$"#,
        options: .caseInsensitive
    )
    private static let discountRegex = try! NSRegularExpression(
        pattern: #"^([\d,]+(?:\.\d+)?)\s*打?\s*(\d{1,2}(?:\.\d+)?)\s*折$"#
    )
    private static let growthRegex = try! NSRegularExpression(
        pattern: #"^(?:from\s+)?(-?[\d,]+(?:\.\d+)?)\s*(?:到|至|->|→|to)\s*(-?[\d,]+(?:\.\d+)?)\s*(涨了多少|跌了多少|涨幅|跌幅|涨跌幅|涨跌|变化|变化率|%|percent|change)?$"#,
        options: .caseInsensitive
    )
    private static let taxAddRegex = try! NSRegularExpression(
        pattern: #"^([\d,]+(?:\.\d+)?)\s*(?:加|\+|含|plus|with)\s*(\d+(?:\.\d+)?)\s*%\s*(?:的)?(?:税|tax)$"#,
        options: .caseInsensitive
    )
    private static let taxSubRegex = try! NSRegularExpression(
        pattern: #"^([\d,]+(?:\.\d+)?)\s*(?:去|除|不含|minus|exclude|ex)\s*(\d+(?:\.\d+)?)\s*%\s*(?:的)?(?:税|tax)$"#,
        options: .caseInsensitive
    )

    private static func parseAmount(_ raw: String) -> Double? {
        Double(raw.replacingOccurrences(of: ",", with: ""))
    }

    private static func evaluatePercentage(_ text: String) -> Calculation? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)

        // 20% of 1500 / 20% off 1500
        if let m = percentOfENRegex.firstMatch(in: text, range: range),
           let pct = Double(ns.substring(with: m.range(at: 1))),
           let base = parseAmount(ns.substring(with: m.range(at: 3))) {
            let mode = ns.substring(with: m.range(at: 2)).lowercased()
            let delta = base * pct / 100.0
            if mode == "off" {
                let final = base - delta
                let out = Calculation.format(final)
                return Calculation(
                    title: "折扣计算",
                    source: "\(Calculation.format(base)) − \(Calculation.format(pct))%",
                    from: "原价 \(Calculation.format(base))",
                    to: "折后价",
                    output: out,
                    detail: "优惠省 \(Calculation.format(delta))（\(Calculation.format(pct))% OFF）"
                )
            } else {
                return Calculation(
                    title: "百分比计算",
                    source: "\(Calculation.format(pct))% × \(Calculation.format(base))",
                    from: "\(Calculation.format(base)) 的 \(Calculation.format(pct))%",
                    to: "结果",
                    output: Calculation.format(delta)
                )
            }
        }

        // 1500 的 20%
        if let m = percentOfCNRegex.firstMatch(in: text, range: range),
           let base = parseAmount(ns.substring(with: m.range(at: 1))),
           let pct = Double(ns.substring(with: m.range(at: 2))) {
            let value = base * pct / 100.0
            return Calculation(
                title: "百分比计算",
                source: "\(Calculation.format(base)) 的 \(Calculation.format(pct))%",
                from: "百分比计算",
                to: "结果",
                output: Calculation.format(value)
            )
        }

        // 300 占 1500 / 300 is what % of 1500
        if let m = whatPercentRegex.firstMatch(in: text, range: range),
           let part = parseAmount(ns.substring(with: m.range(at: 1))),
           let whole = parseAmount(ns.substring(with: m.range(at: 2))) {
            guard whole != 0 else {
                return Calculation(title: "百分比计算", source: text, error: "总数不能为零")
            }
            let pct = (part / whole) * 100.0
            let formatted = formatPercent(pct)
            return Calculation(
                title: "百分比计算",
                source: "\(Calculation.format(part)) / \(Calculation.format(whole))",
                from: "占比",
                to: "百分比",
                output: formatted,
                customCopyText: formatted
            )
        }

        // 1500 打8折 / 1500 打85折 / 1500 打8.5折 / 1500 打10折
        if let m = discountRegex.firstMatch(in: text, range: range),
           let base = parseAmount(ns.substring(with: m.range(at: 1))) {
            let foldText = ns.substring(with: m.range(at: 2))
            if let rawFold = Double(foldText), rawFold > 0, rawFold < 100 {
                let ratio: Double?
                if rawFold <= 10 {
                    ratio = rawFold / 10.0
                } else if !foldText.contains(".") {
                    ratio = rawFold / 100.0
                } else {
                    ratio = nil
                }
                if let ratio {
                    let discounted = base * ratio
                    let saved = base - discounted
                    let offPct = (1.0 - ratio) * 100.0
                    return Calculation(
                        title: "折扣计算",
                        source: "\(Calculation.format(base)) 打 \(Calculation.format(rawFold)) 折",
                        from: "原价 \(Calculation.format(base))",
                        to: "折后价",
                        output: Calculation.format(discounted),
                        detail: "优惠省 \(Calculation.format(saved))（\(formatPercent(offPct)) OFF）"
                    )
                }
            }
        }

        // 1280 加 13% 税
        if let m = taxAddRegex.firstMatch(in: text, range: range),
           let base = parseAmount(ns.substring(with: m.range(at: 1))),
           let rate = Double(ns.substring(with: m.range(at: 2))) {
            let tax = base * rate / 100.0
            let total = base + tax
            return Calculation(
                title: "税费计算",
                source: "\(Calculation.format(base)) + \(Calculation.format(rate))% 税",
                from: "税前 \(Calculation.format(base)) · 税率 \(Calculation.format(rate))%",
                to: "含税总价",
                output: Calculation.format(total),
                detail: "税额 \(Calculation.format(tax))"
            )
        }

        // 1446.4 去 13% 税
        if let m = taxSubRegex.firstMatch(in: text, range: range),
           let total = parseAmount(ns.substring(with: m.range(at: 1))),
           let rate = Double(ns.substring(with: m.range(at: 2))) {
            let denom = 1.0 + rate / 100.0
            guard denom > 0 else { return nil }
            let net = total / denom
            let tax = total - net
            return Calculation(
                title: "税费计算",
                source: "\(Calculation.format(total)) 去 \(Calculation.format(rate))% 税",
                from: "含税 \(Calculation.format(total)) · 税率 \(Calculation.format(rate))%",
                to: "税前净价",
                output: Calculation.format(net),
                detail: "内含税额 \(Calculation.format(tax))"
            )
        }

        // 200 到 260 涨了多少 / from 200 to 260
        if let m = growthRegex.firstMatch(in: text, range: range) {
            let hasFrom = text.lowercased().hasPrefix("from ")
            let hasKeyword = m.range(at: 3).location != NSNotFound
            guard hasFrom || hasKeyword else { return nil }
            guard let start = parseAmount(ns.substring(with: m.range(at: 1))),
                  let end = parseAmount(ns.substring(with: m.range(at: 2))) else { return nil }
            guard start != 0 else {
                return Calculation(title: "涨跌幅计算", source: text, error: "起始基准值不能为零")
            }
            let diff = end - start
            let pct = (diff / abs(start)) * 100.0
            let sign = pct > 0 ? "+" : ""
            let formattedPct = "\(sign)\(formatPercent(pct))"
            let diffSign = diff > 0 ? "+" : ""
            let ratioText = start > 0 && end >= 0 ? "  ·  倍数 \(Calculation.format(roundTo4(end / start)))×" : ""
            return Calculation(
                title: "涨跌幅计算",
                source: "\(Calculation.format(start)) → \(Calculation.format(end))",
                from: "数值变化",
                to: diff >= 0 ? "涨幅" : "跌幅",
                output: formattedPct,
                customCopyText: formattedPct,
                detail: "绝对变化 \(diffSign)\(Calculation.format(diff))\(ratioText)"
            )
        }

        return nil
    }

    // MARK: - 3. Timezone & Duration Arithmetic

    private struct ZoneEntry {
        let timeZone: TimeZone
        let displayName: String
    }

    private static let nowInZoneRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:now|time)\s+(?:in|at)\s+(.+)|(?:现在|当前)\s*(.+?)(?:时间|几点)?|(.+?)\s*(?:现在几点|当前时间|时间|time))$"#,
        options: .caseInsensitive
    )
    private static let convertTimeRegex = try! NSRegularExpression(
        pattern: #"^(\d{1,2})(?::(\d{2}))?\s*(am|pm)?\s*([^\s]+(?:\s+[^\s]+?)?)?(?:\s+(?:to|in)\s+|\s*(?:转|换算成?)\s*)(.+)$"#,
        options: .caseInsensitive
    )

    private static func resolveTimeZone(_ raw: String, localTimeZone: TimeZone = .current) -> ZoneEntry? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let key = cleaned.lowercased().replacingOccurrences(of: " ", with: "")

        // Explicit UTC+8 / GMT-5 / UTC+5:30
        if key.hasPrefix("utc") || key.hasPrefix("gmt") {
            let tail = String(key.dropFirst(3))
            if tail.isEmpty {
                return ZoneEntry(timeZone: TimeZone(secondsFromGMT: 0)!, displayName: "UTC")
            }
            if tail.hasPrefix("+") || tail.hasPrefix("-") {
                let sign = tail.hasPrefix("-") ? -1 : 1
                let rest = String(tail.dropFirst())
                let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
                if (1...2).contains(parts.count),
                   parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
                   let hours = Int(parts[0]), (0...14).contains(hours) {
                    let mins = parts.count == 2 ? (Int(parts[1]) ?? -1) : 0
                    let totalMinutes = hours * 60 + mins
                    if (0...59).contains(mins), totalMinutes <= 14 * 60,
                       let tz = TimeZone(secondsFromGMT: sign * totalMinutes * 60) {
                        let label = mins == 0 ? "UTC\(sign >= 0 ? "+" : "-")\(hours)" : String(format: "UTC%@%d:%02d", sign >= 0 ? "+" : "-", hours, mins)
                        return ZoneEntry(timeZone: tz, displayName: label)
                    }
                }
            }
        }

        // Fixed-offset abbreviations
        let fixedOffsets: [String: (Int, String)] = [
            "pst": (-8 * 3600, "太平洋标准时间 PST"),
            "pdt": (-7 * 3600, "太平洋夏令时 PDT"),
            "est": (-5 * 3600, "美东标准时间 EST"),
            "edt": (-4 * 3600, "美东夏令时 EDT"),
            "mst": (-7 * 3600, "北美山地标准时间 MST"),
            "mdt": (-6 * 3600, "北美山地夏令时 MDT"),
            "cst": (8 * 3600, "北京时间 CST"),
            "jst": (9 * 3600, "东京时间 JST"),
            "kst": (9 * 3600, "首尔时间 KST"),
            "hkt": (8 * 3600, "香港时间 HKT"),
            "sgt": (8 * 3600, "新加坡时间 SGT"),
            "cet": (1 * 3600, "中欧时间 CET"),
            "cest": (2 * 3600, "中欧夏令时 CEST"),
            "bst": (1 * 3600, "英国夏令时 BST"),
            "ist": (5 * 3600 + 1800, "印度时间 IST"),
            "aest": (10 * 3600, "悉尼标准时间 AEST"),
            "aedt": (11 * 3600, "悉尼夏令时 AEDT")
        ]
        if let (seconds, name) = fixedOffsets[key], let tz = TimeZone(secondsFromGMT: seconds) {
            return ZoneEntry(timeZone: tz, displayName: name)
        }

        // IANA cities / regions (automatic DST)
        let cityMap: [String: (String, String)] = [
            "北京": ("Asia/Shanghai", "北京时间"), "上海": ("Asia/Shanghai", "上海时间"),
            "中国": ("Asia/Shanghai", "北京时间"), "beijing": ("Asia/Shanghai", "北京时间"),
            "shanghai": ("Asia/Shanghai", "上海时间"), "china": ("Asia/Shanghai", "北京时间"),
            "香港": ("Asia/Hong_Kong", "香港时间"), "hongkong": ("Asia/Hong_Kong", "香港时间"),
            "台北": ("Asia/Taipei", "台北时间"), "taipei": ("Asia/Taipei", "台北时间"),
            "新加坡": ("Asia/Singapore", "新加坡时间"), "singapore": ("Asia/Singapore", "新加坡时间"),
            "东京": ("Asia/Tokyo", "东京时间"), "日本": ("Asia/Tokyo", "东京时间"),
            "tokyo": ("Asia/Tokyo", "东京时间"), "japan": ("Asia/Tokyo", "东京时间"),
            "首尔": ("Asia/Seoul", "首尔时间"), "韩国": ("Asia/Seoul", "首尔时间"),
            "seoul": ("Asia/Seoul", "首尔时间"), "korea": ("Asia/Seoul", "首尔时间"),
            "伦敦": ("Europe/London", "伦敦时间"), "英国": ("Europe/London", "伦敦时间"),
            "london": ("Europe/London", "伦敦时间"), "uk": ("Europe/London", "伦敦时间"),
            "巴黎": ("Europe/Paris", "巴黎时间"), "paris": ("Europe/Paris", "巴黎时间"),
            "柏林": ("Europe/Berlin", "柏林时间"), "berlin": ("Europe/Berlin", "柏林时间"),
            "法兰克福": ("Europe/Berlin", "法兰克福时间"), "frankfurt": ("Europe/Berlin", "法兰克福时间"),
            "苏黎世": ("Europe/Zurich", "苏黎世时间"), "zurich": ("Europe/Zurich", "苏黎世时间"),
            "莫斯科": ("Europe/Moscow", "莫斯科时间"), "moscow": ("Europe/Moscow", "莫斯科时间"),
            "迪拜": ("Asia/Dubai", "迪拜时间"), "dubai": ("Asia/Dubai", "迪拜时间"),
            "纽约": ("America/New_York", "纽约时间"), "美东": ("America/New_York", "美东时间"),
            "newyork": ("America/New_York", "纽约时间"), "nyc": ("America/New_York", "纽约时间"),
            "et": ("America/New_York", "美东时间"),
            "旧金山": ("America/Los_Angeles", "旧金山时间"), "洛杉矶": ("America/Los_Angeles", "洛杉矶时间"),
            "硅谷": ("America/Los_Angeles", "美西时间"), "美西": ("America/Los_Angeles", "美西时间"),
            "西雅图": ("America/Los_Angeles", "西雅图时间"),
            "sanfrancisco": ("America/Los_Angeles", "旧金山时间"), "sf": ("America/Los_Angeles", "旧金山时间"),
            "losangeles": ("America/Los_Angeles", "洛杉矶时间"), "la": ("America/Los_Angeles", "洛杉矶时间"),
            "seattle": ("America/Los_Angeles", "西雅图时间"), "pt": ("America/Los_Angeles", "美西时间"),
            "芝加哥": ("America/Chicago", "芝加哥时间"), "chicago": ("America/Chicago", "芝加哥时间"),
            "温哥华": ("America/Vancouver", "温哥华时间"), "vancouver": ("America/Vancouver", "温哥华时间"),
            "多伦多": ("America/Toronto", "多伦多时间"), "toronto": ("America/Toronto", "多伦多时间"),
            "悉尼": ("Australia/Sydney", "悉尼时间"), "sydney": ("Australia/Sydney", "悉尼时间"),
            "墨尔本": ("Australia/Melbourne", "墨尔本时间"), "melbourne": ("Australia/Melbourne", "墨尔本时间"),
            "奥克兰": ("Pacific/Auckland", "奥克兰时间"), "auckland": ("Pacific/Auckland", "奥克兰时间"),
            "曼谷": ("Asia/Bangkok", "曼谷时间"), "bangkok": ("Asia/Bangkok", "曼谷时间"),
            "印度": ("Asia/Kolkata", "印度时间"), "孟买": ("Asia/Kolkata", "印度时间"),
            "班加罗尔": ("Asia/Kolkata", "班加罗尔时间"), "india": ("Asia/Kolkata", "印度时间"),
            "本地": ("__LOCAL__", "本地时间"), "local": ("__LOCAL__", "本地时间")
        ]
        if let (id, name) = cityMap[key] {
            if id == "__LOCAL__" {
                return ZoneEntry(timeZone: localTimeZone, displayName: name)
            }
            if let tz = TimeZone(identifier: id) {
                return ZoneEntry(timeZone: tz, displayName: name)
            }
        }
        return nil
    }

    private static func evaluateTimezone(_ text: String, now: Date, localTimeZone: TimeZone) -> Calculation? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)

        // 1. "now in Tokyo" / "东京时间" / "纽约现在几点"
        if let m = nowInZoneRegex.firstMatch(in: text, range: range) {
            let candidate: String
            if m.range(at: 1).location != NSNotFound {
                candidate = ns.substring(with: m.range(at: 1))
            } else if m.range(at: 2).location != NSNotFound {
                candidate = ns.substring(with: m.range(at: 2))
            } else if m.range(at: 3).location != NSNotFound {
                candidate = ns.substring(with: m.range(at: 3))
            } else {
                return nil
            }
            guard let target = resolveTimeZone(candidate, localTimeZone: localTimeZone) else { return nil }
            let targetTime = formatClock(now, in: target.timeZone)
            let localTime = formatClock(now, in: localTimeZone)
            let targetDate = formatShortDate(now, in: target.timeZone)
            let diff = describeOffsetDiff(from: localTimeZone, to: target.timeZone, at: now)
            return Calculation(
                title: "时区时间",
                source: localTime,
                from: "本地 (\(formatUTCOffset(localTimeZone, at: now)))",
                to: "\(target.displayName) (\(formatUTCOffset(target.timeZone, at: now)))",
                output: targetTime,
                customCopyText: targetTime,
                detail: "\(targetDate)  ·  \(diff)"
            )
        }

        // 2. "14:00 UTC to 北京" / "9:30 PST to CST" / "9:30am PST in Beijing" / "14:00 to Tokyo"
        if let m = convertTimeRegex.firstMatch(in: text, range: range) {
            guard var hour = Int(ns.substring(with: m.range(at: 1))) else { return nil }
            let hasMinutes = m.range(at: 2).location != NSNotFound
            let minute = hasMinutes ? (Int(ns.substring(with: m.range(at: 2))) ?? -1) : 0
            let ampm = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)).lowercased() : nil
            // Require either `:mm` or `am`/`pm` so plain numbers like "100 to ..." don't match.
            guard hasMinutes || ampm != nil else { return nil }
            guard (0...59).contains(minute) else { return nil }
            if let ampm {
                guard (1...12).contains(hour) else { return nil }
                if ampm == "pm" && hour != 12 { hour += 12 }
                else if ampm == "am" && hour == 12 { hour = 0 }
            } else {
                guard (0...23).contains(hour) else { return nil }
            }

            let targetRaw = ns.substring(with: m.range(at: 5))
            guard let target = resolveTimeZone(targetRaw, localTimeZone: localTimeZone) else { return nil }

            let source: ZoneEntry
            if m.range(at: 4).location != NSNotFound {
                let srcRaw = ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespaces)
                if srcRaw.isEmpty {
                    source = ZoneEntry(timeZone: localTimeZone, displayName: "本地时间")
                } else if let resolved = resolveTimeZone(srcRaw, localTimeZone: localTimeZone) {
                    source = resolved
                } else {
                    return nil
                }
            } else {
                source = ZoneEntry(timeZone: localTimeZone, displayName: "本地时间")
            }

            var srcCal = Calendar(identifier: .gregorian)
            srcCal.timeZone = source.timeZone
            var comps = srcCal.dateComponents([.year, .month, .day], from: now)
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            guard let instant = srcCal.date(from: comps) else { return nil }

            var dstCal = Calendar(identifier: .gregorian)
            dstCal.timeZone = target.timeZone
            let srcDayStart = srcCal.startOfDay(for: instant)
            let dstComps = dstCal.dateComponents([.year, .month, .day, .hour, .minute], from: instant)
            // Compute calendar day difference between source local date and target local date.
            let srcDay = srcCal.dateComponents([.year, .month, .day], from: srcDayStart)
            var utcCal = Calendar(identifier: .gregorian)
            utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
            let d1 = utcCal.date(from: DateComponents(year: srcDay.year, month: srcDay.month, day: srcDay.day))!
            let d2 = utcCal.date(from: DateComponents(year: dstComps.year, month: dstComps.month, day: dstComps.day))!
            let dayDelta = utcCal.dateComponents([.day], from: d1, to: d2).day ?? 0

            let srcClock = String(format: "%02d:%02d", hour, minute)
            let dstClock = String(format: "%02d:%02d", dstComps.hour ?? 0, dstComps.minute ?? 0)
            let daySuffix = dayDelta > 0 ? " (+\(dayDelta)天)" : dayDelta < 0 ? " (\(dayDelta)天)" : ""
            let diff = describeOffsetDiff(from: source.timeZone, to: target.timeZone, at: instant)

            return Calculation(
                title: "时区换算",
                source: srcClock,
                from: "\(source.displayName) (\(formatUTCOffset(source.timeZone, at: instant)))",
                to: "\(target.displayName) (\(formatUTCOffset(target.timeZone, at: instant)))",
                output: dstClock + daySuffix,
                customCopyText: dstClock,
                detail: diff
            )
        }

        return nil
    }

    private static let durationTokenRegex = try! NSRegularExpression(
        pattern: #"(\d+(?:\.\d+)?)\s*(days?|d|天|hours?|hrs?|hr|h|小时|时|minutes?|mins?|min|m|分钟|分|seconds?|secs?|sec|s|秒)"#,
        options: .caseInsensitive
    )

    private static func evaluateDuration(_ text: String) -> Calculation? {
        // Require at least one `+` or `-` operator so single tokens like "30m" fall through cleanly.
        guard text.contains("+") || text.contains("-") || text.contains("−") else { return nil }
        // Split by +/- keeping sign; parse each compound duration segment (e.g. "2h30m", "45m").
        var segments: [(sign: Double, text: String)] = []
        var current = ""
        var currentSign = 1.0
        for ch in text {
            if ch == "+" || ch == "-" || ch == "−" {
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    segments.append((currentSign, trimmed))
                } else if segments.isEmpty && (ch == "-" || ch == "−") {
                    currentSign = -1.0
                    continue
                } else {
                    return nil
                }
                current = ""
                currentSign = ch == "+" ? 1.0 : -1.0
            } else {
                current.append(ch)
            }
        }
        let lastTrimmed = current.trimmingCharacters(in: .whitespaces)
        guard !lastTrimmed.isEmpty else { return nil }
        segments.append((currentSign, lastTrimmed))
        guard segments.count >= 2 else { return nil }

        var totalSeconds = 0.0
        for seg in segments {
            guard let seconds = parseDurationSegment(seg.text) else { return nil }
            totalSeconds += seg.sign * seconds
        }
        guard totalSeconds.isFinite, abs(totalSeconds) <= maxDisplaySeconds else {
            return Calculation(title: "时长计算", source: text, error: "时长超出支持范围")
        }

        let negative = totalSeconds < 0
        let absSec = abs(totalSeconds)
        let formatted = (negative ? "-" : "") + formatDurationShort(absSec)
        let totalMinutes = totalSeconds / 60.0
        let totalHours = totalSeconds / 3600.0
        let detail = "\(Calculation.format(roundTo4(totalMinutes))) 分钟  ·  \(Calculation.format(roundTo4(totalHours))) 小时  ·  \(Calculation.format(roundTo4(totalSeconds))) 秒"
        return Calculation(
            title: "时长计算",
            source: text,
            from: "时长运算",
            to: "总计",
            output: formatted,
            customCopyText: formatted,
            detail: detail
        )
    }

    private static func parseDurationSegment(_ segment: String) -> Double? {
        let ns = segment as NSString
        let matches = durationTokenRegex.matches(in: segment, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }
        // Ensure the entire segment consists only of matched duration tokens and whitespace.
        var cursor = 0
        var total = 0.0
        for m in matches {
            if m.range.location > cursor {
                let gap = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                if !gap.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
            }
            guard let val = Double(ns.substring(with: m.range(at: 1))) else { return nil }
            let unit = ns.substring(with: m.range(at: 2)).lowercased()
            let mult: Double = switch unit {
            case "d", "day", "days", "天": 86_400
            case "h", "hr", "hrs", "hour", "hours", "小时", "时": 3_600
            case "m", "min", "mins", "minute", "minutes", "分钟", "分": 60
            case "s", "sec", "secs", "second", "seconds", "秒": 1
            default: 0
            }
            guard mult > 0 else { return nil }
            total += val * mult
            cursor = NSMaxRange(m.range)
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor)
            if !tail.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        }
        return total
    }

    // MARK: - 4. Developer Quick Tools: CIDR, chmod, Transfer Time, CSS

    private static let cidrRegex = try! NSRegularExpression(
        pattern: #"^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})/(\d{1,2})$"#
    )

    private static func evaluateCIDR(_ text: String) -> Calculation? {
        let ns = text as NSString
        guard let m = cidrRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        var octets: [UInt32] = []
        for idx in 1...4 {
            guard let val = UInt32(ns.substring(with: m.range(at: idx))), val <= 255 else { return nil }
            octets.append(val)
        }
        guard let prefix = Int(ns.substring(with: m.range(at: 5))), (0...32).contains(prefix) else { return nil }

        let ip = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]
        let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << UInt32(32 - prefix))
        let wildcard: UInt32 = ~mask
        let network = ip & mask
        let broadcast = network | wildcard
        let totalAddresses: UInt64 = UInt64(1) << UInt64(32 - prefix)

        let usable: UInt64
        let firstUsable: UInt32
        let lastUsable: UInt32
        if prefix == 32 {
            usable = 1
            firstUsable = network
            lastUsable = network
        } else if prefix == 31 {
            usable = 2
            firstUsable = network
            lastUsable = broadcast
        } else {
            usable = totalAddresses - 2
            firstUsable = network + 1
            lastUsable = broadcast - 1
        }

        let netStr = formatIPv4(network)
        let bcStr = formatIPv4(broadcast)
        let maskStr = formatIPv4(mask)
        let wildStr = formatIPv4(wildcard)
        let firstStr = formatIPv4(firstUsable)
        let lastStr = formatIPv4(lastUsable)
        let rangeStr = firstUsable == lastUsable ? firstStr : "\(firstStr) – \(lastStr)"
        let hostText = prefix == 32 ? "1 个地址" : "\(formatUnsignedDec(usable)) 可用主机"
        let copyText = "\(netStr)/\(prefix) | 掩码 \(maskStr) | 可用 \(rangeStr) | 广播 \(bcStr) | 共 \(usable) 主机"

        return Calculation(
            title: "CIDR 子网计算",
            source: "\(netStr)/\(prefix)",
            from: "掩码 \(maskStr)",
            to: rangeStr,
            output: hostText,
            customCopyText: copyText,
            detail: "广播 \(bcStr)  ·  通配符 \(wildStr)  ·  共 \(formatUnsignedDec(totalAddresses)) 个地址"
        )
    }

    private static let chmodOctalRegex = try! NSRegularExpression(
        pattern: #"^chmod\s+([0-7]{3,4})$"#,
        options: .caseInsensitive
    )
    private static let chmodSymbolicRegex = try! NSRegularExpression(
        pattern: #"^(?:chmod\s+)?([-dlcbps])?([r-][w-][xsS-][r-][w-][xsS-][r-][w-][xtT-])$"#,
        options: .caseInsensitive
    )

    private static func evaluateChmod(_ text: String) -> Calculation? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)

        // chmod 755 / chmod 0644 / chmod 4755
        if let m = chmodOctalRegex.firstMatch(in: text, range: range) {
            let digits = ns.substring(with: m.range(at: 1))
            guard let mode = Int(digits, radix: 8) else { return nil }
            let special = (mode >> 9) & 7
            let owner = (mode >> 6) & 7
            let group = (mode >> 3) & 7
            let other = mode & 7

            let sym = formatChmodTriad(owner, specialBit: (special & 4) != 0, specialChar: "s")
                + formatChmodTriad(group, specialBit: (special & 2) != 0, specialChar: "s")
                + formatChmodTriad(other, specialBit: (special & 1) != 0, specialChar: "t")
            let symbolicCmd = "u=\(triadLetters(owner)),g=\(triadLetters(group)),o=\(triadLetters(other))"
            let canonicalOctal = special > 0 ? String(format: "%04o", mode) : String(format: "%03o", mode)
            var detail = symbolicCmd
            if special > 0 {
                var flags: [String] = []
                if (special & 4) != 0 { flags.append("setuid") }
                if (special & 2) != 0 { flags.append("setgid") }
                if (special & 1) != 0 { flags.append("sticky") }
                detail += "  ·  " + flags.joined(separator: "+")
            }
            return Calculation(
                title: "Unix 权限换算",
                source: "chmod \(canonicalOctal)",
                from: "八进制权限",
                to: "u:\(describeTriadCN(owner)) · g:\(describeTriadCN(group)) · o:\(describeTriadCN(other))",
                output: sym,
                customCopyText: sym,
                detail: detail
            )
        }

        // rwxr-xr-x / -rw-r--r-- / chmod rwxr-xr-x
        if let m = chmodSymbolicRegex.firstMatch(in: text, range: range) {
            let perms = ns.substring(with: m.range(at: 2))
            let chars = Array(perms)
            guard chars.count == 9 else { return nil }
            let (owner, suid) = parseSymbolicTriad(chars[0], chars[1], chars[2], specialChar: "s")
            let (group, sgid) = parseSymbolicTriad(chars[3], chars[4], chars[5], specialChar: "s")
            let (other, sticky) = parseSymbolicTriad(chars[6], chars[7], chars[8], specialChar: "t")
            let special = (suid ? 4 : 0) | (sgid ? 2 : 0) | (sticky ? 1 : 0)
            let octal = special > 0 ? "\(special)\(owner)\(group)\(other)" : "\(owner)\(group)\(other)"
            return Calculation(
                title: "Unix 权限换算",
                source: perms,
                from: "符号权限",
                to: "八进制 (chmod \(octal))",
                output: octal,
                customCopyText: octal,
                detail: "所有者 \(describeTriadCN(owner))  ·  组 \(describeTriadCN(group))  ·  其他 \(describeTriadCN(other))"
            )
        }

        return nil
    }

    private static let transferRegex = try! NSRegularExpression(
        pattern: #"^(\d+(?:\.\d+)?)\s*(PB|TB|GB|MB|KB|TiB|GiB|MiB|KiB|B)\s*(?:@|at|/|÷)\s*(\d+(?:\.\d+)?)\s*(Tbps|Gbps|Mbps|Kbps|bps|TB/s|GB/s|MB/s|KB/s|B/s|TBps|GBps|MBps|KBps|Bps|Tb/s|Gb/s|Mb/s|Kb/s|b/s)$"#,
        options: .caseInsensitive
    )

    private static func evaluateTransferTime(_ text: String) -> Calculation? {
        let ns = text as NSString
        guard let m = transferRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              let sizeVal = Double(ns.substring(with: m.range(at: 1))),
              let rateVal = Double(ns.substring(with: m.range(at: 3))),
              sizeVal > 0 else { return nil }
        let sizeUnitRaw = ns.substring(with: m.range(at: 2))
        let rateUnitRaw = ns.substring(with: m.range(at: 4))

        guard rateVal > 0 else {
            return Calculation(title: "传输时间估算", source: text, error: "带宽速率必须大于零")
        }

        let bytes = sizeVal * dataUnitBytes(sizeUnitRaw)
        let bytesPerSec = rateVal * rateUnitBytesPerSecond(rateUnitRaw)
        guard bytes > 0, bytesPerSec > 0 else { return nil }

        let seconds = bytes / bytesPerSec
        guard seconds.isFinite, seconds <= maxDisplaySeconds else {
            return Calculation(title: "传输时间估算", source: text, error: "预计耗时超出显示范围")
        }
        let formattedDuration = formatDurationCN(seconds)
        let effectiveMBs = bytesPerSec / 1_000_000.0
        let speedNote = effectiveMBs >= 1
            ? "\(Calculation.format(roundTo2(effectiveMBs))) MB/s"
            : "\(Calculation.format(roundTo2(bytesPerSec / 1_000.0))) KB/s"

        let binarySize = sizeUnitRaw.lowercased().contains("ib")
        return Calculation(
            title: "传输时间估算",
            source: "\(Calculation.format(sizeVal)) \(sizeUnitRaw) @ \(Calculation.format(rateVal)) \(rateUnitRaw)",
            from: binarySize ? "按二进制换算" : "按十进制换算",
            to: "预计耗时",
            output: formattedDuration,
            customCopyText: formattedDuration,
            detail: "有效吞吐 \(speedNote)  ·  共 \(Calculation.format(roundTo2(seconds))) 秒"
        )
    }

    private static let cssRegex = try! NSRegularExpression(
        pattern: #"^(-?\d+(?:\.\d+)?)\s*(px|rem|em|pt)\s*(?:to|in|转)\s*(px|rem|em|pt)(?:\s*@\s*(\d+(?:\.\d+)?)\s*(?:px)?)?$"#,
        options: .caseInsensitive
    )

    private static func evaluateCSS(_ text: String) -> Calculation? {
        let ns = text as NSString
        guard let m = cssRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              let value = Double(ns.substring(with: m.range(at: 1))) else { return nil }
        let fromUnit = ns.substring(with: m.range(at: 2)).lowercased()
        let toUnit = ns.substring(with: m.range(at: 3)).lowercased()
        let basePx: Double
        if m.range(at: 4).location != NSNotFound {
            guard let custom = Double(ns.substring(with: m.range(at: 4))), custom > 0 else { return nil }
            basePx = custom
        } else {
            basePx = 16.0
        }

        let inPx: Double = switch fromUnit {
        case "px": value
        case "rem", "em": value * basePx
        case "pt": value * (4.0 / 3.0)
        default: value
        }
        let converted: Double = switch toUnit {
        case "px": inPx
        case "rem", "em": inPx / basePx
        case "pt": inPx * 0.75
        default: inPx
        }
        let outNum = Calculation.format(roundTo4(converted))
        let outText = "\(outNum)\(toUnit)"
        let usesRoot = fromUnit == "rem" || toUnit == "rem" || fromUnit == "em" || toUnit == "em"
        let detail = usesRoot ? "基准字号 1\(fromUnit == "em" || toUnit == "em" ? "em" : "rem") = \(Calculation.format(basePx))px" : "标准 CSS 换算 1pt = 1.3333px"
        return Calculation(
            title: "CSS 尺寸换算",
            source: "\(Calculation.format(value))\(fromUnit)",
            from: fromUnit.uppercased(),
            to: toUnit.uppercased(),
            output: outText,
            customCopyText: outText,
            detail: detail
        )
    }

    // MARK: - 5. RMB Uppercase

    private static let rmbSuffixRegex = try! NSRegularExpression(
        pattern: #"^[¥￥]?\s*(-?\d[\d,]*(?:\.\d+)?)\s*(?:元)?\s*(?:大写|人民币大写|大写金额|rmb)$"#,
        options: .caseInsensitive
    )
    private static let rmbPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:大写|人民币大写|大写金额)\s*[¥￥]?\s*(-?\d[\d,]*(?:\.\d+)?)\s*(?:元)?$"#
    )

    private static func evaluateRMBUppercase(_ text: String) -> Calculation? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let rawNumber: String
        if let m = rmbSuffixRegex.firstMatch(in: text, range: range) {
            rawNumber = ns.substring(with: m.range(at: 1))
        } else if let m = rmbPrefixRegex.firstMatch(in: text, range: range) {
            rawNumber = ns.substring(with: m.range(at: 1))
        } else {
            return nil
        }

        let cleaned = rawNumber.replacingOccurrences(of: ",", with: "")
        guard let result = formatRMBUppercase(cleaned) else {
            return Calculation(title: "人民币大写", source: rawNumber, error: "金额超出支持范围（最多 16 位整数）")
        }
        return Calculation(
            title: "人民币大写",
            source: "¥\(formatDecimalString(cleaned))",
            from: "阿拉伯数字金额",
            to: "中文财务大写",
            output: result,
            customCopyText: result
        )
    }

    static func formatRMBUppercase(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        var negative = false
        if s.hasPrefix("-") {
            negative = true
            s.removeFirst()
        }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, !parts[0].isEmpty else { return nil }
        guard parts[0].allSatisfy(\.isASCII), parts[0].allSatisfy(\.isNumber) else { return nil }
        var intPart = String(parts[0]).drop(while: { $0 == "0" })
        if intPart.isEmpty { intPart = "0" }
        guard intPart.count <= 16 else { return nil }

        // Compute rounded fen (cents) without floating-point precision loss.
        var jiao = 0
        var fen = 0
        var carryToInt = false
        if parts.count == 2 {
            let frac = String(parts[1])
            guard frac.allSatisfy(\.isASCII), frac.allSatisfy(\.isNumber) else { return nil }
            let digits = frac.compactMap { Int(String($0)) }
            jiao = digits.count >= 1 ? digits[0] : 0
            fen = digits.count >= 2 ? digits[1] : 0
            let third = digits.count >= 3 ? digits[2] : 0
            if third >= 5 {
                fen += 1
                if fen >= 10 { fen = 0; jiao += 1 }
                if jiao >= 10 { jiao = 0; carryToInt = true }
            }
        }

        var intDigits = intPart.compactMap { Int(String($0)) }
        if carryToInt {
            var carry = 1
            for i in stride(from: intDigits.count - 1, through: 0, by: -1) {
                let sum = intDigits[i] + carry
                intDigits[i] = sum % 10
                carry = sum / 10
                if carry == 0 { break }
            }
            if carry > 0 { intDigits.insert(carry, at: 0) }
            guard intDigits.count <= 16 else { return nil }
        }

        let isZeroInt = intDigits.allSatisfy { $0 == 0 }
        if isZeroInt && jiao == 0 && fen == 0 {
            return "零元整"
        }

        let cnDigits = ["零", "壹", "贰", "叁", "肆", "伍", "陆", "柒", "捌", "玖"]
        let smallUnits = ["", "拾", "佰", "仟"]
        let sectionUnits = ["", "万", "亿", "兆"]

        var intText = ""
        if !isZeroInt {
            // Split into 4-digit sections from right to left.
            var sections: [[Int]] = []
            var cursor = intDigits.count
            while cursor > 0 {
                let start = max(0, cursor - 4)
                sections.append(Array(intDigits[start..<cursor]))
                cursor = start
            }
            var pendingZero = false
            for secIdx in stride(from: sections.count - 1, through: 0, by: -1) {
                let sec = sections[secIdx]
                let secAllZero = sec.allSatisfy { $0 == 0 }
                if secAllZero {
                    if !intText.isEmpty { pendingZero = true }
                    continue
                }
                if pendingZero || (!intText.isEmpty && sec.count == 4 && sec[0] == 0) {
                    intText += "零"
                }
                pendingZero = false
                var localZero = false
                for (pos, d) in sec.enumerated() {
                    let unitPos = sec.count - 1 - pos
                    if d == 0 {
                        localZero = true
                    } else {
                        if localZero && !intText.isEmpty && !intText.hasSuffix("零") {
                            intText += "零"
                        }
                        localZero = false
                        intText += cnDigits[d] + smallUnits[unitPos]
                    }
                }
                intText += sectionUnits[secIdx]
            }
            intText += "元"
        }

        var fracText = ""
        if jiao == 0 && fen == 0 {
            fracText = "整"
        } else {
            if jiao > 0 {
                fracText += cnDigits[jiao] + "角"
            } else if !isZeroInt {
                fracText += "零"
            }
            if fen > 0 {
                fracText += cnDigits[fen] + "分"
            }
        }

        return (negative ? "负" : "") + intText + fracText
    }

    // MARK: - 6. Aspect Ratio & Screen Dimensions

    private static let ratioScaleRegex = try! NSRegularExpression(
        pattern: #"^(\d+(?:\.\d+)?)\s*[:：]\s*(\d+(?:\.\d+)?)\s*(width|w|宽|宽度|height|h|高|高度)\s*=?\s*(\d+(?:\.\d+)?)$"#,
        options: .caseInsensitive
    )
    private static let ratioReduceRegex = try! NSRegularExpression(
        pattern: #"^(\d+)\s*([:：xX×])\s*(\d+)(?:\s*(比例|ratio))?$"#,
        options: .caseInsensitive
    )

    private static func evaluateAspectRatio(_ text: String) -> Calculation? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)

        // 16:9 width 2560 / 16:9 height 1080 / 16:9 宽 2560
        if let m = ratioScaleRegex.firstMatch(in: text, range: range),
           let rw = Double(ns.substring(with: m.range(at: 1))),
           let rh = Double(ns.substring(with: m.range(at: 2))),
           let given = Double(ns.substring(with: m.range(at: 4))),
           rw > 0, rh > 0, given > 0 {
            let axis = ns.substring(with: m.range(at: 3)).lowercased()
            let isWidth = axis == "width" || axis == "w" || axis == "宽" || axis == "宽度"
            let w: Double = isWidth ? given : given * rw / rh
            let h: Double = isWidth ? given * rh / rw : given
            let wStr = Calculation.format(roundTo2(w))
            let hStr = Calculation.format(roundTo2(h))
            let wRaw = Calculation.format(roundTo2(w)).replacingOccurrences(of: ",", with: "")
            let hRaw = Calculation.format(roundTo2(h)).replacingOccurrences(of: ",", with: "")
            let mp = (w * h) / 1_000_000.0
            let mpNote = mp >= 0.1 ? "  ·  约 \(Calculation.format(roundTo2(mp))) MP" : ""
            return Calculation(
                title: "比例尺寸计算",
                source: "\(Calculation.format(rw)):\(Calculation.format(rh)) (\(isWidth ? "宽" : "高") \(Calculation.format(given)))",
                from: "按比例推算",
                to: isWidth ? "高 = \(hStr)" : "宽 = \(wStr)",
                output: "\(wRaw) × \(hRaw)",
                customCopyText: "\(wRaw)x\(hRaw)",
                detail: "宽 \(wStr) × 高 \(hStr)\(mpNote)"
            )
        }

        // 1920:1080 / 1920x1080 比例
        if let m = ratioReduceRegex.firstMatch(in: text, range: range),
           let w = Int64(ns.substring(with: m.range(at: 1))),
           let h = Int64(ns.substring(with: m.range(at: 3))),
           w > 0, h > 0 {
            let sep = ns.substring(with: m.range(at: 2))
            let hasKeyword = m.range(at: 4).location != NSNotFound
            // Avoid hijacking clock times (9:30) or plain multiplication (16x9) without explicit intent.
            if sep == ":" || sep == "：" {
                guard hasKeyword || max(w, h) >= 100 else { return nil }
            } else {
                guard hasKeyword else { return nil }
            }
            let divisor = gcd(w, h)
            let rw = w / divisor
            let rh = h / divisor
            let decimalRatio = Double(w) / Double(h)
            let pixels = Double(w) * Double(h)
            var details = ["比值 \(Calculation.format(roundTo4(decimalRatio))):1"]
            if let approx = nearestCommonRatio(decimalRatio), approx != "\(rw):\(rh)" {
                details.append("约 \(approx)")
            }
            if pixels >= 100_000 {
                let (exactPixels, overflow) = UInt64(w).multipliedReportingOverflow(by: UInt64(h))
                let mpText = "\(Calculation.format(roundTo2(pixels / 1_000_000.0))) MP"
                details.append(overflow ? mpText : "\(mpText) (\(formatUnsignedDec(exactPixels)) px)")
            }
            let ratioText = "\(rw):\(rh)"
            return Calculation(
                title: "比例计算",
                source: "\(w) × \(h)",
                from: "分辨率 / 尺寸",
                to: "最简比例",
                output: ratioText,
                customCopyText: ratioText,
                detail: details.joined(separator: "  ·  ")
            )
        }

        return nil
    }

    // MARK: - Helpers

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var x = abs(a), y = abs(b)
        while y != 0 { let r = x % y; x = y; y = r }
        return max(1, x)
    }

    private static func nearestCommonRatio(_ ratio: Double) -> String? {
        let common: [(String, Double)] = [
            ("16:9", 16.0 / 9.0), ("16:10", 1.6), ("21:9", 21.0 / 9.0),
            ("4:3", 4.0 / 3.0), ("3:2", 1.5), ("1:1", 1.0), ("9:16", 9.0 / 16.0)
        ]
        for (label, value) in common where abs(ratio - value) / value < 0.03 {
            return label
        }
        return nil
    }

    private static func formatUnsignedDec(_ value: UInt64) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US")))
    }

    private static func formatDecimalString(_ raw: String) -> String {
        let neg = raw.hasPrefix("-")
        let body = neg ? String(raw.dropFirst()) : raw
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        let intStr = String(parts[0])
        var grouped = ""
        for (i, ch) in intStr.reversed().enumerated() {
            if i > 0 && i % 3 == 0 { grouped.append(",") }
            grouped.append(ch)
        }
        let head = (neg ? "-" : "") + String(grouped.reversed())
        return parts.count == 2 ? "\(head).\(parts[1])" : head
    }

    private static func groupBits(_ raw: String) -> String {
        var out = ""
        for (i, ch) in raw.reversed().enumerated() {
            if i > 0 && i % 4 == 0 { out.append("_") }
            out.append(ch)
        }
        return String(out.reversed())
    }

    private static func formatIECBytes(_ value: UInt64) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
        var v = Double(value)
        var idx = 0
        while v >= 1024 && idx < units.count - 1 {
            v /= 1024
            idx += 1
        }
        return "\(Calculation.format(v)) \(units[idx])"
    }

    private static func formatPercent(_ value: Double) -> String {
        let rounded = roundTo2(value)
        return "\(Calculation.format(rounded))%"
    }

    private static func roundTo2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    private static func roundTo4(_ value: Double) -> Double {
        (value * 10_000.0).rounded() / 10_000.0
    }

    private static func formatIPv4(_ ip: UInt32) -> String {
        "\((ip >> 24) & 255).\((ip >> 16) & 255).\((ip >> 8) & 255).\(ip & 255)"
    }

    private static func formatChmodTriad(_ bits: Int, specialBit: Bool, specialChar: Character) -> String {
        let r: Character = (bits & 4) != 0 ? "r" : "-"
        let w: Character = (bits & 2) != 0 ? "w" : "-"
        let x: Character
        if specialBit {
            x = (bits & 1) != 0 ? specialChar : Character(specialChar.uppercased())
        } else {
            x = (bits & 1) != 0 ? "x" : "-"
        }
        return String([r, w, x])
    }

    private static func triadLetters(_ bits: Int) -> String {
        var s = ""
        if (bits & 4) != 0 { s.append("r") }
        if (bits & 2) != 0 { s.append("w") }
        if (bits & 1) != 0 { s.append("x") }
        return s
    }

    private static func describeTriadCN(_ bits: Int) -> String {
        var parts: [String] = []
        if (bits & 4) != 0 { parts.append("读") }
        if (bits & 2) != 0 { parts.append("写") }
        if (bits & 1) != 0 { parts.append("执行") }
        return parts.isEmpty ? "无" : parts.joined()
    }

    private static func parseSymbolicTriad(_ r: Character, _ w: Character, _ x: Character, specialChar: Character) -> (Int, Bool) {
        var val = 0
        var special = false
        if r == "r" || r == "R" { val |= 4 }
        if w == "w" || w == "W" { val |= 2 }
        if x == "x" || x == "X" {
            val |= 1
        } else if x == specialChar {
            val |= 1; special = true
        } else if String(x) == specialChar.uppercased() {
            special = true
        }
        return (val, special)
    }

    private static let maxDisplaySeconds = 3.1536e15 // ~100 million years, safely within Int64

    private static func dataUnitBytes(_ unit: String) -> Double {
        // Keep Gb (gigabits) distinct from GB while accepting lowercase gb for gigabytes (matches core/src/units.rs).
        switch unit {
        case "b": return 0.125
        case "Kb": return 125
        case "Mb": return 125_000
        case "Gb": return 125_000_000
        case "Tb": return 125_000_000_000
        case "Pb": return 125_000_000_000_000
        case "Kib": return 128
        case "Mib": return 131_072
        case "Gib": return 134_217_728
        case "Tib": return 137_438_953_472
        default: break
        }
        switch unit.lowercased() {
        case "b": return 1
        case "kb": return 1_000
        case "mb": return 1_000_000
        case "gb": return 1_000_000_000
        case "tb": return 1_000_000_000_000
        case "pb": return 1_000_000_000_000_000
        case "kib": return 1_024
        case "mib": return 1_048_576
        case "gib": return 1_073_741_824
        case "tib": return 1_099_511_627_776
        default: return 0
        }
    }

    private static func rateUnitBytesPerSecond(_ raw: String) -> Double {
        // Distinguish Bytes/s (uppercase 'B', e.g. MB/s, MB/S, MBps) from bits/s (lowercase 'b', e.g. Mbps, Mb/s).
        let isBytes = raw.contains("B")
        let lower = raw.lowercased()
        let prefixScale: Double
        if lower.hasPrefix("t") { prefixScale = 1_000_000_000_000 }
        else if lower.hasPrefix("g") { prefixScale = 1_000_000_000 }
        else if lower.hasPrefix("m") { prefixScale = 1_000_000 }
        else if lower.hasPrefix("k") { prefixScale = 1_000 }
        else { prefixScale = 1 }
        return isBytes ? prefixScale : (prefixScale / 8.0)
    }

    private static func formatDurationShort(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds <= maxDisplaySeconds else { return "超出范围" }
        let rounded = Int64(seconds.rounded())
        if rounded == 0 { return "0s" }
        let days = rounded / 86_400
        let hours = (rounded % 86_400) / 3_600
        let mins = (rounded % 3_600) / 60
        let secs = rounded % 60
        var parts: [String] = []
        if days > 0 { parts.append("\(days)d") }
        if hours > 0 { parts.append("\(hours)h") }
        if mins > 0 { parts.append("\(mins)m") }
        if secs > 0 || parts.isEmpty { parts.append("\(secs)s") }
        return parts.joined(separator: " ")
    }

    private static func formatDurationCN(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds <= maxDisplaySeconds else { return "超出范围" }
        if seconds < 1 {
            return "\(Calculation.format(roundTo2(seconds * 1000.0))) 毫秒"
        }
        if seconds < 60 {
            return "\(Calculation.format(roundTo2(seconds))) 秒"
        }
        let rounded = Int64(seconds.rounded())
        let days = rounded / 86_400
        let hours = (rounded % 86_400) / 3_600
        let mins = (rounded % 3_600) / 60
        let secs = rounded % 60
        var parts: [String] = []
        if days > 0 { parts.append("\(days) 天") }
        if hours > 0 { parts.append("\(hours) 小时") }
        if mins > 0 { parts.append("\(mins) 分") }
        if secs > 0 && days == 0 { parts.append("\(secs) 秒") }
        return parts.joined(separator: " ")
    }

    private static func formatClock(_ date: Date, in timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private static func formatShortDate(_ date: Date, in timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd EEEE"
        return formatter.string(from: date)
    }

    private static func formatUTCOffset(_ timeZone: TimeZone, at date: Date) -> String {
        let seconds = timeZone.secondsFromGMT(for: date)
        if seconds == 0 { return "UTC" }
        let sign = seconds >= 0 ? "+" : "-"
        let absSec = abs(seconds)
        let h = absSec / 3600
        let m = (absSec % 3600) / 60
        return m == 0 ? "UTC\(sign)\(h)" : String(format: "UTC%@%d:%02d", sign, h, m)
    }

    private static func describeOffsetDiff(from src: TimeZone, to dst: TimeZone, at date: Date) -> String {
        let diffSec = dst.secondsFromGMT(for: date) - src.secondsFromGMT(for: date)
        if diffSec == 0 { return "与源时区相同" }
        let direction = diffSec > 0 ? "快" : "慢"
        let absMin = abs(diffSec) / 60
        let h = absMin / 60
        let m = absMin % 60
        if m == 0 { return "比源时区\(direction) \(h) 小时" }
        if h == 0 { return "比源时区\(direction) \(m) 分钟" }
        return "比源时区\(direction) \(h) 小时 \(m) 分钟"
    }
}
