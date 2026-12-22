import Foundation

enum CodeHighlight {
    private static let extensions: [String: String] = {
        let groups = [
            "Swift": "swift", "Rust": "rs", "Go": "go", "Python": "py pyi pyw",
            "JavaScript": "js jsx mjs cjs", "TypeScript": "ts tsx mts cts",
            "Shell": "sh bash zsh fish ksh command", "PowerShell": "ps1 psm1 psd1",
            "JSON": "json jsonc jsonl ndjson geojson", "SQL": "sql psql mysql",
            "HTML": "html htm vue svelte", "CSS": "css scss sass less",
            "YAML": "yaml yml", "TOML": "toml", "INI": "ini cfg properties",
            "C": "c h", "C++": "cpp cc cxx hpp hh hxx", "C#": "cs csx", "Objective-C": "m mm",
            "Java": "java", "Kotlin": "kt kts", "Ruby": "rb rake", "PHP": "php phtml", "Lua": "lua",
            "XML": "xml xsd xsl svg plist", "Markdown": "md mdx markdown",
            "Dockerfile": "dockerfile", "HCL": "hcl tf tfvars"
        ]
        var result: [String: String] = [:]
        for (language, suffixes) in groups {
            for suffix in suffixes.split(separator: " ") { result[String(suffix)] = language }
        }
        return result
    }()

    private static func language(filename: String) -> String? {
        let name = (filename as NSString).lastPathComponent.lowercased()
        switch name {
        case "dockerfile", "containerfile": return "Dockerfile"
        case ".bashrc", ".bash_profile", ".zshrc", ".zprofile", ".profile", ".env": return "Shell"
        case "gemfile", "rakefile", "podfile": return "Ruby"
        case "cargo.lock": return "TOML"
        case ".gitconfig": return "INI"
        default:
            if name.hasPrefix("dockerfile.") { return "Dockerfile" }
            if name.hasPrefix(".env.") { return "Shell" }
            return extensions[(name as NSString).pathExtension]
        }
    }

    // Match line starts so prose, URLs and timestamped logs can mention syntax without becoming code.
    // More specific signatures precede shared constructs (e.g. Go/Swift func and TypeScript/JS const).
    private static let rules: [(String, NSRegularExpression)] = {
        let patterns = [
            ("Python", #"#![^\n]*\bpython[0-9.]*\b"#),
            ("JavaScript", #"#![^\n]*\b(?:node|nodejs|bun)\b"#),
            ("Ruby", #"#![^\n]*\bruby\b"#),
            ("Shell", #"#![^\n]*\b(?:bash|sh|zsh|ksh|fish)\b"#),
            ("PHP", #"<\?php\b"#),
            ("XML", #"<\?xml\b|<svg\b"#),
            ("HTML", #"(?i:<!doctype\s+html\b|</?(?:html|head|body|div|span|p|a|img|h[1-6]|button|section|form|script|style|table|ul|li|input|main|template)(?=[\s/>]))"#),
            ("HCL", #"(?:resource|data|provider|variable|module)\s+"[^"\n]+"(?:\s+"[^"\n]+")?\s*\{"#),
            ("Rust", #"(?:pub(?:\(crate\))?\s+)?(?:(?:async|unsafe)\s+)?fn\s+\w+[<(]|use\s+\w+::|let\s+mut\s+\w+|#\[(?:derive|cfg|test)\b|(?:println|eprintln)!\("#),
            ("Go", #"package\s+(?:main\b|\w+\s+(?:import|func|type)\b)|func\s+(?:main\(\)|\(\w+\s+\*?\w+\)|\w+\(\w+\s+\*?\w+[,)]|\w+\(\)\s+\w+\s*\{)|fmt\.Print\w*\(|\w+\s*:="#),
            ("Swift", #"(?:let|var)\s+\w+\s*=[^\n]*\n[ \t]*print\("#),
            ("Swift", #"import\s+(?:SwiftUI|Foundation|AppKit|UIKit|Combine|Darwin|SwiftData|Swift|CoreData)\b|(?:(?:public|private|static|mutating|override|internal|fileprivate)\s+)*func\s+\w+[<(]|(?:struct|class)\s+\w+\s*:\s*(?:View|App|ObservableObject)\b|(?:guard|if)\s+let\s+\w+\s*=|(?:let|var)\s+\w+\s*:\s*(?:String|Bool|Int|Double)\b"#),
            ("Python", #"(?:async\s+)?def\s+\w+\s*\(|from\s+[\w.]+\s+import\s+|import\s+(?:os|sys|re|math|json|pathlib|requests|numpy|pandas|asyncio|typing|datetime|subprocess)\b|if\s+__name__\s*==|class\s+\w+(?:\([^)]*\))?\s*:|print\("#),
            ("Objective-C", #"#import\s+[<"]|@(?:interface|implementation)\s+\w+"#),
            ("C++", #"#include\s*<(?:iostream|vector|memory|string|algorithm|map)>|(?:using\s+namespace\s+|std::)\w+"#),
            ("C", #"#include\s*[<"]|int\s+main\s*\("#),
            ("C#", #"using\s+System[.;]|Console\.Write(?:Line)?\("#),
            ("Java", #"(?:public\s+)?(?:final\s+)?class\s+\w+\s*\{|public\s+static\s+void\s+main\b|import\s+java\.|System\.out\.print"#),
            ("Kotlin", #"fun\s+\w+\s*\(|(?:val|var)\s+\w+\s*=\s*(?:listOf|mapOf)\("#),
            ("TypeScript", #"(?:export\s+)?(?:interface\s+\w+\s*(?:extends\b|\{)|type\s+\w+\s*=|(?:let|var|const)\s+\w+\s*:\s*\w+|(?:(?:async\s+)?function\s+\w+|const\s+\w+\s*=\s*)\(\s*\w+\s*:\s*\w+)"#),
            ("JavaScript", #"(?:export\s+(?:default\s+)?)?(?:(?:async\s+)?function\s*+[\w$]*\s*\(|(?:const|let|var)\s+[\w$]+\s*=)|import\s++[^;\n]*\S\s+from\s+['"]|(?:console\.\w+|document\.querySelector)\("#),
            ("SQL", #"(?i:select\s++(?:(?:distinct\s+)?[\w."$*]+(?:\([^\n)]*\))?(?:\s*,[^\n;]*\S)?\s+from\s+[\w."$]+|\d+\s*;?$)|(?:insert\s+into|delete\s+from|(?:create|drop|alter)\s+(?:table|index|database|view))\s+\S+|update\s+\S+\s+set\s+\w+\s*=|with\s+\w+\s+as\s*\()"#),
            ("Dockerfile", #"FROM\s+\S+(?:\s+AS\s+\S+)?\s*$"#),
            ("Shell", #"(?:\$\s+)?(?:sudo\s+)?(?:export\s+\w+=|set\s+-[a-z]+|(?:curl|ls|grep|chmod|tail|ps|bash|sh)\s+-|git\s+(?:status|add|commit|push|pull|diff|log|checkout|clone|switch|rebase|merge)\b|(?:docker|kubectl|brew|yarn|cargo)\s+[\w-]+|echo\s+\S|(?:cd|cat|source)\s+[./~$]|if\s+\[)"#),
            ("Ruby", #"require(?:_relative)?\s+['"]|def\s+\w+\s*$|puts\s+['"]"#),
            ("Lua", #"local\s+(?:function\s+\w+\(|\w+\s*=)"#),
            ("CSS", #"@media\s+|[.#]?[a-zA-Z][\w. #,:>-]*+\s*\{\s*[\w-]+\s*:"#),
            ("TOML", #"\[{1,2}[\w.-]+\]{1,2}\s+[\w.-]+\s*=\s*(?:["'\[\d]|true\b|false\b)"#),
            ("INI", #"\[[\w.-]+\]\s+[\w.-]+\s*="#),
            ("YAML", #"(?!(?:info|error|warn|debug|trace|fatal):)(?:-\s+)?[a-z_][\w.-]*:(?:[ \t]++[^\r\n]*+)?\r?\n[ \t]*(?:-\s+|[a-zA-Z_][\w.-]*:(?=\s|$))"#)
        ]
        return patterns.map { language, pattern in
            (language, try! NSRegularExpression(pattern: #"^[ \t]*+(?:\#(pattern))"#, options: .anchorsMatchLines))
        }
    }()

    static func language(for text: String, filename: String? = nil, truncated: Bool = false) -> String? {
        if let filename, let language = language(filename: filename) { return language }
        let limit = 4096
        let bytes = text.utf8.prefix(limit + 1)
        guard !bytes.contains(0) else { return nil }
        let sample = String(decoding: bytes.prefix(limit), as: UTF8.self)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        guard !sample.isEmpty else { return nil }
        if sample.first == "{" || sample.first == "[" {
            if !truncated && bytes.count <= limit {
                if (try? JSONSerialization.jsonObject(with: Data(sample.utf8))) != nil { return "JSON" }
            } else if sample.range(of: #"^(?:(?:\[\s*)?\{\s*"[^"\n]+"\s*:|\[\s*(?:"[^"\n]*"|true|false|null|-?\d+(?:\.\d+)?)\s*,)"#,
                                   options: .regularExpression) != nil { return "JSON" }
        }
        let range = NSRange(location: 0, length: sample.utf16.count)
        return rules.first { $0.1.firstMatch(in: sample, range: range) != nil }?.0
    }
}
