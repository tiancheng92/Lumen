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
    print("Developer commands, timestamps, JSON formatting and folding, Base64 roundtrips OK")
}
