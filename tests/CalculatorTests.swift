import AppKit
import Carbon.HIToolbox

@MainActor func testCalculator(_ store: Store) async throws {
    try store.set("file_roots", "")
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let launcher = try Launcher(store: store, board: board)
    let panel = SearchPanel(launcher)
    let calculator = launcher.calculator
    func copyResult() -> String? {
        let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: UInt16(kVK_Return))!
        precondition(panel.performKeyEquivalent(with: enter))
        return board.string(forType: .string)
    }
    launcher.editField("1+2*3")
    precondition(launcher.hits.first == .calculation && launcher.selected == 0)
    precondition(calculator.result?.source == "1 + 2 × 3" && calculator.result?.output == "7")
    launcher.open()
    precondition(!calculator.copied && board.string(forType: .string) == nil)
    precondition(copyResult() == "7" && calculator.copied)
    launcher.editField("1/0")
    precondition(calculator.result?.error != nil && copyResult() == "7" && !calculator.copied)
    launcher.editField("100GB to Bytes")
    precondition(calculator.result?.output == "100,000,000,000" && calculator.result?.to == "Bytes")
    precondition(copyResult() == "100000000000")
    launcher.editField("200usd to jpy")
    precondition(calculator.result?.output == nil && copyResult() == "100000000000" && !calculator.copied)
    await calculator.lookup?.value
    precondition(calculator.result?.from == "USD" && calculator.result?.to == "JPY")
    precondition(calculator.result?.rateTime?.contains("2025-01-02") == true)
    precondition(calculator.result?.rateTime?.contains("文件更新") == true && copyResult() == "24000.00")
    launcher.editField("1 USD to EUR")
    let old = calculator.lookup
    launcher.editField("0.1+0.2")
    await old?.value
    precondition(copyResult() == "0.3")
    for input in ["1+2+", "2+3.txt", "Ghostty", "123", "1kg to km", ""] {
        launcher.editField(input)
        precondition(calculator.result == nil && !launcher.hits.contains(.calculation))
    }
    for scope in [Scope.apps, .files] {
        launcher.scope = scope
        launcher.editField("1+2*3")
        precondition(calculator.result == nil)
    }
    print("Calculator, unit and currency results, keyboard copy, search isolation and stale quotes OK")
}
