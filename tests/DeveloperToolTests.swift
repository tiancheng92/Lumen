import Foundation

func testDeveloperTools() throws {
    for (text, tool) in [("ts now", DeveloperTool.timestamp), ("时间戳", .timestamp),
                         ("JSON {}", .json), ("b64", .base64), ("Base64 QQ==", .base64)] {
        let hits = try Search.query(text, scope: .commands, limit: 10, ticket: 0)
        precondition(hits == [tool.hit] && hits.first?.developerTool == tool)
    }
    precondition(DeveloperTool.query("ts ")?.input == "")
    precondition(DeveloperTool.query("b64   a ")?.input == "  a ")
    precondition(DeveloperTool.query("json.txt") == nil && DeveloperTool.query("tsconfig") == nil)
    for (input, tool) in [(#"{"id":1}"#, DeveloperTool.json), ("[false,2]", .json), ("1735689600", .timestamp),
                          ("1735689600123", .timestamp), ("SGVsbG8=", .base64), ("5Lit5paH", .base64)] {
        for scope in [Scope.all, .commands] {
            let results = try Search.query("  \(input)\n", scope: scope, limit: 1, ticket: 0)
            precondition(results.count == 1 && results[0].developerTool == tool && results[0].detectedInput == input)
        }
        for scope in [Scope.files, .apps] {
            let results = try Search.query(input, scope: scope, limit: 1, ticket: 0)
            precondition(results.allSatisfy { $0.detectedInput == nil })
        }
    }
    for input in ["", "3306", "123456789", "17000000000", "1+2", "true", "[ERROR]", "{a:1}",
                  "README", "Ghostty", "port 3306", "test", "////", "AAAA", "https://example.org"] {
        precondition(DeveloperTool.detect(input) == nil, input)
    }
    let ts = DeveloperTool.timestamp
    let epoch = try ts.convert("0", mode: .auto)
    precondition(epoch.text == "1970-01-01 08:00:00.000")
    let fromSeconds = try ts.convert("1735689600", mode: .auto)
    let fromMillis = try ts.convert("1735689600123", mode: .auto)
    let fromDate = try ts.convert("2025-01-01 08:00:00", mode: .auto)
    let now = try ts.convert("now", mode: .auto, now: Date(timeIntervalSince1970: 123.456))
    precondition(fromSeconds.text == "2025-01-01 08:00:00.000")
    precondition(fromMillis.times[1].value == "2025-01-01 00:00:00.123")
    precondition(fromDate.text == "1735689600" && now.times.last?.value == "123456")
    let before = try ts.convert("-1ms", mode: .auto)
    precondition(before.times[2].value == "-1" && before.times[1].value.hasSuffix("59.999"))

    let json = #"{"a":[true,{"b":"}"}],"a":123456789012345678901}"#
    let pretty = try DeveloperTool.json.convert(json, mode: .pretty)
    let lines = pretty.json!
    precondition(lines.visible([0]) == [0] && lines.visible([1]) == [0, 1, 7, 8])
    let compact = try DeveloperTool.json.convert(pretty.text, mode: .compact)
    precondition(compact.text == json && compact.json == nil)
    let b64 = DeveloperTool.base64
    let text = "  中文\n🚀 "
    let encoded = try b64.convert(text, mode: .encode)
    let decoded = try b64.convert(encoded.text + "\n", mode: .auto)
    let explicit = try b64.convert("SGVsbG8=", mode: .decode)
    let forced = try b64.convert("SGVsbG8=", mode: .encode)
    precondition(decoded.text == text && explicit.text == "Hello" && forced.text == "U0dWc2JHOD0=")
    for (tool, input, mode) in [(ts, "invalid", DeveloperTool.Mode.auto), (ts, "9223372036854775807s", .auto),
                                (.json, "{oops}", .pretty), (.json, "0\0junk", .compact),
                                (b64, "????", .decode), (b64, "/w==", .decode)] {
        do {
            _ = try tool.convert(input, mode: mode)
            preconditionFailure("Invalid input accepted for \(tool)")
        } catch is LumenError {}
    }

    // JWT decoding tests
    func b64url(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    let jwtHeader = #"{"alg":"HS256","typ":"JWT","kid":"k1"}"#
    let jwtPayload = #"{"sub":"user-42","iss":"lumen","aud":["web","mac"],"iat":1735689600,"nbf":1735689600,"exp":1735693200,"jti":"abc"}"#
    let jwtToken = "\(b64url(jwtHeader)).\(b64url(jwtPayload)).\(b64url("0123456789abcdef0123456789abcdef"))"

    precondition(DeveloperTool.detect(jwtToken)?.developerTool == .jwt)
    precondition(DeveloperTool.detect("Bearer \(jwtToken)")?.developerTool == .jwt)
    let jwtSearch = try Search.query("Bearer \(jwtToken)", scope: .all, limit: 1, ticket: 0)
    precondition(jwtSearch.first?.developerTool == .jwt)
    let jwtCmd = try Search.query("jwt \(jwtToken)", scope: .commands, limit: 5, ticket: 0)
    precondition(jwtCmd == [DeveloperTool.jwt.hit])

    let validAt = Date(timeIntervalSince1970: 1735691400) // 30m before exp
    let decodedValid = try DeveloperTool.jwt.convert("  Bearer \"\(jwtToken)\"  ", mode: .auto, now: validAt)
    let validJWT = decodedValid.jwt!
    precondition(validJWT.algorithm == "HS256" && validJWT.keyID == "k1" && validJWT.signatureBytes == 32)
    if case .valid(let msg) = validJWT.status { precondition(msg.contains("30 分钟")) } else { preconditionFailure("Expected valid JWT") }
    precondition(validJWT.claims.contains { $0.key == "sub" && $0.value == "user-42" })
    precondition(validJWT.claims.contains { $0.key == "aud" && $0.value == "web, mac" })

    let expiredAt = Date(timeIntervalSince1970: 1735696800) // 1h after exp
    let decodedExpired = try DeveloperTool.jwt.convert(jwtToken, mode: .auto, now: expiredAt)
    if case .expired(let msg) = decodedExpired.jwt!.status { precondition(msg.contains("1 小时")) } else { preconditionFailure("Expected expired JWT") }

    func decodeClaims(_ json: String) throws -> JWTDecoded {
        let token = "\(b64url(jwtHeader)).\(b64url(json)).\(b64url("signature"))"
        return try JWTDecoded.decode(token, now: validAt)
    }
    for value in [0, 1] {
        let epoch = try decodeClaims(#"{"exp":\#(value),"iat":0,"nbf":1}"#)
        guard case .expired = epoch.status else { preconditionFailure("Numeric exp ignored") }
        precondition(epoch.claims.map(\.key) == ["exp", "nbf", "iat"])
    }
    for value in ["true", "false", "null", #""0""#, "253402300800"] {
        let invalid = try decodeClaims(#"{"exp":\#(value)}"#)
        precondition(invalid.status == .invalidDate("exp") && invalid.claims.isEmpty)
    }
    let missing = try decodeClaims("{}")
    precondition(missing.status == .noExpiry)

    let earlyAt = Date(timeIntervalSince1970: 1735686000) // 1h before nbf
    let decodedEarly = try DeveloperTool.jwt.convert(jwtToken, mode: .auto, now: earlyAt)
    if case .notBefore = decodedEarly.jwt!.status {} else { preconditionFailure("Expected notBefore JWT") }

    let noneToken = "\(b64url(#"{"alg":"none","typ":"JWT"}"#)).\(b64url(#"{"sub":"anon"}"#))."
    let decodedNone = try DeveloperTool.jwt.convert(noneToken, mode: .auto, now: validAt)
    precondition(decodedNone.jwt?.status == .unsecured && decodedNone.jwt?.signatureBytes == 0)

    let jweToken = "\(b64url(#"{"alg":"RSA-OAEP","enc":"A256GCM"}"#)).\(b64url("k")).\(b64url("iv")).\(b64url("ct")).\(b64url("tag"))"
    precondition(DeveloperTool.detect(jweToken)?.developerTool == .jwt)
    let decodedJWE = try DeveloperTool.jwt.convert(jweToken, mode: .auto, now: validAt)
    precondition(decodedJWE.jwt?.isEncrypted == true && decodedJWE.jwt?.status == .encrypted && decodedJWE.jwt?.payloadJSON == nil)

    for badJWT in ["", "not.a.jwt", "a.b", "\(b64url("not-json")).\(b64url("{}")).sig", "\(b64url("{}")).\(b64url("{}")).bad!sig"] {
        do {
            _ = try DeveloperTool.jwt.convert(badJWT, mode: .auto)
            preconditionFailure("Bad JWT accepted: \(badJWT)")
        } catch is LumenError {}
    }

    // Cron expression parsing and trigger prediction tests
    precondition(DeveloperTool.detect("*/15 9-18 * * 1-5")?.developerTool == .cron)
    precondition(DeveloperTool.detect("@daily")?.developerTool == .cron)
    precondition(DeveloperTool.detect("0 30 9 * * MON-FRI")?.developerTool == .cron)
    for nonCron in ["1 2 3 4 5", "a b c d e", "foo bar baz qux quux", "10 20 30 40 50"] {
        precondition(DeveloperTool.detect(nonCron) == nil, nonCron)
    }
    for alias in ["cron", "crontab", "定时任务", "cron */5 * * * *"] {
        let hits = try Search.query(alias, scope: .commands, limit: 5, ticket: 0)
        precondition(hits == [DeveloperTool.cron.hit], alias)
    }

    // Anchor: 2025-01-01 08:00:00 Beijing Time (2025-01-01 00:00:00 UTC) -> Wednesday
    let anchor = Date(timeIntervalSince1970: 1735689600)
    let every15 = try DeveloperTool.cron.convert("*/15 9-18 * * 1-5", mode: .beijing, now: anchor).cron!
    precondition(!every15.hasSeconds && every15.fields.count == 5 && every15.nextRuns.count == 5)
    precondition(every15.nextRuns[0].formatted == "2025-01-01 09:00" && every15.nextRuns[1].formatted == "2025-01-01 09:15")
    precondition(every15.summary.contains("每周一至周五") && every15.summary.contains("每 15 分钟"))

    let utcDaily = try DeveloperTool.cron.convert("@daily", mode: .utc, now: anchor).cron!
    precondition(utcDaily.normalized == "0 0 * * *" && utcDaily.timezoneLabel == "UTC")
    precondition(utcDaily.nextRuns[0].formatted == "2025-01-02 00:00" && utcDaily.summary == "每天 00:00 执行")

    let sixField = try DeveloperTool.cron.convert("*/10 * * * * *", mode: .beijing, now: anchor).cron!
    precondition(sixField.hasSeconds && sixField.fields.count == 6)
    precondition(sixField.nextRuns[0].formatted == "2025-01-01 08:00:10" && sixField.nextRuns[1].formatted == "2025-01-01 08:00:20")

    // Named months, named weekdays, Sunday=7, and DOM-or-DOW Vixie semantics
    let named = try DeveloperTool.cron.convert("30 8 * JAN,DEC MON-FRI", mode: .beijing, now: anchor).cron!
    precondition(named.nextRuns[0].formatted == "2025-01-01 08:30")
    let sun7 = try DeveloperTool.cron.convert("0 9 * * 7", mode: .beijing, now: anchor).cron!
    precondition(sun7.nextRuns[0].formatted == "2025-01-05 09:00" && sun7.nextRuns[0].weekday == "周日")
    let sun7Range = try DeveloperTool.cron.convert("0 9 * * 7-7", mode: .beijing, now: anchor).cron!
    precondition(sun7Range.nextRuns.allSatisfy { $0.weekday == "周日" })
    let domOrDow = try DeveloperTool.cron.convert("0 9 15 * 1", mode: .beijing, now: anchor).cron!
    // Jan 6 2025 is Monday (DOW=1), Jan 13 is Monday, Jan 15 is Wednesday (DOM=15)
    precondition(domOrDow.nextRuns.prefix(3).map(\.formatted) == ["2025-01-06 09:00", "2025-01-13 09:00", "2025-01-15 09:00"])

    // Leap year jump (Feb 29) and impossible date (Feb 31)
    let leap = try DeveloperTool.cron.convert("0 0 29 2 *", mode: .beijing, now: anchor).cron!
    precondition(leap.nextRuns.prefix(2).map(\.formatted) == ["2028-02-29 00:00", "2032-02-29 00:00"])
    let impossible = try DeveloperTool.cron.convert("0 0 31 2 *", mode: .beijing, now: anchor).cron!
    precondition(impossible.nextRuns.isEmpty && impossible.warning != nil)

    // Overflow step expressions must be rejected safely (including via Search/detect)
    for overflowCron in ["* * */9223372036854775807 * *", "1/9223372036854775807 * * * *", "*/100 * * * *"] {
        precondition(DeveloperTool.detect(overflowCron) == nil, overflowCron)
    }
    for badCron in ["", "* * *", "* * * * * * *", "60 * * * *", "0 25 * * *", "0 0 0 * *", "0 0 * 13 *", "*/0 * * * *", "5-2 * * * *", "? * * * *", "* * */9223372036854775807 * *", "1/9223372036854775807 * * * *"] {
        do {
            _ = try DeveloperTool.cron.convert(badCron, mode: .beijing, now: anchor)
            preconditionFailure("Bad cron accepted: \(badCron)")
        } catch is LumenError {}
    }

    print("Developer commands, timestamps, JSON formatting and folding, Base64, JWT and Cron OK")
}
