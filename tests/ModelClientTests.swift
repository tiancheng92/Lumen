import Foundation
import SQLite3

@MainActor
func testInlineTranslation(_ launcher: Launcher) {
    for command in ["tr", "翻译", "FY", "fanyi", "Translate"] {
        launcher.editField(command + " ")
        precondition(launcher.inlineCommand?.hit == .translate && launcher.inlineCommand?.input == "" && launcher.text.isEmpty)
        launcher.editField("tr look up a word")
        precondition(launcher.inlineCommand?.input == "tr look up a word" && launcher.text.isEmpty)
        launcher.cancelInline()
        precondition(launcher.text == command && launcher.inlineCommand == nil)
    }
    launcher.editField("fy　こんにちは 世界")
    precondition(launcher.inlineCommand?.input == "こんにちは 世界")
    launcher.cancelInline()
    launcher.editField("translate.xlsx 工作表")
    precondition(launcher.inlineCommand == nil && launcher.text == "translate.xlsx 工作表")
    launcher.scope = .files
    launcher.editField("tr notes")
    precondition(launcher.inlineCommand == nil && launcher.text == "tr notes")
    print("Inline translation aliases, input isolation, cancellation and file scope OK")
}

func testTranslation() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try testModelSources(directory.appendingPathComponent("sources"))
    let store = try Store(directory: directory)
    let initial = try store.get("translation_languages")
    precondition(initial == "zh:en")
    for invalid in ["", "en", "zh:", ":en", "zh:zh", "zh:en:ja", "invalid:en"] {
        precondition(TranslationLanguages(rawValue: invalid) == nil)
    }
    try store.set("translation_languages", "")
    let migrated = try Store(directory: directory).get("translation_languages")
    precondition(migrated == initial)
    let pair = TranslationLanguages(rawValue: initial)!
    for (text, expected, target) in [
        ("今天天气很好，我们一起去公园吧。", "zh", "en"),
        ("這是一段繁體中文的測試文字。", "zh", "en"),
        ("It is a beautiful day for a walk in the park.", "en", "zh"),
        ("今日はとてもいい天気ですね。", "ja", "zh"),
        ("", "", "zh")
    ] {
        let direction = pair.direction(text)
        precondition(direction.detected == expected && direction.target == target)
    }
    try store.set("translation_languages", "ja:fr")
    let saved = try Store(directory: directory).get("translation_languages")
    precondition(saved == "ja:fr")
    let other = TranslationLanguages(rawValue: saved)!
    precondition(other.direction("Hello", source: "ja").target == "fr")
    precondition(other.direction("Hello", source: "en").target == "ja")
    precondition(pair.direction("你好", target: "fr").target == "fr")
    precondition(pair.direction("你好", source: "en", target: "ja").target == "ja")
    let manual = TranslationLanguages.instruction(source: "ja", target: "fr")
    precondition(manual.contains("日语") && manual.contains("法语"))
    let automatic = TranslationLanguages.instruction(source: "", target: pair.direction("你好").target)
    precondition(automatic.contains("自动识别") && automatic.contains("英语"))
    print("Translation language selection, detection, overrides and SQLite persistence OK")
}

private func testModelSources(_ directory: URL) throws {
    let endpoint = "https://api.deepseek.com"
    let localURL = "http://127.0.0.1:10086/v1"
    let fixture = try Store(directory: directory)
    try fixture.saveSource(id: nil, title: "deepseek", url: endpoint, key: "old")
    expectEqual(try fixture.selectedTranslationModel(), nil)
    let originalCipher = try fixture.get("model_key")

    // Reopen a pre-source database, including its encrypted credential.
    var db: OpaquePointer?
    precondition(sqlite3_open(directory.appendingPathComponent("Lumen.sqlite3").path, &db) == SQLITE_OK)
    let previous = """
        DELETE FROM settings WHERE key IN ('model_source_name', 'model_source_ids', 'translation_model_source', 'translation_model_name');
        INSERT INTO settings VALUES('model_name','deepseek-flash');
        """
    precondition(sqlite3_exec(db, previous, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    let store = try Store(directory: directory)
    expectEqual(try store.get("model_key"), originalCipher)
    expectEqual(try store.selectedTranslationModel()?.displayName, "deepseek/deepseek-flash")
    let id = try store.saveSource(id: nil, title: "oMLX", url: localURL, key: "new")
    let sources = try store.modelSources()
    expectEqual(sources.map(\.title), ["deepseek", "oMLX"])
    let local = sources[1]
    for invalid in ["DeepSeek", "", "a/b", "a\0b", String(repeating: "a", count: 65)] {
        do { try store.saveSource(id: nil, title: invalid, url: endpoint, key: ""); preconditionFailure() }
        catch is LumenError {}
    }
    for invalid in ["", " ", "model\0extra", "model\nextra"] {
        do { try store.selectTranslationModel(ModelChoice(source: local, model: invalid)); preconditionFailure() }
        catch is LumenError {}
    }
    expectEqual(try store.selectedTranslationModel()?.source, sources[0])
    try store.selectTranslationModel(ModelChoice(source: local, model: " team/qwen "))
    let reopened = try Store(directory: directory)
    expectEqual(try reopened.selectedTranslationModel()?.displayName, "oMLX/team/qwen")
    let request = try reopened.translationModel().client.request(instruction: "test", text: "text", purpose: .translation)
    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
    expectEqual(body["model"] as? String, "team/qwen")
    expectEqual(request.url?.absoluteString, localURL + "/chat/completions")
    expectEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer new")

    try store.saveSource(id: ModelSource.original, title: "云端", url: endpoint, key: "rotated")
    expectEqual(try store.selectedTranslationModel()?.source, local)
    try store.saveSource(id: id, title: "oMLX", url: "https://changed.invalid", key: "")
    expectEqual(try store.selectedTranslationModel(), nil)
    do { try store.selectTranslationModel(ModelChoice(source: local, model: "stale")); preconditionFailure() }
    catch is LumenError {}
    try store.selectTranslationModel(ModelChoice(source: store.modelSources()[0], model: "deepseek-flash"))
    try store.removeSource(id: ModelSource.original)
    expectEqual(try store.modelSources().map(\.id), [id])
    try store.removeSource(id: id)
    try store.saveSource(id: nil, title: "Local", url: localURL, key: "")
    let afterDeletion = try Store(directory: directory)
    expectEqual(try afterDeletion.selectedTranslationModel(), nil)
    expectEqual(try afterDeletion.modelKey(), "")
}

private final class ModelResponseStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let headers = url.path == "/declared" ? ["Content-Length": "65537"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.path == "/silent" { return }
        let block = Data(repeating: 65, count: 32768)
        client?.urlProtocol(self, didLoad: block)
        client?.urlProtocol(self, didLoad: block)
        if url.path == "/overflow" { client?.urlProtocol(self, didLoad: Data([66])) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

func testModelClient() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ModelResponseStub.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    @Sendable func read(_ path: String) async throws -> Data {
        let request = URLRequest(url: URL(string: "https://stub.invalid/\(path)")!)
        return try await ModelClient.send(request, session: session, limit: 65536).0
    }
    expectEqual(try await read("exact").count, 65536)
    for path in ["declared", "overflow"] {
        do { _ = try await read(path); preconditionFailure("Oversized model response accepted") }
        catch let error as ModelClient.ResponseTooLarge { expectEqual(error.limit, 65536) }
    }
    let silent = Task { try await read("silent") }
    try await Task.sleep(for: .milliseconds(20))
    silent.cancel()
    do { _ = try await silent.value; preconditionFailure("Cancelled model request completed") }
    catch is CancellationError {}

    let token = UUID().uuidString
    func client(_ url: String, key: String = "", name: String = "example-chat") throws -> ModelClient {
        try ModelClient(url: url, name: name, key: key)
    }
    func mustFail(_ body: () throws -> Void) throws {
        do { try body() }
        catch let error as LumenError {
            precondition(!error.localizedDescription.contains(token))
            return
        }
        preconditionFailure("Unexpected model client success")
    }

    for base in ["https://api.deepseek.com", "https://api.openai.com/v1", "http://localhost:11434/v1",
                 "http://127.0.0.1:8080", "http://[::1]:8080/v1", "https://example.org/a%20b/v1"] {
        let expected = base + "/chat/completions"
        for value in [base, base + "/", expected, expected + "/"] {
            let instance = try client(value)
            precondition(instance.endpoint.absoluteString == expected)
            let request = try instance.request(instruction: "测试", text: "输入", purpose: .connectionTest)
            precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
        }
    }
    for value in ["", "https://", "file:///etc/hosts", "http://127.0.0.1.example.org", "http://10.0.0.1",
                  "http://localhost@example.org", "https://\(token)@example.org", "https://example.org?key=\(token)",
                  "https://example.org#\(token)", "http://localhost:0", "http://localhost:65536",
                  "https://%6cocalhost", "http://localhost\n"] {
        try mustFail { _ = try client(value) }
        try mustFail { _ = try ModelClient.modelRequests(url: value, key: token) }
    }
    try mustFail { _ = try client("https://example.org", name: " ") }
    try mustFail { _ = try client("https://example.org", key: token + "\r\nInvalid: header") }
    try mustFail { _ = try ModelClient.modelRequests(url: "https://example.org", key: token + "\nInvalid: header") }

    let catalog = "/api/v1/models"
    let cases: [(String, [String], [ModelClient.ListSource])] = [
        ("https://api.deepseek.com", ["/models"], [.standard]),
        ("https://api.openai.com/v1", ["/v1/models"], [.standard]),
        ("https://example.org/a%20b/v1", ["/a%20b/v1/models"], [.standard]),
        ("http://localhost:11434", ["/models"], [.standard]),
        ("http://127.0.0.1:8888/v1", ["/v1/models"], [.standard]),
        ("https://example.org/api/v1", [catalog + "/user", catalog], [.user, .publicCatalog]),
        ("https://example.org/org/api/v1", ["/org" + catalog + "/user", "/org" + catalog], [.user, .publicCatalog])
    ]
    for (base, paths, sources) in cases {
        for address in [base, base + "/", base + "/chat/completions/"] {
            for secret in [token, ""] {
                let list = try ModelClient.modelRequests(url: address, key: secret)
                precondition(list.map { $0.request.url!.path(percentEncoded: true) } == paths)
                precondition(list.map(\.source) == sources)
                for (request, _) in list {
                    precondition(request.url?.host() == URL(string: base)?.host())
                    precondition(request.httpMethod == "GET" && request.httpBody == nil)
                    let auth = request.value(forHTTPHeaderField: "Authorization")
                    precondition(auth == (secret.isEmpty ? nil : "Bearer \(token)"))
                }
            }
        }
    }
    let models = Data(#"{"data":[{"id":"z-model"},{"id":" a/b "},{"id":"z-model"},{"id":1},{"id":""},{"id":"bad\nname"},null]}"#.utf8)
    let ids = try ModelClient.parseModels(models, status: 200)
    precondition(ids == ["a/b", "z-model"])
    let empty = try ModelClient.parseModels(Data(#"{"data":[]}"#.utf8), status: 200)
    precondition(empty.isEmpty)
    for body in ["", "{\"error\":\"\(token)\"}", #"{"data":null}"#, #"{"data":[{"name":"x"}]}"#] {
        try mustFail { _ = try ModelClient.parseModels(Data(body.utf8), status: 200) }
    }

    let instance = try client("https://offline.invalid/v1", key: token)
    let text = "  第一行\n\"第二行\"  "
    let request = try instance.request(instruction: "请翻译", text: text, purpose: .translation)
    precondition(request.httpMethod == "POST")
    precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
    precondition(body["model"] as? String == "example-chat" && body["stream"] as? Bool == false)
    precondition(body.count == 3)
    for (url, name, field) in [
        ("https://api.deepseek.com", "deepseek-flash", "thinking"),
        ("https://api.deepseek.com/v1", "deepseek-v4-pro", "thinking"),
        ("https://proxy.invalid/api/v1", "deepseek/deepseek-v4-flash", "thinking"),
        ("https://openrouter.ai/api/v1", "deepseek/deepseek-v4-pro", "reasoning"),
        ("https://api.openai.com/v1", "gpt-5.5", "reasoning_effort"),
        ("https://proxy.invalid/v1", "openai/gpt-5.4-mini-2026-03-17", "reasoning_effort"),
        ("https://api.openai.com/v1", "gpt-5.2-pro", ""),
        ("https://api.openai.com/v1", "gpt-6.3-astra", "")
    ] {
        let model = try client(url, name: name)
        for purpose in [ModelClient.Purpose.translation, .connectionTest] {
            let request = try model.request(instruction: "test", text: text, purpose: purpose)
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            guard purpose == .translation, !field.isEmpty else { precondition(body.count == 3); continue }
            precondition(body.count == 4)
            switch field {
            case "thinking": precondition(body[field] as? [String: String] == ["type": "disabled"])
            case "reasoning": precondition(body[field] as? [String: String] == ["effort": "none"])
            default: precondition(body[field] as? String == "none")
            }
        }
    }
    precondition(body["messages"] as? [[String: String]] == [
        ["role": "system", "content": "请翻译"], ["role": "user", "content": text]
    ])
    let data = Data(#"{"choices":[{"message":{"content":"  结果  "},"finish_reason":"stop"}]}"#.utf8)
    let answer = try ModelClient.parse(data, status: 200)
    precondition(answer == "  结果  ")
    for status in [301, 307, 400, 401, 403, 404, 429, 500] {
        try mustFail { _ = try ModelClient.parse(data, status: status) }
        try mustFail { _ = try ModelClient.parseModels(models, status: status) }
    }
    for body in ["invalid", "{\"error\":\"\(token)\"}", #"{"choices":[]}"#,
                 #"{"choices":[{"message":{"content":" "}}]}"#,
                 #"{"choices":[{"message":{"content":"partial"},"finish_reason":"length"}]}"#] {
        try mustFail { _ = try ModelClient.parse(Data(body.utf8), status: 200) }
    }
}
