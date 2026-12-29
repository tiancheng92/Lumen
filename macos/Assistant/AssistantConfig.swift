import Foundation

enum AssistantMode: String, CaseIterable, Sendable {
    case act, guide, ask

    var title: String {
        switch self {
        case .act: "执行"
        case .guide: "指导"
        case .ask: "询问"
        }
    }
}

enum AssistantReasoningEffort: String, CaseIterable, Sendable {
    case auto, none, low

    func resolvedEffort(mode: AssistantMode, recovering: Bool) -> Self {
        guard self == .auto else { return self }
        return mode == .ask || (mode == .act && recovering) ? .low : .none
    }
}
enum AssistantConfirmPolicy: String, Sendable { case balanced, strict }

struct AssistantConfig: Equatable, Sendable {
    var enabled = false
    var interruptShortcut: Shortcut?
    static let defaultInterruptTitle = "双按 Esc"
    var modelURL = "http://127.0.0.1:10086/v1"
    var modelName = ""
    var sourceName = ""
    var displayName: String { sourceName.isEmpty ? modelName : sourceName + "/" + modelName }
    var reasoningEffort = AssistantReasoningEffort.auto
    var voiceEnabled = true
    var speechLocale = "zh_CN"
    var microphoneUID = ""
    var confirmPolicy = AssistantConfirmPolicy.balanced
    var maxSteps = 8
    var customVocab: [String] = []

    static func parseVocab(_ raw: String) throws -> [String] {
        guard raw.utf8.count <= 4096, !raw.contains("\0") else { throw LumenError("词表最多 4096 字节，不能包含空字符。") }
        var seen = Set<String>()
        let words = raw.split { $0.isNewline || $0 == "," || $0 == "，" }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        guard words.count <= 128, words.allSatisfy({ $0.count <= 64 && $0.rangeOfCharacter(from: .controlCharacters) == nil })
        else { throw LumenError("词表最多 128 条，每条最多 64 个字符，不能包含控制字符。") }
        return words
    }

    func validate() throws {
        guard (1...20).contains(maxSteps), ["zh_CN", "zh_TW", "en_US"].contains(speechLocale) else {
            throw LumenError("请检查助手的步数限制和语音语言。")
        }
        guard microphoneUID.utf8.count <= 1024, microphoneUID.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw LumenError("麦克风标识无效，请重新选择输入设备。")
        }
        _ = try Self.parseVocab(customVocab.joined(separator: "\n"))
        _ = try ModelClient.baseURL(modelURL)
    }
}
