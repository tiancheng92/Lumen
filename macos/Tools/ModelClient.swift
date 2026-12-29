import Foundation

struct ModelClient: Sendable {
    enum ListSource: Sendable { case user, publicCatalog, standard }
    enum Purpose { case translation, connectionTest }

    let endpoint: URL
    private let name: String
    private let key: String

    init(url: String, name: String, key: String) throws {
        endpoint = try Self.baseURL(url).appending(path: "chat/completions")
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !self.name.isEmpty, self.name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw LumenError("请填写有效的模型名称。")
        }
        self.key = try Self.validatedKey(key)
    }

    static func baseURL(_ url: String) throws -> URL {
        try parseBaseURL(url).endpoint
    }

    static func isLoopback(_ urlString: String) -> Bool {
        (try? parseBaseURL(urlString).local) == true
    }

    private static func parseBaseURL(_ url: String) throws -> (endpoint: URL, local: Bool) {
        let address = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.rangeOfCharacter(from: .controlCharacters) == nil,
              var parts = URLComponents(string: address, encodingInvalidCharacters: false),
              let host = parts.percentEncodedHost?.lowercased(), !host.isEmpty, !host.contains("%"),
              let scheme = parts.scheme?.lowercased(),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443) else {
            throw LumenError("请填写有效的 API 地址，地址中不能包含账号、密码、查询参数或片段。")
        }
        let local = ["localhost", "127.0.0.1", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && local) else {
            throw LumenError("请使用 HTTPS 地址。仅本机回环地址可使用 HTTP。")
        }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        let chat = "/chat/completions"
        if path.hasSuffix(chat) { path.removeLast(chat.count) }
        parts.percentEncodedPath = path
        guard let endpoint = parts.url else { throw LumenError("无效的 API 地址。") }
        return (endpoint, local)
    }

    static func validatedKey(_ key: String) throws -> String {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw LumenError("API 密钥中不能包含空格、换行或非 ASCII 字符。")
        }
        return key
    }

    static func authorizedRequest(_ endpoint: URL, key: String) -> URLRequest {
        var request = URLRequest(url: endpoint)
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return request
    }

    static func modelRequests(url: String, key: String) throws -> [(request: URLRequest, source: ListSource)] {
        let (base, local) = try parseBaseURL(url)
        let key = try validatedKey(key)
        let path = base.path(percentEncoded: true)
        let official = ["api.openai.com", "api.deepseek.com"].contains(base.host()?.lowercased() ?? "")
        let standard = base.appending(path: "models")
        var routes: [(URL, ListSource)] = []
        if !official && !local && (path.isEmpty || path == "/v1" || path.hasSuffix("/api/v1")) {
            let catalog = path.hasSuffix("/api/v1")
                ? standard : base.deletingLastPathComponent().appending(path: "api/v1/models")
            routes = [(catalog.appending(path: "user"), .user), (catalog, .publicCatalog)]
        }
        if routes.last?.0 != standard { routes.append((standard, .standard)) }
        return routes.map { (authorizedRequest($0.0, key: key), $0.1) }
    }

    func request(instruction: String, text: String, purpose: Purpose) throws -> URLRequest {
        var request = Self.authorizedRequest(endpoint, key: key)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "model": name,
            "stream": false,
            "messages": [
                ["role": "system", "content": instruction],
                ["role": "user", "content": text]
            ]
        ]
        if purpose == .translation {
            let host = endpoint.host()?.lowercased()
            let model = name.lowercased().split(separator: "/").last ?? ""
            if host == "openrouter.ai" {
                body["reasoning"] = ["effort": "none"]
            } else if host == "api.deepseek.com" || model == "deepseek-flash" || model.hasPrefix("deepseek-v4") {
                body["thinking"] = ["type": "disabled"]
            } else if model.wholeMatch(of: /gpt-5\.(1|2|4(-mini|-nano)?|5)(-\d{4}-\d{2}-\d{2})?/) != nil {
                body["reasoning_effort"] = "none"
            }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func checkStatus(_ status: Int) throws {
        switch status {
        case 200...299: break
        case 300...399: throw LumenError("已阻止重定向，请填写模型服务的最终 API 地址。")
        case 401, 403: throw LumenError("模型服务拒绝授权，请检查 API 密钥和模型权限。")
        case 404: throw LumenError("找不到接口或模型，请检查 API 地址和模型名称。")
        case 429: throw LumenError("请求过于频繁或额度不足，请稍后再试。")
        default: throw LumenError("模型服务返回错误（HTTP \(status)）。")
        }
    }

    static func parseModels(_ data: Data, status: Int) throws -> [String] {
        try checkStatus(status)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["data"] as? [Any] else {
            throw LumenError("无法识别模型列表，请检查服务是否兼容 Models 接口。")
        }
        var models = Set<String>()
        for case let row as [String: Any] in rows {
            guard let id = (row["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty, id.rangeOfCharacter(from: .controlCharacters) == nil else { continue }
            models.insert(id)
        }
        guard rows.isEmpty || !models.isEmpty else { throw LumenError("模型列表缺少有效的模型 ID。") }
        return models.sorted()
    }

    static func parse(_ data: Data, status: Int) throws -> String {
        try checkStatus(status)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]], let first = choices.first,
              let message = first["message"] as? [String: Any], let result = message["content"] as? String,
              !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LumenError("未收到有效文本，请检查服务是否兼容 Chat Completions。")
        }
        if first["finish_reason"] as? String == "length" { throw LumenError("模型输出被截断，请缩短输入后重试。") }
        return result
    }

    struct ResponseTooLarge: LocalizedError {
        let limit: Int
        var errorDescription: String? {
            let size = limit < 1024 * 1024 ? "\(limit / 1024) KiB" : "\(limit / 1024 / 1024) MiB"
            return "模型服务的响应超过 \(size)，已停止接收。请缩短输入或检查服务配置。"
        }
    }

    // Each task has one receiver. Only the session's serial delegate queue mutates the byte count.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let limit: Int
        let result = AsyncThrowingStream<(Data, HTTPURLResponse), Error>.makeStream()
        private var received = 0

        init(limit: Int) { self.limit = limit }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            if response.expectedContentLength > limit {
                result.continuation.finish(throwing: ResponseTooLarge(limit: limit))
                completionHandler(.cancel)
            } else {
                completionHandler(.allow)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            guard chunk.count <= limit - received else {
                result.continuation.finish(throwing: ResponseTooLarge(limit: limit))
                dataTask.cancel()
                return
            }
            received += chunk.count
            if let http = dataTask.response as? HTTPURLResponse {
                result.continuation.yield((chunk, http))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error { return result.continuation.finish(throwing: error) }
            guard let http = task.response as? HTTPURLResponse else {
                return result.continuation.finish(throwing: LumenError("模型服务响应无效。"))
            }
            if received == 0 { result.continuation.yield((Data(), http)) }
            result.continuation.finish()
        }
    }

    func complete(instruction: String, text: String, purpose: Purpose) async throws -> String {
        let request = try request(instruction: instruction, text: text, purpose: purpose)
        let limit = purpose == .connectionTest ? 64 * 1024 : 4 * 1024 * 1024
        let (data, status) = try await Self.send(request, session: Self.completions, limit: limit)
        return try Self.parse(data, status: status)
    }

    static func listModels(url: String, key: String) async throws -> (ids: [String], source: ListSource) {
        var failure: Error = LumenError("无法获取模型列表。")
        for (request, source) in try modelRequests(url: url, key: key) {
            do {
                let (data, status) = try await send(request, session: catalog, limit: 8 * 1024 * 1024)
                let ids = try parseModels(data, status: status)
                try Task.checkCancellation()
                return (ids, source)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ResponseTooLarge {
                throw error
            } catch {
                failure = error
            }
        }
        throw failure
    }

    private static let completions = session(timeout: 60)
    private static let catalog = session(timeout: 10)

    static func session(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        return URLSession(configuration: config)
    }

    static func send(_ request: URLRequest, session: URLSession, limit: Int) async throws -> (Data, Int) {
        let (data, response) = try await sendResponse(request, session: session, limit: limit)
        return (data, response.statusCode)
    }

    static func sendResponse(_ request: URLRequest, session: URLSession, limit: Int,
                             onChunk: ((Data, HTTPURLResponse) throws -> Bool)? = nil) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let receiver = Receiver(limit: limit)
        let task = session.dataTask(with: request)
        task.delegate = receiver
        task.resume()
        defer { task.cancel() }
        do {
            return try await withTaskCancellationHandler {
                var body = Data()
                var response: HTTPURLResponse?
                for try await (chunk, http) in receiver.result.stream {
                    try Task.checkCancellation()
                    response = http
                    body.append(chunk)
                    if try onChunk?(chunk, http) == true { break }
                }
                try Task.checkCancellation()
                guard let response else { throw LumenError("模型服务响应无效。") }
                return (body, response)
            } onCancel: { task.cancel() }
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            if error is ResponseTooLarge || error is LumenError { throw error }
            if (error as? URLError)?.code == .timedOut { throw LumenError("模型请求超时，请稍后重试。") }
            throw LumenError("无法连接模型服务，请检查网络和 API 地址。")
        }
    }
}
