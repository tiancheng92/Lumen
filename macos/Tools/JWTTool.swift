import Foundation

struct JWTClaim: Identifiable, Equatable, Sendable {
    enum Tone: Equatable, Sendable { case normal, good, warning, danger }
    let key: String
    let label: String
    let value: String
    let detail: String?
    let tone: Tone
    var id: String { key }
}

struct JWTDecoded: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case valid(String)
        case expired(String)
        case notBefore(String)
        case invalidDate(String)
        case unsecured
        case encrypted
        case noExpiry

        var label: String {
            switch self {
            case .valid: "有效期内"
            case .expired: "已过期"
            case .notBefore: "尚未生效"
            case .invalidDate: "时间字段无效"
            case .unsecured: "无签名 (none)"
            case .encrypted: "JWE 加密令牌"
            case .noExpiry: "未设过期时间"
            }
        }

        var detail: String {
            switch self {
            case .valid(let text): text
            case .expired(let text): text
            case .notBefore(let text): text
            case .invalidDate(let fields): "\(fields) 应为有效的 Unix 时间戳（秒）。"
            case .unsecured: "Header 声明 alg=none，未携带有效签名。"
            case .encrypted: "该令牌为 5 段 JWE 加密格式，仅 Header 明文可见，载荷已加密。"
            case .noExpiry: "Payload 中不包含 exp 字段。"
            }
        }
    }

    let algorithm: String
    let type: String
    let keyID: String?
    let headerJSON: String
    let payloadJSON: String?
    let signatureBytes: Int
    let isEncrypted: Bool
    let status: Status
    let claims: [JWTClaim]

    var copyText: String {
        payloadJSON ?? headerJSON
    }

    static func cleanedToken(_ raw: String) -> String {
        func unquote(_ s: String) -> String {
            var value = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return value
        }
        var text = unquote(raw)
        if text.lowercased().hasPrefix("bearer ") {
            text = unquote(String(text.dropFirst(7)))
        }
        return text
    }

    static func looksLikeJWT(_ raw: String) -> Bool {
        let token = cleanedToken(raw)
        guard (16...65_536).contains(token.utf8.count), !token.contains(where: \.isWhitespace) else { return false }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 || parts.count == 5 else { return false }
        guard let headerData = decodeBase64URL(parts[0]),
              let headerObj = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              headerObj["alg"] is String || headerObj["typ"] is String else { return false }
        if parts.count == 5 {
            return headerObj["enc"] is String
        }
        guard let payloadData = decodeBase64URL(parts[1]),
              (try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]) != nil else { return false }
        return parts[2].isEmpty || decodeBase64URL(parts[2]) != nil
    }

    static func decode(_ raw: String, now: Date = Date()) throws -> Self {
        let token = cleanedToken(raw)
        guard !token.isEmpty else { throw LumenError("请输入或粘贴 JWT（支持 Bearer 前缀）") }
        guard !token.contains(where: \.isWhitespace) else {
            throw LumenError("JWT 不能包含空格或换行，请检查粘贴内容")
        }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 || parts.count == 5 else {
            throw LumenError("JWT 应由英文点号分隔为 3 段（JWS）或 5 段（JWE），当前共 \(parts.count) 段")
        }
        guard let headerData = decodeBase64URL(parts[0]),
              let headerString = String(data: headerData, encoding: .utf8),
              let headerDict = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
            throw LumenError("Header 不是有效的 Base64URL 编码 JSON 对象")
        }
        let headerJSON = prettyJSON(headerString)
        let algorithm = (headerDict["alg"] as? String) ?? "未知"
        let type = (headerDict["typ"] as? String) ?? (parts.count == 5 ? "JWE" : "JWT")
        let keyID = headerDict["kid"] as? String

        if parts.count == 5 {
            return Self(
                algorithm: algorithm,
                type: type,
                keyID: keyID,
                headerJSON: headerJSON,
                payloadJSON: nil,
                signatureBytes: 0,
                isEncrypted: true,
                status: .encrypted,
                claims: []
            )
        }

        guard let payloadData = decodeBase64URL(parts[1]),
              let payloadString = String(data: payloadData, encoding: .utf8),
              let payloadDict = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            throw LumenError("Payload 不是有效的 Base64URL 编码 JSON 对象")
        }
        let payloadJSON = prettyJSON(payloadString)
        let signatureData: Data
        if parts[2].isEmpty {
            signatureData = Data()
        } else {
            guard let decodedSig = decodeBase64URL(parts[2]) else {
                throw LumenError("Signature 段包含无效的 Base64URL 字符")
            }
            signatureData = decodedSig
        }

        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var invalidDates: [String] = []
        func numericDate(_ key: String) -> Date? {
            guard let raw = payloadDict[key] else { return nil }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, (-62_135_596_800...253_402_300_799).contains(number.doubleValue) else {
                invalidDates.append(key)
                return nil
            }
            return Date(timeIntervalSince1970: number.doubleValue)
        }

        let exp = numericDate("exp")
        let nbf = numericDate("nbf")
        let iat = numericDate("iat")

        var claims: [JWTClaim] = []
        if let exp {
            let delta = exp.timeIntervalSince(now)
            let expired = delta <= 0
            let rel = expired ? "已过期 \(formatDuration(-delta))" : "剩余 \(formatDuration(delta))"
            claims.append(JWTClaim(key: "exp", label: "过期时间 (exp)", value: formatter.string(from: exp) + " CST",
                                   detail: rel, tone: expired ? .danger : .good))
        }
        if let nbf {
            let delta = nbf.timeIntervalSince(now)
            let pending = delta > 0
            let rel = pending ? "\(formatDuration(delta))后生效" : "已于 \(formatDuration(-delta))前生效"
            claims.append(JWTClaim(key: "nbf", label: "生效时间 (nbf)", value: formatter.string(from: nbf) + " CST",
                                   detail: rel, tone: pending ? .warning : .normal))
        }
        if let iat {
            let delta = now.timeIntervalSince(iat)
            let rel = delta >= 0 ? "\(formatDuration(delta))前签发" : "\(formatDuration(-delta))后（时钟超前）"
            claims.append(JWTClaim(key: "iat", label: "签发时间 (iat)", value: formatter.string(from: iat) + " CST",
                                   detail: rel, tone: .normal))
        }
        if let iss = payloadDict["iss"] as? String, !iss.isEmpty {
            claims.append(JWTClaim(key: "iss", label: "签发者 (iss)", value: iss, detail: nil, tone: .normal))
        }
        if let sub = payloadDict["sub"] as? String, !sub.isEmpty {
            claims.append(JWTClaim(key: "sub", label: "主体 (sub)", value: sub, detail: nil, tone: .normal))
        }
        if let aud = payloadDict["aud"] {
            let audValue: String? = if let s = aud as? String, !s.isEmpty { s }
            else if let arr = aud as? [String], !arr.isEmpty { arr.joined(separator: ", ") }
            else { nil }
            if let audValue {
                claims.append(JWTClaim(key: "aud", label: "受众 (aud)", value: audValue, detail: nil, tone: .normal))
            }
        }
        if let jti = payloadDict["jti"] as? String, !jti.isEmpty {
            claims.append(JWTClaim(key: "jti", label: "令牌 ID (jti)", value: jti, detail: nil, tone: .normal))
        }

        let status: Status
        if algorithm.lowercased() == "none" || signatureData.isEmpty {
            status = .unsecured
        } else if let exp, exp <= now {
            status = .expired("已过期 \(formatDuration(now.timeIntervalSince(exp)))")
        } else if let nbf, nbf > now {
            status = .notBefore("将在 \(formatDuration(nbf.timeIntervalSince(now)))后生效")
        } else if !invalidDates.isEmpty {
            status = .invalidDate(invalidDates.joined(separator: "、"))
        } else if let exp {
            status = .valid("剩余有效期 \(formatDuration(exp.timeIntervalSince(now)))")
        } else {
            status = .noExpiry
        }

        return Self(
            algorithm: algorithm,
            type: type,
            keyID: keyID,
            headerJSON: headerJSON,
            payloadJSON: payloadJSON,
            signatureBytes: signatureData.count,
            isEncrypted: false,
            status: status,
            claims: claims
        )
    }

    static func decodeBase64URL(_ segment: Substring) -> Data? {
        guard !segment.isEmpty else { return nil }
        var normalized = String()
        normalized.reserveCapacity(segment.count + 2)
        for byte in segment.utf8 {
            switch byte {
            case 45: normalized.append("+") // '-'
            case 95: normalized.append("/") // '_'
            case 48...57, 65...90, 97...122, 61: // 0-9, A-Z, a-z, '='
                normalized.append(Character(UnicodeScalar(byte)))
            default:
                return nil
            }
        }
        let remainder = normalized.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { normalized.append(String(repeating: "=", count: 4 - remainder)) }
        return Data(base64Encoded: normalized)
    }

    private static func prettyJSON(_ raw: String) -> String {
        var valid = false
        guard !raw.utf8.contains(0), let ptr = lumen_format_json(raw, true, &valid) else { return raw }
        defer { lumen_free(ptr) }
        return valid ? String(cString: ptr) : raw
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded())
        if total < 60 { return "\(total) 秒" }
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 {
            return hours > 0 ? "\(days) 天 \(hours) 小时" : "\(days) 天"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours) 小时 \(minutes) 分钟" : "\(hours) 小时"
        }
        return "\(minutes) 分钟"
    }
}
