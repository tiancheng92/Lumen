import AppKit

@MainActor func testCodeHighlight() async throws {
    let json = #"{"语言":"🚀 // Swift","ok":true,"value":-0.25e2}"#
    let tokens = CodeHighlight.tokens(json, language: "JSON")
    precondition(tokens.map(\.ink) == [.key, .string, .key, .keyword, .key, .number])
    precondition((json as NSString).substring(with: tokens[1].range) == #""🚀 // Swift""#)
    let swift = "let number = load(42) // true"
    precondition(CodeHighlight.tokens(swift, language: "Swift").map(\.ink) == [.keyword, .function, .number, .comment])
    precondition(CodeHighlight.tokens("SELECT 'where' -- 123", language: "SQL").map(\.ink) == [.keyword, .string, .comment])
    precondition(CodeHighlight.tokens("print('# 一') # two", language: "Python").map(\.ink) == [.function, .string, .comment])
    let view = NSTextView(frame: .zero)
    let painter = CodePainter()
    view.string = String(repeating: swift + "\n", count: 2000)
    painter.update(view, language: "Swift", dark: false)
    view.string = json
    view.setSelectedRange(NSRange(location: 1, length: 4))
    for dark in [true, false] {
        painter.update(view, language: "JSON", dark: dark)
        func color(_ token: CodeHighlight.Token) -> NSColor? {
            view.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: token.range.location,
                                                   effectiveRange: nil) as? NSColor
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while color(tokens[0]) == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(tokens.allSatisfy { color($0) == $0.ink.color(dark: dark) })
        precondition(color(tokens[1]) != color(tokens[0]))
        precondition(view.string == json && view.selectedRange() == NSRange(location: 1, length: 4))
    }
    print("Code highlighting, Unicode, escaping, light and dark colors, selection and stale results OK")
}
