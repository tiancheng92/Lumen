import AppKit
import Foundation

enum RedactionMode: String, CaseIterable, Sendable {
    case placeholder = "占位替换"
    case mask = "星号掩码"
}

enum RedactionCategory: String, CaseIterable, Identifiable, Sendable {
    case secrets
    case phone
    case email
    case identity
    case network

    var id: Self { self }

    var title: String {
        switch self {
        case .secrets: "令牌与密钥"
        case .phone: "手机号"
        case .email: "邮箱"
        case .identity: "证件与卡号"
        case .network: "IP 与 MAC"
        }
    }

    var symbol: String {
        switch self {
        case .secrets: "key.fill"
        case .phone: "phone.fill"
        case .email: "envelope.fill"
        case .identity: "creditcard.fill"
        case .network: "network"
        }
    }
}

struct RedactionResult: Equatable, Sendable {
    let output: String
    let counts: [RedactionCategory: Int]

    var totalCount: Int { counts.values.reduce(0, +) }
    var hasChanges: Bool { totalCount > 0 }
}

enum PrivacyRedactor {
    static func validateSize(_ bytes: Int) throws {
        guard bytes <= 1_048_576 else { throw LumenError("文本超过 1 MiB 上限，请分段脱敏") }
    }

    static func process(_ text: String, categories: Set<RedactionCategory> = Set(RedactionCategory.allCases),
                        mode: RedactionMode = .placeholder) async throws -> RedactionResult {
        try validateSize(text.utf8.count)
        try Task.checkCancellation()
        let result = await Task.detached(priority: .userInitiated) {
            redact(text, categories: categories, mode: mode)
        }.value
        try Task.checkCancellation()
        return result
    }

    private struct Span {
        let range: Range<String.Index>
        let nsRange: NSRange
        let category: RedactionCategory
        let priority: Int
        let replacement: String
    }

    // Compiled regex cache (NSRegularExpression is thread-safe once initialized).
    private static let pemRegex = regex(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#)
    private static let urlCredRegex = regex(#"\b([a-zA-Z][a-zA-Z0-9+.-]{1,15}://)([^/\s:@]{1,64}):([^/\s@]{1,128})@"#)
    private static let jwtRegex = regex(#"(?<![A-Za-z0-9_-])(eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*)(?![A-Za-z0-9_-])"#)
    private static let knownSecretRegex = regex(
        #"(?<![A-Za-z0-9_-])(?:sk-(?:proj-|ant-|live-|test-)?[A-Za-z0-9_-]{16,}|AKIA[0-9A-Z]{16}|ASIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{22,}|glpat-[A-Za-z0-9_-]{16,}|AIza[0-9A-Za-z_-]{35}|xox[baprs]-[0-9A-Za-z-]{10,}|ops_[A-Za-z0-9_-]{20,}|npm_[A-Za-z0-9]{20,}|hf_[A-Za-z0-9]{20,})(?![A-Za-z0-9_-])"#
    )
    private static let authHeaderRegex = regex(
        #"(?i)(["']?authorization["']?\s*[:=]\s*["']?(?:bearer|basic|token)\s+)([A-Za-z0-9._~+/=-]{8,})"#
    )
    private static let cookieHeaderRegex = regex(
        #"(?i)(?:["'](?:set-)?cookie["']\s*[:=]\s*(?:"([^"\r\n]+)"|'([^'\r\n]+)')|"(?:set-)?cookie\s*:\s*([^"\r\n]+)"|'(?:set-)?cookie\s*:\s*([^'\r\n]+)'|(?:^|[\r\n])[ \t]*(?:set-)?cookie\s*:\s*([^\r\n]+)|(?<!["'])(?:set-)?cookie\s*:\s*([^\r\n"']+))"#
    )
    private static let kvSecretRegex = regex(
        #"(?i)(?:["']?(?:api[_-]?key|apikey|access[_-]?token|refresh[_-]?token|auth[_-]?token|secret[_-]?key|client[_-]?secret|private[_-]?key|app[_-]?secret|password|passwd|pwd|secret|token|session[_-]?id)["']?)\s*[:=]\s*(?:"([^"\r\n]{6,})"|'([^'\r\n]{6,})'|([^"'\s,;}\]]{6,}))"#
    )
    private static let emailRegex = regex(
        #"(?<![A-Za-z0-9._%+-])([A-Za-z0-9._%+-]{1,64})@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)(?![A-Za-z0-9._%+-])"#
    )
    private static let phoneRegex = regex(
        #"(?<![A-Za-z0-9])(\+?86[\s-]?)?(1[3-9]\d)([\s-]?)\d{4}\3(\d{4})(?![A-Za-z0-9])"#
    )
    private static let idCardRegex = regex(
        #"(?<![A-Za-z0-9])([1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx])(?![A-Za-z0-9])"#
    )
    private static let bankCardRegex = regex(
        #"(?<![A-Za-z0-9-])((?:\d[ -]?){15,18}\d)(?![A-Za-z0-9-])"#
    )
    private static let ipv4Regex = regex(
        #"(?<![A-Za-z0-9._])((?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3})(?![A-Za-z0-9.])"#
    )
    private static let ipv6Regex = regex(
        #"(\[)?(?<![A-Za-z0-9_])(?<![A-Fa-f0-9:]:)((?:[A-Fa-f0-9]{0,4}:){2,8}[A-Fa-f0-9]{0,4}(?:\.[0-9]{1,3}){0,3})(?![A-Za-z0-9_:])(\])?"#
    )
    private static let macRegex = regex(
        #"(?<![A-Fa-f0-9:-])((?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2})(?![A-Fa-f0-9:-])"#
    )

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    static func redact(_ text: String,
                       categories: Set<RedactionCategory> = Set(RedactionCategory.allCases),
                       mode: RedactionMode = .placeholder) -> RedactionResult {
        guard !text.isEmpty, !categories.isEmpty else {
            return RedactionResult(output: text, counts: [:])
        }
        let nsText = text as NSString
        let full = NSRange(location: 0, length: nsText.length)
        var candidates: [Span] = []

        func add(_ nsRange: NSRange, category: RedactionCategory, priority: Int, replacement: String) {
            guard nsRange.location != NSNotFound, nsRange.length > 0,
                  let range = Range(nsRange, in: text) else { return }
            candidates.append(Span(range: range, nsRange: nsRange, category: category, priority: priority, replacement: replacement))
        }

        if categories.contains(.secrets) {
            for m in pemRegex.matches(in: text, range: full) {
                add(m.range, category: .secrets, priority: 100,
                    replacement: mode == .placeholder ? "[PRIVATE_KEY]" : "-----BEGIN PRIVATE KEY-----\n***\n-----END PRIVATE KEY-----")
            }
            for m in urlCredRegex.matches(in: text, range: full) {
                let scheme = nsText.substring(with: m.range(at: 1))
                let user = nsText.substring(with: m.range(at: 2))
                let rep = mode == .placeholder
                    ? "\(scheme)[USER]:[PASSWORD]@"
                    : "\(scheme)\(maskToken(user, keepHead: 1, keepTail: 0)):****@"
                add(m.range, category: .secrets, priority: 95, replacement: rep)
            }
            for m in jwtRegex.matches(in: text, range: full) {
                let raw = nsText.substring(with: m.range(at: 1))
                add(m.range(at: 1), category: .secrets, priority: 90,
                    replacement: mode == .placeholder ? "[JWT]" : maskToken(raw, keepHead: 8, keepTail: 4))
            }
            for m in knownSecretRegex.matches(in: text, range: full) {
                let raw = nsText.substring(with: m.range)
                add(m.range, category: .secrets, priority: 85,
                    replacement: mode == .placeholder ? "[API_KEY]" : maskToken(raw, keepHead: 4, keepTail: 4))
            }
            for m in authHeaderRegex.matches(in: text, range: full) {
                let valueRange = m.range(at: 2)
                let raw = nsText.substring(with: valueRange)
                guard !isAlreadyPlaceholder(raw) else { continue }
                add(valueRange, category: .secrets, priority: 82,
                    replacement: mode == .placeholder ? "[TOKEN]" : maskToken(raw, keepHead: 4, keepTail: 4))
            }
            for m in cookieHeaderRegex.matches(in: text, range: full) {
                var valueRange = NSRange(location: NSNotFound, length: 0)
                for idx in 1...6 where m.range(at: idx).location != NSNotFound {
                    valueRange = m.range(at: idx)
                    break
                }
                guard valueRange.location != NSNotFound else { continue }
                let raw = nsText.substring(with: valueRange).trimmingCharacters(in: .whitespaces)
                guard !raw.isEmpty, !isAlreadyPlaceholder(raw) else { continue }
                // Mask the whole header even if a single cookie also matches a token rule.
                add(valueRange, category: .secrets, priority: 99,
                    replacement: mode == .placeholder ? "[COOKIE]" : "****")
            }
            for m in kvSecretRegex.matches(in: text, range: full) {
                let valueRange: NSRange
                if m.range(at: 1).location != NSNotFound { valueRange = m.range(at: 1) }
                else if m.range(at: 2).location != NSNotFound { valueRange = m.range(at: 2) }
                else { valueRange = m.range(at: 3) }
                guard valueRange.location != NSNotFound else { continue }
                let raw = nsText.substring(with: valueRange)
                guard !isAlreadyPlaceholder(raw), !isBenignLiteral(raw) else { continue }
                add(valueRange, category: .secrets, priority: 75,
                    replacement: mode == .placeholder ? "[SECRET]" : maskToken(raw, keepHead: 2, keepTail: 2))
            }
        }

        if categories.contains(.identity) {
            for m in idCardRegex.matches(in: text, range: full) {
                let raw = nsText.substring(with: m.range(at: 1))
                guard isValidChineseID(raw) else { continue }
                let rep = mode == .placeholder
                    ? "[ID_CARD]"
                    : "\(raw.prefix(6))********\(raw.suffix(4))"
                add(m.range(at: 1), category: .identity, priority: 70, replacement: rep)
            }
            for m in bankCardRegex.matches(in: text, range: full) {
                let raw = nsText.substring(with: m.range(at: 1))
                let digits = raw.filter(\.isNumber)
                guard (16...19).contains(digits.count), passesLuhn(digits) else { continue }
                // Exclude 18-digit strings that are already matched as ID cards.
                if digits.count == 18 && isValidChineseID(digits) { continue }
                let rep = mode == .placeholder
                    ? "[BANK_CARD]"
                    : "\(digits.prefix(4)) **** **** \(digits.suffix(4))"
                add(m.range(at: 1), category: .identity, priority: 68, replacement: rep)
            }
        }

        if categories.contains(.email) {
            for m in emailRegex.matches(in: text, range: full) {
                let user = nsText.substring(with: m.range(at: 1))
                let domain = nsText.substring(with: m.range(at: 2))
                let rep: String
                if mode == .placeholder {
                    rep = "[EMAIL]"
                } else {
                    let head = user.prefix(min(2, max(1, user.count - 1)))
                    let domainParts = domain.split(separator: ".")
                    let maskedDomain = domainParts.count >= 2
                        ? "\(domainParts[0].prefix(1))***.\(domainParts.dropFirst().joined(separator: "."))"
                        : domain
                    rep = "\(head)***@\(maskedDomain)"
                }
                add(m.range, category: .email, priority: 65, replacement: rep)
            }
        }

        if categories.contains(.phone) {
            for m in phoneRegex.matches(in: text, range: full) {
                let prefix = m.range(at: 1).location != NSNotFound ? nsText.substring(with: m.range(at: 1)) : ""
                let head = nsText.substring(with: m.range(at: 2))
                let tail = nsText.substring(with: m.range(at: 4))
                let rep = mode == .placeholder ? "[PHONE]" : "\(prefix)\(head)****\(tail)"
                add(m.range, category: .phone, priority: 60, replacement: rep)
            }
        }

        if categories.contains(.network) {
            for m in ipv4Regex.matches(in: text, range: full) {
                let raw = nsText.substring(with: m.range(at: 1))
                guard case .valid(let canonical, false, let special) = IPAddressInput.parse(raw) else { continue }
                if special == .unspecified || special == .loopback { continue }
                let rep: String
                if mode == .placeholder {
                    rep = special == .privateLAN || special == .carrierNAT ? "[PRIVATE_IP]" : "[IP]"
                } else {
                    let parts = canonical.split(separator: ".")
                    rep = parts.count == 4 ? "\(parts[0]).\(parts[1]).*.*" : "*.*.*.*"
                }
                add(m.range(at: 1), category: .network, priority: 55, replacement: rep)
            }
            for m in ipv6Regex.matches(in: text, range: full) {
                let raw = nsText.substring(with: m.range(at: 2))
                guard case .valid(_, true, let special) = IPAddressInput.parse(raw),
                      special != .unspecified, special != .loopback else { continue }
                let bracketed = m.range(at: 1).location != NSNotFound && m.range(at: 3).location != NSNotFound
                let label = special == .privateLAN || special == .carrierNAT ? "PRIVATE_IP" : "IP"
                let replacement = mode == .mask ? "****:****" : (bracketed ? label : "[\(label)]")
                add(m.range(at: 2), category: .network, priority: 56, replacement: replacement)
            }
            for m in macRegex.matches(in: text, range: full) {
                let raw = nsText.substring(with: m.range(at: 1))
                let sep = raw.contains("-") ? "-" : ":"
                let parts = raw.split(separator: Character(sep))
                let rep = mode == .placeholder
                    ? "[MAC]"
                    : (parts.count == 6 ? "\(parts[0])\(sep)\(parts[1])\(sep)**\(sep)**\(sep)**\(sep)\(parts[5])" : "[MAC]")
                add(m.range(at: 1), category: .network, priority: 50, replacement: rep)
            }
        }

        // Resolve overlaps in O(N log N): higher priority first, then longer span, then earlier start.
        let ordered = candidates.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.nsRange.length != rhs.nsRange.length { return lhs.nsRange.length > rhs.nsRange.length }
            return lhs.nsRange.location < rhs.nsRange.location
        }

        // Maintain accepted intervals sorted by UTF-16 location for O(log N) overlap checks.
        var accepted: [Span] = []
        accepted.reserveCapacity(ordered.count)
        for span in ordered {
            let start = span.nsRange.location
            let end = NSMaxRange(span.nsRange)
            var lo = 0, hi = accepted.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if accepted[mid].nsRange.location < start { lo = mid + 1 }
                else { hi = mid }
            }
            if lo > 0 && NSMaxRange(accepted[lo - 1].nsRange) > start { continue }
            if lo < accepted.count && accepted[lo].nsRange.location < end { continue }
            accepted.insert(span, at: lo)
        }

        var output = text
        var counts: [RedactionCategory: Int] = [:]
        for span in accepted.reversed() {
            output.replaceSubrange(span.range, with: span.replacement)
            counts[span.category, default: 0] += 1
        }
        return RedactionResult(output: output, counts: counts)
    }

    private static func isAlreadyPlaceholder(_ value: String) -> Bool {
        (value.hasPrefix("[") && value.hasSuffix("]"))
            || (value.hasPrefix("<") && value.hasSuffix(">"))
            || value.allSatisfy({ $0 == "*" || $0 == "•" })
    }

    private static func isBenignLiteral(_ value: String) -> Bool {
        let lower = value.lowercased()
        return ["true", "false", "null", "nil", "none", "undefined", "empty", "required", "optional", "string", "number"].contains(lower)
            || lower.hasPrefix("${") || lower.hasPrefix("$")
    }

    private static func maskToken(_ raw: String, keepHead: Int, keepTail: Int) -> String {
        guard raw.count > keepHead + keepTail + 2 else { return "****" }
        return "\(raw.prefix(keepHead))****\(raw.suffix(keepTail))"
    }

    static func isValidChineseID(_ raw: String) -> Bool {
        guard raw.count == 18 else { return false }
        let chars = Array(raw.uppercased())
        let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
        let checkCodes: [Character] = ["1", "0", "X", "9", "8", "7", "6", "5", "4", "3", "2"]
        var sum = 0
        for i in 0..<17 {
            guard let digit = chars[i].wholeNumberValue else { return false }
            sum += digit * weights[i]
        }
        return chars[17] == checkCodes[sum % 11]
    }

    static func passesLuhn(_ digits: String) -> Bool {
        guard !digits.isEmpty else { return false }
        var sum = 0
        var double = false
        for ch in digits.reversed() {
            guard let n = ch.wholeNumberValue else { return false }
            if double {
                let v = n * 2
                sum += v > 9 ? v - 9 : v
            } else {
                sum += n
            }
            double.toggle()
        }
        return sum % 10 == 0
    }
}
