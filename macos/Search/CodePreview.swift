import SwiftUI

extension CodeHighlight {
    static let byteLimit = 256 * 1024

    enum Ink: Int, Sendable {
        case comment, string, key, number, keyword, type, function

        private static let darkColors = [0x99A7B6, 0xABDF9F, 0x86C9FF, 0xFFBE83, 0xF7A0D4, 0x7DE0CF, 0xCAB9FF].map(color)
        private static let lightColors = [0x626E79, 0x19652D, 0x0054A6, 0xA24409, 0x9E2267, 0x006A69, 0x6740AB].map(color)

        private static func color(_ rgb: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }

        func color(dark: Bool) -> NSColor {
            (dark ? Self.darkColors : Self.lightColors)[rawValue]
        }
    }

    struct Token: Sendable {
        let range: NSRange
        let ink: Ink
    }

    private struct Lexer {
        let expression: NSRegularExpression
        let inks: [Ink]

        init(_ rules: [(Ink, String)]) {
            inks = rules.map(\.0)
            // A single pass keeps comment delimiters inside strings and quotes inside comments inert.
            expression = try! NSRegularExpression(pattern: rules.map { "(\($0.1))" }.joined(separator: "|"),
                                                   options: .anchorsMatchLines)
            precondition(expression.numberOfCaptureGroups == inks.count)
        }
    }

    private static let lexers: [String: Lexer] = {
        let quote = #""(?:[^"\\\r\n]++|\\.)*+""#
        let strings = quote + #"|'(?:[^'\\\r\n]++|\\.)*+'|\x60(?:[^\x60\\]++|\\.)*+\x60"#
        let comment = #"//[^\r\n]*|/\*(?s:.*?)(?:\*/|\z)"#
        let number = #"-?\b(?:0[xX][\da-fA-F_]+|0[bB][01_]+|\d[\d_]*(?:\.\d+)?(?:[eE][+-]?\d+)?)"#
        let keyword = #"\b(?:as|async|await|break|case|catch|class|const|continue|crate|def|default|defer|do|else|enum|except|export|extension|extern|false|False|final|finally|fn|for|from|func|function|go|guard|if|impl|import|in|interface|is|let|match|mod|mut|new|nil|None|null|of|package|private|protected|protocol|pub|public|ref|return|self|Self|static|struct|super|switch|this|throw|throws|trait|true|True|try|type|typeof|undefined|unsafe|use|var|void|while|with|yield)\b"#
        let sql = #"(?i:\b(?:add|all|alter|and|as|asc|begin|between|by|case|column|commit|create|database|delete|desc|distinct|drop|else|end|exists|false|from|group|having|in|index|inner|insert|into|is|join|key|left|like|limit|not|null|offset|on|or|order|outer|primary|right|rollback|select|set|table|then|true|union|unique|update|values|when|where|with)\b)"#
        let keys = #"(?<![\w.-])[a-zA-Z_][\w.-]*+(?=\h*[:=])"#
        let call = #"\b[A-Za-z_]\w*+(?=!\(|\h*\()"#
        let variable = #"\$(?:\{[^}\n]*\}|[\w@#?]+)"#
        let source: [(Ink, String)] = [(.string, strings), (.number, number), (.keyword, keyword),
                                      (.function, call), (.type, #"\b[A-Z]\w*|@\w+|#\w+"#), (.key, variable)]
        let script = Lexer([(.comment, "#[^\r\n]*")] + source)
        let config = Lexer([(.comment, #"[#;][^\r\n]*"#), (.key, keys), (.string, strings), (.number, number),
                            (.keyword, #"\b(?:true|false|yes|no|null|on|off)\b"#), (.type, #"^\h*\[.+?\]"#)])
        let tags = Lexer([(.comment, #"<!--(?s:.*?)(?:-->|\z)"#), (.keyword, #"</?[\w:!-]+"#),
                          (.key, keys), (.string, strings), (.number, number)])
        let shell = Lexer([(.comment, "#[^\r\n]*"), (.string, strings), (.key, variable), (.number, number),
                           (.keyword, #"\b(?:if|then|else|elif|fi|for|in|do|done|while|case|esac|export|local|function|return|exit)\b"#),
                           (.function, #"^\h*[\w./-]+"#)])
        return [
            "source": Lexer([(.comment, comment)] + source),
            "JSON": Lexer([(.comment, comment), (.key, quote + #"(?=\s*:)"#), (.string, quote),
                           (.number, number), (.keyword, #"\b(?:true|false|null)\b"#)]),
            "Python": script, "Ruby": script, "YAML": config, "TOML": config, "INI": config, "HCL": config,
            "HTML": tags, "XML": tags, "Shell": shell, "PowerShell": shell, "Dockerfile": shell,
            "SQL": Lexer([(.comment, #"--[^\r\n]*|/\*(?s:.*?)(?:\*/|\z)"#), (.string, strings),
                          (.keyword, sql), (.function, call), (.number, number)]),
            "Lua": Lexer([(.comment, "--[^\r\n]*"), (.keyword, #"\b(?:then|end|local|and|or|not)\b"#)] + source),
            "CSS": Lexer([(.comment, comment), (.string, strings), (.key, keys), (.number, #"#[\da-fA-F]+\b|"# + number),
                          (.type, #"(?<![\w-])[.#]?[\w-]++(?=\h*\{)"#), (.function, call)]),
            "Markdown": Lexer([(.keyword, #"^#{1,6}\h+.*"#), (.string, #"\x60[^\x60\n]+\x60"#),
                               (.key, #"\[[^\[\]\n]+\]\([^\)\n]+\)"#), (.type, #"\*\*[^*\n]+\*\*"#)])
        ]
    }()

    static func tokens(_ text: String, language: String) -> [Token] {
        guard text.utf8.count <= byteLimit else { return [] }
        let lexer = lexers[language] ?? lexers["source"]!
        var result = [Token]()
        lexer.expression.enumerateMatches(in: text, range: NSRange(location: 0, length: text.utf16.count)) { match, _, stop in
            guard let match, !Task.isCancelled else { stop.pointee = true; return }
            for (index, ink) in lexer.inks.enumerated() where match.range(at: index + 1).location != NSNotFound {
                result.append(Token(range: match.range, ink: ink))
                break
            }
        }
        return result
    }
}

struct CodeFragment: View {
    let text: String
    let language: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text(styled)
    }

    private var styled: AttributedString {
        var output = AttributedString(text)
        for token in CodeHighlight.tokens(text, language: language) {
            if let range = Range<AttributedString.Index>(token.range, in: output) {
                output[range].foregroundColor = Color(nsColor: token.ink.color(dark: scheme == .dark))
            }
        }
        return output
    }
}

struct CodePreview: View {
    let text: String
    let language: String
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 9) {
            Label(language, systemImage: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: compact ? 11 : 12, weight: .semibold)).foregroundStyle(LumenStyle.accent)
            if compact {
                CodeFragment(text: text, language: language)
                    .font(.system(size: 11, design: .monospaced)).lineLimit(5).lineSpacing(1)
            } else {
                ScrollableCode(text: text, language: language)
            }
        }
        .padding(compact ? 12 : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct ScrollableCode: NSViewRepresentable {
    let text: String
    let language: String
    var wrap = false
    @Environment(\.colorScheme) private var scheme

    func makeCoordinator() -> CodePainter { CodePainter() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = !wrap
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        if !wrap {
            view.isHorizontallyResizable = true
            view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            view.textContainer?.widthTracksTextView = false
            view.textContainer?.containerSize = view.maxSize
        }
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.setAccessibilityLabel("代码预览")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        if !view.string.utf8.elementsEqual(text.utf8) {
            view.string = text
            view.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
        context.coordinator.update(view, language: language, dark: scheme == .dark)
    }
}

@MainActor final class CodePainter {
    private var last: (String, String, Bool)?
    private var task: Task<Void, Never>?

    func update(_ view: NSTextView, language: String, dark: Bool) {
        let source = view.string
        if let last, last.1 == language, last.2 == dark, last.0.utf8.elementsEqual(source.utf8) { return }
        last = (source, language, dark)
        task?.cancel()
        let full = NSRange(location: 0, length: source.utf16.count)
        view.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        guard !source.isEmpty, source.utf8.count <= CodeHighlight.byteLimit else { return }
        let scan = Task.detached(priority: .userInitiated) { CodeHighlight.tokens(source, language: language) }
        task = Task { [weak view] in
            let tokens = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard !Task.isCancelled, let view, !view.hasMarkedText(), view.string.utf8.elementsEqual(source.utf8),
                  let layout = view.layoutManager else { return }
            for token in tokens {
                layout.addTemporaryAttribute(.foregroundColor, value: token.ink.color(dark: dark), forCharacterRange: token.range)
            }
        }
    }

    deinit { task?.cancel() }
}
