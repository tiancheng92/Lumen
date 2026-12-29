import Foundation

struct ModelSource: Identifiable, Equatable, Sendable {
    static let original = "model"
    var id: String
    var title: String
    var url: String
    var model: String
    var models: [String]
    var hasKey: Bool

    static func suggestedName(_ address: String) -> String {
        guard let url = URL(string: address), let host = url.host()?.lowercased() else { return "" }
        switch host {
        case "api.deepseek.com": return "deepseek"
        case "api.openai.com": return "openai"
        case "127.0.0.1", "localhost", "[::1]":
            switch url.port {
            case 10086: return "oMLX"
            case 11434: return "Ollama"
            case 1234: return "LM Studio"
            default: return host
            }
        default: return host
        }
    }

    var choices: [ModelChoice] {
        var seen = Set<String>()
        return ([model] + models).compactMap { name in
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            return ModelChoice(source: id, title: title, model: name)
        }
    }
}

struct ModelChoice: Hashable, Sendable {
    let source: String
    let title: String
    let model: String
    var displayName: String { title + "/" + model }
}

enum ModelUsage { case translation, assistant }
