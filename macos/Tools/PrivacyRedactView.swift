import SwiftUI

struct PrivacyRedactView: View {
    unowned let panel: SearchPanel
    @State var input: String
    @State private var mode: RedactionMode = .placeholder
    @State private var enabledCategories: Set<RedactionCategory> = Set(RedactionCategory.allCases)
    @State private var result = RedactionResult(output: "", counts: [:])
    @State private var resultID: String?
    @State private var copied = false
    @State private var statusMessage = ""
    @State private var initialized = false
    @FocusState private var focused: Bool

    private var computeID: String {
        let cats = enabledCategories.map(\.rawValue).sorted().joined(separator: ",")
        return "\(mode.rawValue)|\(cats)|\(input.utf8.count)|\(input.hashValue)"
    }

    var body: some View {
        let id = computeID
        let ready = !input.isEmpty && resultID == id
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                LumenBackButton(action: panel.back)
                Image(systemName: "eye.slash.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Color(red: 0.72, green: 0.34, blue: 0.22).gradient,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
                Text("剪贴板隐私脱敏").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("读取剪贴板") { loadFromClipboard() }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                LumenSegments(selection: mode, spacing: 2) { group in
                    ForEach(RedactionMode.allCases, id: \.self) { item in
                        Button { mode = item } label: {
                            Text(item.rawValue).font(.system(size: 12, weight: .medium))
                                .lumenSegment(selected: mode == item, in: group)
                        }.focusable(false)
                    }
                }
                .padding(2)
                .background(Color.primary.opacity(0.06), in: LumenStyle.control)
                .overlay(LumenStyle.control.strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.6).allowsHitTesting(false))
            }
            .buttonStyle(.plain)
            .lumenPageHeader()
            Divider()
            categoryBar
            Divider().opacity(0.45)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("原文").font(.system(size: 12, weight: .semibold)).foregroundStyle(LumenStyle.secondary)
                        Spacer()
                        if !input.isEmpty {
                            Button("清空") { input = ""; statusMessage = "" }
                                .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                        }
                    }
                    TextEditor(text: $input)
                        .focused($focused)
                        .scrollContentBackground(.hidden)
                        .font(.system(size: 13, design: .monospaced))
                        .overlay(alignment: .topLeading) {
                            if input.isEmpty {
                                Text("自动读取当前剪贴板文本，也可在此粘贴日志、配置或 curl 命令")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.tertiary)
                                    .padding(.leading, 5).padding(.top, 1)
                                    .allowsHitTesting(false)
                            }
                        }
                        .padding(8)
                        .lumenField(focused: focused)
                }
                .frame(maxWidth: .infinity)
                .padding(14)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("脱敏预览").font(.system(size: 12, weight: .semibold)).foregroundStyle(LumenStyle.secondary)
                        if ready && result.totalCount > 0 {
                            Text("已处理 \(result.totalCount) 处")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(LumenStyle.mint)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(LumenStyle.mint.opacity(0.14), in: Capsule())
                        } else if ready {
                            Text("未发现敏感项")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(LumenStyle.secondary)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                        Spacer()
                    }
                    ScrollView {
                        if input.isEmpty {
                            LumenEmptyState(
                                symbol: "checkmark.shield",
                                tint: LumenStyle.mint,
                                title: "本地隐私脱敏",
                                subtitle: "自动识别密钥、JWT、手机号、邮箱、身份证、银行卡与 IP/MAC，不会上传任何文本。"
                            )
                            .frame(maxWidth: .infinity, minHeight: 240)
                        } else if ready {
                            Text(verbatim: result.output)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(LumenStyle.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                        }
                    }
                    .background(Color.primary.opacity(0.04), in: LumenStyle.control)
                    .overlay(LumenStyle.control.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.7).allowsHitTesting(false))
                }
                .frame(maxWidth: .infinity)
                .padding(14)
                .background(Color.primary.opacity(0.02))
            }
            HStack {
                if copied {
                    Label("脱敏结果已复制到剪贴板", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(LumenStyle.mint)
                } else if !statusMessage.isEmpty {
                    Label(statusMessage, systemImage: "info.circle")
                        .foregroundStyle(LumenStyle.amber)
                } else {
                    Label("全程纯本机处理，原剪贴板内容不会上传", systemImage: "lock.shield")
                        .foregroundStyle(LumenStyle.secondary)
                }
                Spacer()
                Button(action: copyOutput) {
                    HStack(spacing: 5) {
                        Text(copied ? "已复制" : "复制脱敏结果")
                        Text("⌘").lumenKey()
                        Text("↵").lumenKey()
                    }
                }
                .buttonStyle(LumenButton(.primary))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!ready)
            }
            .lumenFooter()
        }
        .font(.system(size: 13))
        .modifier(PageMotion(depth: 1, panel: panel))
        .onAppear {
            if !initialized {
                initialized = true
                if input.isEmpty { loadFromClipboard(quiet: true) }
            }
        }
        .task(id: id) {
            copied = false
            resultID = nil
            result = RedactionResult(output: "", counts: [:])
            guard !input.isEmpty else { return }
            statusMessage = ""
            let snapshot = input
            do {
                if snapshot.utf8.count > 4096 {
                    try await Task.sleep(for: .milliseconds(80))
                }
                let computed = try await PrivacyRedactor.process(snapshot, categories: enabledCategories, mode: mode)
                guard !Task.isCancelled else { return }
                result = computed
                resultID = id
            } catch {
                if !Task.isCancelled { statusMessage = error.localizedDescription }
            }
        }
    }

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(RedactionCategory.allCases) { category in
                    let active = enabledCategories.contains(category)
                    let count = result.counts[category] ?? 0
                    Button {
                        if active { enabledCategories.remove(category) }
                        else { enabledCategories.insert(category) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: category.symbol)
                                .font(.system(size: 11, weight: .medium))
                            Text(category.title)
                                .font(.system(size: 12, weight: .medium))
                            if count > 0 {
                                Text("\(count)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(LumenStyle.mint.opacity(0.22), in: Capsule())
                                    .foregroundStyle(LumenStyle.mint)
                            }
                        }
                        .foregroundStyle(active ? LumenStyle.ink : LumenStyle.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(active ? LumenStyle.selection : Color.primary.opacity(0.05), in: LumenStyle.control)
                        .overlay(LumenStyle.control.strokeBorder(
                            active ? LumenStyle.accent.opacity(0.5) : Color.primary.opacity(0.1),
                            lineWidth: 0.7
                        ))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
        }
    }

    private func loadFromClipboard(quiet: Bool = false) {
        copied = false
        do {
            guard let text = try panel.launcher.clipboard.redactionInput(source: panel.previousApp) else {
                if !quiet { statusMessage = "当前剪贴板中没有文本内容" }
                return
            }
            input = text
            statusMessage = ""
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func copyOutput() {
        guard !input.isEmpty, resultID == computeID else { return }
        do {
            try panel.launcher.clipboard.copyRedacted(result.output)
            copied = true
        } catch {
            copied = false
            statusMessage = error.localizedDescription
        }
    }
}

extension PrivacyRedactView: PanelPage {
    var pageTitle: String { "剪贴板隐私脱敏" }
    var canRemember: Bool { false }

    func show(restoring: NSView?, opening: Bool) {
        panel.displayTool(self, restoring: restoring)
        panel.restoreInputFocus()
    }
}
