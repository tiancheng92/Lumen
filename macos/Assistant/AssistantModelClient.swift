import Foundation
import os

enum AssistantRole: String, Sendable { case system, user, assistant, tool }

enum AssistantContentPart: Equatable, Sendable {
    case text(String)
    case image(data: Data, mimeType: String)
}

struct AssistantToolCall: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let argumentsJSON: String
}

struct AssistantMessage: Equatable, Sendable {
    let role: AssistantRole
    var parts: [AssistantContentPart]
    var toolCalls: [AssistantToolCall] = []
    var toolCallID: String?
    var toolName: String?

    init(_ role: AssistantRole, _ text: String, calls: [AssistantToolCall] = [], replyTo: AssistantToolCall? = nil) {
        self.role = role
        parts = [.text(text)]
        toolCalls = calls
        toolCallID = replyTo?.id
        toolName = replyTo?.name
    }

    var hasImage: Bool { parts.contains { if case .image = $0 { return true }; return false } }

    mutating func releaseImage() {
        parts = [.text("[上一轮窗口截图已释放]")]
    }

    func json() throws -> [String: Any] {
        var object: [String: Any] = ["role": role.rawValue]
        if parts.count == 1, case .text(let text) = parts[0] {
            object["content"] = text
        } else {
            object["content"] = try parts.map { part -> [String: Any] in
                switch part {
                case .text(let text): return ["type": "text", "text": text]
                case .image(let data, let mime):
                    guard mime == "image/png" || mime == "image/jpeg" else { throw LumenError("不支持的图像格式。") }
                    return ["type": "image_url", "image_url": ["url": "data:\(mime);base64,\(data.base64EncodedString())"]]
                }
            }
        }
        if role == .tool {
            guard let toolCallID else { throw LumenError("工具返回缺少标识。") }
            object["tool_call_id"] = toolCallID
            object["name"] = toolName
        } else if role == .assistant, !toolCalls.isEmpty {
            object["tool_calls"] = toolCalls.map {
                ["type": "function", "id": $0.id, "function": ["name": $0.name, "arguments": $0.argumentsJSON]] as [String: Any]
            }
        }
        return object
    }
}

struct AssistantToolSchema: Sendable {
    let name: String
    let description: String
    let parametersJSON: Data
}

enum AssistantToolChoice: Equatable, Sendable { case none, auto, required, function(String) }
enum AssistantStreamEvent: Equatable, Sendable {
    case textDelta(String)
    case toolCallStarted(index: Int, id: String, name: String)
    case completed(AssistantCompletion)
}

struct AssistantCompletion: Equatable, Sendable {
    var text = ""
    var toolCalls: [AssistantToolCall] = []
    var finishReason: String?
    var promptTokens: Int?
    var completionTokens: Int?
}

struct AssistantSSEParser: Sendable {
    private struct Partial: Sendable {
        var id = "", name = "", arguments = ""
    }

    private struct Response: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                struct Call: Decodable {
                    struct Function: Decodable { let name, arguments: String? }
                    let index: Int?
                    let id, type: String?
                    let function: Function?
                }
                let content: String?
                let tool_calls: [Call]?
            }
            let delta, message: Message?
            let finish_reason: String?
        }
        struct Usage: Decodable { let prompt_tokens, completion_tokens: Int? }
        let choices: [Choice]
        let usage: Usage?
    }

    private var lineBuffer = Data()
    private var calls: [Int: Partial] = [:]
    private var output = AssistantCompletion()
    private(set) var done = false
    private static let invalid = LumenError("模型响应格式错误或工具参数不完整，已停止执行。")

    mutating func append(_ chunk: Data, emit: (AssistantStreamEvent) -> Void = { _ in }) throws {
        var start = chunk.startIndex
        while !done, let end = chunk[start...].firstIndex(of: 10) {
            lineBuffer.append(chunk[start..<end])
            try line(emit)
            lineBuffer.removeAll(keepingCapacity: true)
            start = chunk.index(after: end)
        }
        if !done { lineBuffer.append(chunk[start...]) }
    }

    private mutating func line(_ emit: (AssistantStreamEvent) -> Void) throws {
        guard lineBuffer.starts(with: "data:".utf8) else { return }
        var data = lineBuffer.dropFirst(5)
        if data.first == 32 { data = data.dropFirst() }
        if data.last == 13 { data = data.dropLast() }
        if data.elementsEqual("[DONE]".utf8) { done = true; return }
        if !data.isEmpty { try decode(data, emit: emit) }
    }

    private mutating func decode(_ data: Data, emit: (AssistantStreamEvent) -> Void) throws {
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { throw Self.invalid }
        if let usage = response.usage {
            output.promptTokens = usage.prompt_tokens
            output.completionTokens = usage.completion_tokens
        }
        guard let first = response.choices.first else { return }
        output.finishReason = first.finish_reason ?? output.finishReason
        guard let message = first.delta ?? first.message else { return }
        if let delta = message.content, !delta.isEmpty {
            output.text += delta
            emit(.textDelta(delta))
        }
        for (position, fragment) in (message.tool_calls ?? []).enumerated() {
            let index = fragment.index ?? position
            guard (0..<20).contains(index), fragment.type == nil || fragment.type == "function" else { throw Self.invalid }
            var partial = calls[index] ?? Partial()
            let starting = partial.name.isEmpty
            if let id = fragment.id, !id.isEmpty {
                guard partial.id.isEmpty || partial.id == id else { throw Self.invalid }
                partial.id = id
            }
            partial.name += fragment.function?.name ?? ""
            partial.arguments += fragment.function?.arguments ?? ""
            calls[index] = partial
            if starting && !partial.name.isEmpty {
                emit(.toolCallStarted(index: index, id: partial.id, name: partial.name))
            }
        }
    }

    mutating func finish(json: Data? = nil, emit: (AssistantStreamEvent) -> Void = { _ in }) throws -> AssistantCompletion {
        if let json { try decode(json, emit: emit) }
        else if !lineBuffer.isEmpty && !done { try line(emit) }
        guard json != nil || done || output.finishReason != nil,
              output.finishReason != "length", output.finishReason != "content_filter" else { throw Self.invalid }
        var ids = Set<String>()
        output.toolCalls = try calls.keys.sorted().map { index in
            let call = calls[index]!
            guard !call.id.isEmpty, call.id.utf8.count <= 256, ids.insert(call.id).inserted,
                  !call.name.isEmpty, call.name.utf8.count <= 64, call.arguments.utf8.count <= 32768,
                  (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) is [String: Any]
            else { throw Self.invalid }
            return AssistantToolCall(id: call.id, name: call.name, argumentsJSON: call.arguments)
        }
        guard !output.text.isEmpty || !output.toolCalls.isEmpty else { throw Self.invalid }
        emit(.completed(output))
        return output
    }
}

struct AssistantModelClient: Sendable {
    private static let network = ModelClient.session(timeout: 30)
    private let session: URLSession
    private let url: URL
    private let name: String
    private let key: String
    private let effort: AssistantReasoningEffort

    static func baseURL(_ address: String, allowRemote: Bool) throws -> URL {
        guard address.rangeOfCharacter(from: .controlCharacters) == nil,
              let parts = URLComponents(string: address.trimmingCharacters(in: .whitespaces), encodingInvalidCharacters: false),
              let host = parts.percentEncodedHost?.lowercased(), !host.isEmpty, !host.contains("%") else {
            throw LumenError("请填写有效的桌面助手服务地址。")
        }
        guard allowRemote || ["localhost", "127.0.0.1", "[::1]"].contains(host) else {
            throw LumenError("桌面助手默认仅允许连接本机模型服务。如需连接远程 HTTPS 服务，请在「设置 → 桌面助手」中明确开启。")
        }
        return try ModelClient.baseURL(address)
    }

    init(config: AssistantConfig, key: String, session: URLSession = network) throws {
        url = try Self.baseURL(config.modelURL, allowRemote: config.allowRemote)
        name = config.modelName.trimmingCharacters(in: .whitespaces)
        guard name.rangeOfCharacter(from: .controlCharacters) == nil else { throw LumenError("模型名称含有无效字符。") }
        self.key = try ModelClient.validatedKey(key)
        effort = config.reasoningEffort
        self.session = session
    }

    func models() async throws -> [String] {
        let request = ModelClient.authorizedRequest(url.appending(path: "models"), key: key)
        let (data, code) = try await ModelClient.send(request, session: session, limit: 64 * 1024)
        return try ModelClient.parseModels(data, status: code)
    }

    func request(_ messages: [AssistantMessage], mode: AssistantMode, tools: [AssistantToolSchema],
                 choice: AssistantToolChoice, extensions: Bool = true) throws -> URLRequest {
        guard !name.isEmpty else { throw LumenError("请先选择桌面助手模型。") }
        var request = ModelClient.authorizedRequest(url.appending(path: "chat/completions"), key: key)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "model": name, "stream": true, "reasoning_effort": effort.rawValue,
            "temperature": mode == .act ? 0.0 : 0.2, "max_tokens": mode == .act ? 512 : 1024,
            "messages": try messages.map { try $0.json() }
        ]
        if extensions {
            body["chat_template_kwargs"] = ["reasoning_effort": effort.rawValue]
            body["stream_options"] = ["include_usage": true]
        }
        if !tools.isEmpty {
            body["tools"] = try tools.map { tool -> [String: Any] in
                let parameters = try JSONSerialization.jsonObject(with: tool.parametersJSON)
                return ["type": "function", "function": ["name": tool.name, "description": tool.description, "parameters": parameters]]
            }
            switch choice {
            case .none: body["tool_choice"] = "none"
            case .auto: body["tool_choice"] = "auto"
            case .required: body["tool_choice"] = "required"
            case .function(let name): body["tool_choice"] = ["type": "function", "function": ["name": name]] as [String: Any]
            }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func complete(_ messages: [AssistantMessage], mode: AssistantMode, tools: [AssistantToolSchema],
                  choice: AssistantToolChoice, test: Bool = false,
                  emit: @escaping @Sendable (AssistantStreamEvent) -> Void = { _ in }) async throws -> AssistantCompletion {
        for extensions in [true, false] {
            try Task.checkCancellation()
            let request = try request(messages, mode: mode, tools: tools, choice: choice, extensions: extensions)
            var parser = AssistantSSEParser()
            let limit = test ? 64 * 1024 : 2 * 1024 * 1024
            let (body, http) = try await ModelClient.sendResponse(request, session: session, limit: limit) { chunk, response in
                guard response.statusCode == 200, response.mimeType != "application/json" else { return false }
                try parser.append(chunk, emit: emit)
                return parser.done
            }
            if extensions, http.statusCode == 400, let message = String(data: body, encoding: .utf8)?.lowercased(),
               message.contains("chat_template_kwargs") || message.contains("stream_options"),
               ["unsupported", "not supported", "unknown", "unrecognized", "extra inputs", "not permitted"].contains(where: message.contains) {
                LumenLog.assistant.info("retry_without_extensions status=400")
                continue
            }
            try ModelClient.checkStatus(http.statusCode)
            return try parser.finish(json: http.mimeType == "application/json" ? body : nil, emit: emit)
        }
        throw LumenError("模型服务不支持当前请求。")
    }
}
