import Foundation
import CoreGraphics

struct AssistantVerification: Sendable {
    let text: String
    let before: Int
    let after: Int
    var image: Data?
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

struct AssistantFrameDiff: Sendable {
    private let gray: [UInt8]
    var fingerprint: Int { gray.hashValue }

    init(_ image: CGImage) throws {
        var data = [UInt8](repeating: 0, count: 64 * 64)
        try data.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 64, height: 64, bitsPerComponent: 8,
                bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { throw LumenError("无法比较画面变化。") }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        gray = data
    }

    func mad(_ other: Self) -> Double {
        var total = 0
        for i in gray.indices { total += abs(Int(gray[i]) - Int(other.gray[i])) }
        return Double(total) / Double(gray.count)
    }
}
