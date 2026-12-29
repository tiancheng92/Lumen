import Foundation

struct AssistantVerification: Sendable {
    let text: String
    let before: Int
    let after: Int
    var changed: Bool { before != after }
}

struct AssistantVerifier: Sendable {
    private struct Step: Equatable, Sendable {
        let tool: String
        let arguments: Data
        let state: Int
    }
    private var recent = [Step]()
    private var unchanged = 0

    mutating func record(_ call: AssistantToolCall, result: AssistantVerification) throws {
        let object = try JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))
        let args = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
        let step = Step(tool: call.name, arguments: args, state: result.after)
        unchanged = result.changed ? 0 : unchanged + 1
        guard recent.last != step, unchanged < 2 else {
            throw LumenError("连续操作后界面没有变化，已停止。请核对目标窗口或手动完成这一步。")
        }
        recent.append(step)
        if recent.count > 3 { recent.removeFirst() }
    }
}
