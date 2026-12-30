import Foundation

struct ModelSource: Identifiable, Equatable, Sendable {
    static let original = "model"
    let id: String
    let title: String
    let url: String
    let hasKey: Bool

    static func suggestedName(_ address: String) -> String {
        guard let url = URL(string: address), let host = url.host()?.lowercased() else { return "" }
        switch host {
        case "api.deepseek.com": return "deepseek"
        case "api.openai.com": return "openai"
        case _ where ModelClient.isLoopback(address):
            switch url.port {
            case 10086: return "oMLX"
            case 11434: return "Ollama"
            case 1234: return "LM Studio"
            default: return host
            }
        default: return host
        }
    }
}

struct ModelChoice: Equatable, Sendable {
    let source: ModelSource
    let model: String
    var displayName: String { source.title + "/" + model }
}
