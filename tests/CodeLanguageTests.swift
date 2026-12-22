import Foundation

func testCodeLanguage() {
    for (filename, language) in [
        ("/tmp/Example.SWIFT", "Swift"), ("Cargo.lock", "TOML"), ("main.rs", "Rust"),
        ("App.tsx", "TypeScript"), ("one.js", "JavaScript"), ("view.vue", "HTML"),
        ("config.yml", "YAML"), ("compose.yaml", "YAML"), ("theme.scss", "CSS"),
        ("Dockerfile.dev", "Dockerfile"), (".zshrc", "Shell"), ("profile.ps1", "PowerShell"),
        ("example.cpp", "C++"), ("Main.kt", "Kotlin"), ("main.tf", "HCL")
    ] {
        precondition(CodeHighlight.language(for: "// empty", filename: filename) == language, filename)
    }
    let examples = [
        ("Swift", "import SwiftUI\nstruct AppView: View { var body: some View { Text(\"Hello\") } }"),
        ("Swift", "  private func hello(name: String) -> String { name }"),
        ("Swift", "let value = 42\nprint(value)"),
        ("Rust", "// test\npub async fn read() -> Result<(), Error> { Ok(()) }"),
        ("Go", "package main\nimport \"fmt\"\nfunc main() { fmt.Println(\"hi\") }"),
        ("Go", "func add(a int, b int) int { return a + b }"),
        ("Python", "#!/usr/bin/env python3\nprint(42)"), ("Python", "def f(x):\n    return x + 1"),
        ("JavaScript", "const value = (x) => x + 1;"), ("JavaScript", "console.log('hello')"),
        ("JavaScript", "import { parse } from './example';"),
        ("TypeScript", "export function greet(name: string) { return name; }"),
        ("TypeScript", "const add = (a: number, b: number) => a + b"),
        ("TypeScript", "interface User { id: number }"),
        ("Shell", "#!/bin/bash\necho hello"), ("Shell", "kubectl get pods -A"),
        ("JSON", "\u{feff}  {\"ok\": true}"), ("JSON", "[1, 2, 3]"),
        ("JSON", "{\"data\":\"" + String(repeating: "x", count: 20_000) + "\"}"),
        ("SQL", "select user_id, name from users where id = 42;"),
        ("HTML", "<!DOCTYPE html>\n<html></html>"), ("HTML", "<div class=\"test\">Hello</div>"),
        ("CSS", ".card:hover {\n  background: #fff;\n}"),
        ("YAML", "apiVersion: v1\nkind: Service"), ("YAML", "services:\n  app:\n    image: demo"),
        ("TOML", "[package]\nname = \"demo\""), ("INI", "[config]\nkey=value"),
        ("C", "#include <stdio.h>\nint main(void) { return 0; }"),
        ("C++", "#include <iostream>\nint main() {}"),
        ("Java", "public class Hello { }"), ("Dockerfile", "FROM alpine:latest\nRUN echo hello"),
        ("HCL", "resource \"example\" \"name\" {}")
    ]
    for (language, text) in examples {
        precondition(CodeHighlight.language(for: text, filename: "snippet.txt") == language, language)
    }
    let incomplete = #"[{"message":"unfinished"#
    precondition(CodeHighlight.language(for: incomplete) == nil)
    precondition(CodeHighlight.language(for: incomplete, truncated: true) == "JSON")
    precondition(CodeHighlight.language(for: "[1, 2, 3,", truncated: true) == "JSON")
    for text in [
        "", " ", "普通剪贴板文字", "今天 15:00 开会", "let me know when you arrive",
        "https://example.invalid/a.swift?query=select", "10.0.0.1:8080", "2026-12-22 10:15:00 INFO ready",
        "[ERROR] 408: failed\n[DEBUG] retry", "ERROR: file not found", "Note: call tomorrow",
        "INFO: ready\nERROR: failed", "Host: example.invalid\nAccept: application/json",
        "select a book from the shelf", "git is amazing", "x:" + String(repeating: " ", count: 4000) + "y",
        "import" + String(repeating: " ", count: 256) + "from",
        "The error is in fn main() at line 5", "# heading", "my-key = value", "1234567890",
        "a\u{0}b\nfn main() {}", String(repeating: "x", count: 4096) + "\nimport Foundation"
    ] {
        precondition(CodeHighlight.language(for: text) == nil, "ordinary text recognized as code")
    }
    print("Code language filenames, syntax, plain text and bounded sampling OK")
}
