import SwiftUI

protocol LookupPage: PanelPage {
    var command: Hit { get }
}

extension LookupPage {
    var pageTitle: String { command.title }

    func show(restoring: NSView?, opening: Bool) {
        panel.displayTool(self, restoring: restoring)
        panel.restoreInputFocus()
    }
}

struct LookupHeader<Actions: View>: View {
    unowned let panel: SearchPanel
    let command: Hit
    @Binding var input: String
    let prompt: String
    let label: String
    let refresh: String
    let loading: Bool
    let submit: () -> Void
    let clear: () -> Void
    @ViewBuilder let actions: () -> Actions
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            LumenBackButton(action: panel.back)
            Image(systemName: command.commandDetails?.icon ?? "network")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(command.commandColor.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityHidden(true)
            Text(command.title).font(.system(size: 17, weight: .semibold))
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LumenStyle.secondary)
                TextField(prompt, text: $input)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5, design: .monospaced))
                    .focused($focused)
                    .onSubmit(submit)
                    .accessibilityLabel(label)
                if !input.isEmpty {
                    let clearLabel = command == .ipLookup ? "清空并查本机出口 IP" : "清空输入"
                    Button {
                        clear()
                        focused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(LumenStyle.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(clearLabel)
                    .help(clearLabel)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .lumenField(focused: focused)
            .frame(maxWidth: .infinity)
            actions()
            Button(action: submit) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(LumenButton(.icon))
            .keyboardShortcut("r", modifiers: .command)
            .disabled(loading || (command != .ipLookup && input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            .accessibilityLabel(refresh)
            .help("\(refresh)  ⌘R")
        }
        .buttonStyle(.plain)
        .lumenPageHeader()
        .onAppear { focused = true }
    }
}

@MainActor func lookupFooter<Actions: View>(
    _ message: String, clipboard: LookupClipboard, summary: String?, title: String,
    @ViewBuilder actions: () -> Actions = { EmptyView() }
) -> some View {
    HStack {
        if !clipboard.copied.isEmpty {
            Label("已复制到剪贴板", systemImage: "checkmark.circle.fill")
                .foregroundStyle(LumenStyle.mint)
        } else {
            Text(message).foregroundStyle(LumenStyle.secondary)
        }
        Spacer()
        actions()
        Button {
            if let summary { clipboard.copy(summary) }
        } label: {
            HStack(spacing: 5) {
                Text(clipboard.copied == summary ? "已复制" : title)
                Text("⌘").lumenKey()
                Text("↵").lumenKey()
            }
        }
        .buttonStyle(LumenButton(.primary))
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(summary == nil)
    }
    .lumenFooter()
}

struct LookupResults<Output: Sendable, Content: View, Empty: View>: View {
    let flow: DomainLookup<Output>
    let progress: String
    let retry: () -> Void
    @ViewBuilder let content: (Output) -> Content
    @ViewBuilder let empty: () -> Empty

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if let result = flow.result {
                    if !flow.error.isEmpty {
                        LumenStatusBanner(message: flow.error, kind: .warning)
                    }
                    content(result)
                } else if flow.loading {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(progress)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(LumenStyle.secondary)
                        Spacer()
                    }
                    .padding(18)
                    .lumenCard()
                } else if !flow.error.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        LumenStatusBanner(message: flow.error, kind: .error)
                        HStack {
                            Spacer()
                            Button("重试", action: retry)
                                .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        }
                    }
                    .padding(16)
                    .lumenCard()
                } else {
                    empty()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LookupExamples: View {
    let symbol: String
    let tint: Color
    let title: String
    let subtitle: String
    let presets: [String]
    let select: (String) -> Void

    var body: some View {
        VStack(spacing: 16) {
            LumenEmptyState(symbol: symbol, tint: tint, title: title, subtitle: subtitle)
            HStack(spacing: 8) {
                Text("试试：")
                    .font(.system(size: 12))
                    .foregroundStyle(LumenStyle.secondary)
                ForEach(presets, id: \.self) { sample in
                    Button(sample) { select(sample) }
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }
}

struct LookupMetaCell: View {
    let icon: String
    let title: String
    let value: String
    var tint: Color = LumenStyle.ink

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: icon)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(LumenStyle.secondary)
            Text(verbatim: value)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(tint)
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LookupCopyButton: View {
    let clipboard: LookupClipboard
    let value: String
    let label: String

    var body: some View {
        let isCopied = clipboard.copied == value
        Button { clipboard.copy(value) } label: {
            Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isCopied ? LumenStyle.mint : LumenStyle.ink)
                .frame(width: 30, height: 30)
        }
        .buttonStyle(LumenButton(.icon))
        .accessibilityLabel(label)
        .help(isCopied ? "已复制" : label)
    }
}

struct LookupNameGrid: View {
    let clipboard: LookupClipboard
    let names: [String]
    let minimum: CGFloat

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(names, id: \.self) { name in
                let copied = clipboard.copied == name
                Button { clipboard.copy(name) } label: {
                    HStack(spacing: 5) {
                        Text(verbatim: name)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(LumenStyle.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        if copied {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(LumenStyle.mint)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4.5)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(copied ? LumenStyle.mint.opacity(0.5) : Color.primary.opacity(0.1), lineWidth: 0.6))
                }
                .buttonStyle(.plain)
                .help("点击复制 \(name)")
            }
        }
    }
}
