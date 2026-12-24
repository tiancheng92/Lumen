import SwiftUI

struct DeveloperView: View {
    unowned let panel: SearchPanel
    let tool: DeveloperTool
    @State var input: String
    @State private var mode = DeveloperTool.Mode.auto
    @State private var result: DeveloperTool.Output?
    @State private var error = ""
    @State private var copied = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: panel.back) {
                    Image(systemName: "chevron.left").font(.system(size: 16, weight: .medium))
                        .frame(width: 26, height: 34)
                }.accessibilityLabel("返回").help("返回  Esc")
                Image(systemName: tool.icon).foregroundStyle(.tint)
                Text(tool.hit.title).font(.system(size: 18, weight: .medium))
                Spacer()
                if tool == .timestamp {
                    Button("当前时间") {
                        input = "now"
                        result = try? tool.convert("now", mode: .auto)
                        copied = ""
                        focused = true
                    }.buttonStyle(LumenButton(.secondary))
                } else {
                    LumenSegments(selection: selection, spacing: 10) { modes in
                        ForEach(options, id: \.self) { option in
                            Button { mode = option } label: {
                                Text(option.rawValue).lumenSegment(selected: option == selection, in: modes)
                            }.focusable(false)
                        }
                    }
                }
            }
            .buttonStyle(.plain).padding(.horizontal, 16).frame(height: 58).background(WindowDragArea())
            Divider()
            if tool == .timestamp { timestamps } else { editor }
            HStack {
                if !error.isEmpty {
                    Text(error).foregroundStyle(.orange).lineLimit(2).help(error)
                } else {
                    Label(result?.title ?? tool.help, systemImage: result == nil ? "info.circle" : "checkmark.circle")
                        .foregroundStyle(LumenStyle.secondary)
                }
                Spacer()
                Button {
                    if let result { copy(result.text) }
                } label: {
                    HStack(spacing: 5) {
                        Text(!copied.isEmpty && copied == result?.text ? "已复制" : "复制结果")
                        Text("⌘").lumenKey()
                        Text("↵").lumenKey()
                    }
                }
                .buttonStyle(LumenButton(.primary)).keyboardShortcut(.return, modifiers: .command)
                .disabled(result == nil)
            }.lumenFooter()
        }
        .font(.system(size: 13))
        .modifier(PageMotion(depth: 1, panel: panel))
        .onAppear { focused = tool == .timestamp }
        .task(id: [input, mode.rawValue]) {
            result = nil
            copied = ""
            error = ""
            guard !input.isEmpty || tool == .timestamp else { return }
            do {
                if input.utf8.count > 4096 { try await Task.sleep(for: .milliseconds(100)) }
                let output = try await Task.detached(priority: .userInitiated) { [input, tool, selection] in
                    try tool.convert(input, mode: selection)
                }.value
                if !Task.isCancelled { result = output }
            } catch let failure {
                if !Task.isCancelled { error = failure.localizedDescription }
            }
        }
    }

    private var options: [DeveloperTool.Mode] {
        tool == .json ? [.pretty, .compact] : [.auto, .encode, .decode]
    }

    private var selection: DeveloperTool.Mode { tool == .json && mode == .auto ? .pretty : mode }

    private var timestamps: some View {
        VStack(spacing: 12) {
            TextField("输入秒、毫秒、now 或北京时间，如 2025-01-01 08:00:00", text: $input)
                .textFieldStyle(.plain).focused($focused)
                .font(.system(size: 16, design: .monospaced)).padding(14).lumenCard()
                .accessibilityLabel("时间戳或北京时间")
            ForEach(result?.times ?? [], id: \.label) { row in
                HStack(spacing: 14) {
                    Text(row.label).foregroundStyle(LumenStyle.secondary).frame(width: 104, alignment: .leading)
                    Text(verbatim: row.value).font(.system(size: 16, design: .monospaced)).textSelection(.enabled)
                    Spacer()
                    Button { copy(row.value) } label: {
                        Image(systemName: copied == row.value ? "checkmark" : "doc.on.doc")
                            .frame(width: 26, height: 28)
                    }.buttonStyle(.plain).accessibilityLabel("复制" + row.label).help("复制" + row.label)
                }.padding(.horizontal, 14).frame(height: 48).lumenCard()
            }
            Spacer(minLength: 0)
        }.padding(22)
    }

    private var editor: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("输入").foregroundStyle(LumenStyle.secondary)
                    Spacer()
                    Button("清空") { input = "" }.buttonStyle(.plain).disabled(input.isEmpty)
                }.padding(.horizontal, 5)
                PlainTextInput(text: $input, json: tool == .json)
                    .overlay(alignment: .topLeading) {
                        if input.isEmpty {
                            Text(tool == .json ? "输入或粘贴 JSON" : "输入或粘贴文本、Base64")
                                .foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false)
                        }
                    }
            }.frame(maxWidth: .infinity).padding(16)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text("结果").foregroundStyle(LumenStyle.secondary)
                Group {
                    if let lines = result?.json {
                        ScrollView { JSONPreview(lines: lines) }
                    } else if let result, let language = result.language {
                        ScrollableCode(text: result.text, language: language, wrap: true)
                    } else {
                        ScrollView {
                            if let result {
                                Text(verbatim: result.text).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Text(error.isEmpty ? "输入后自动转换" : "请检查输入")
                                    .foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }.font(.system(size: 14, design: .monospaced))
            }.frame(maxWidth: .infinity).padding(16).background(Color.primary.opacity(0.025))
        }
    }

    private func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        let success = board.setString(text, forType: .string)
        copied = success ? text : ""
        error = success ? "" : "复制失败，请重试"
    }
}

private struct PlainTextInput: NSViewRepresentable {
    @Binding var text: String
    let json: Bool
    @Environment(\.colorScheme) private var scheme

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let text: Binding<String>
        let painter = CodePainter()
        init(_ text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            text.wrappedValue = editor.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let editor = scroll.documentView as! NSTextView
        scroll.drawsBackground = false
        editor.drawsBackground = false
        editor.isRichText = false
        editor.allowsUndo = true
        editor.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.setAccessibilityLabel("输入")
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView, !editor.hasMarkedText() else { return }
        if !editor.string.utf8.elementsEqual(text.utf8) {
            editor.string = text
            editor.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        }
        if json { context.coordinator.painter.update(editor, language: "JSON", dark: scheme == .dark) }
    }
}

private struct JSONPreview: View {
    let lines: JSONLines
    @State private var folded = Set<Int>()

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 3) {
            ForEach(lines.visible(folded), id: \.self) { index in
                let line = lines.text[index]
                let hidden = folded.contains(index)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if let end = lines.end[index] {
                        Button {
                            if hidden { folded.remove(index) } else { folded.insert(index) }
                        } label: {
                            Image(systemName: hidden ? "chevron.right" : "chevron.down")
                                .font(.system(size: 10, weight: .medium)).frame(width: 14)
                        }
                        .buttonStyle(.plain).accessibilityLabel(hidden ? "展开" : "折叠")
                        CodeFragment(text: String(line) + (hidden ? " … " + lines.text[end].trimmingCharacters(in: .whitespaces) : ""), language: "JSON")
                            .textSelection(.enabled)
                    } else {
                        CodeFragment(text: String(line), language: "JSON").textSelection(.enabled).padding(.leading, 18)
                    }
                }
            }
        }
    }
}

extension DeveloperView: PanelPage {
    var pageTitle: String { tool.hit.title }

    func show(restoring: NSView?, opening: Bool) {
        panel.displayTool(self, restoring: restoring)
        panel.restoreInputFocus()
    }
}
