import SwiftUI

struct PasswordAccountSettings: View {
    let launcher: Launcher
    let open: Bool
    @State private var accountDraft = ""
    @State private var accountError: String?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let saved = launcher.passwordAccounts.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 14) {
            Text("在 1Password 的「设置 → 开发者」中开启「与 1Password SDK 集成」，再填写要搜索的账户。")
                .font(.system(size: 12.5))
                .foregroundStyle(LumenStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            settingsCaption("1Password 账户", "多个账户用逗号或换行分隔。请勿输入密码或令牌。")
            HStack(spacing: 10) {
                TextField("账户名或 UUID", text: $accountDraft, axis: .vertical)
                    .lineLimit(1...3).textFieldStyle(.plain)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .lumenField(focused: fieldFocused)
                    .focused($fieldFocused)
                    .accessibilityLabel("1Password 账户名或 UUID")
                    .onChange(of: accountDraft) { accountError = nil }
                Button("保存") {
                    do {
                        try launcher.savePasswordAccounts(accountDraft)
                        accountDraft = launcher.passwordAccounts.joined(separator: ", ")
                        accountError = nil
                    } catch { accountError = error.localizedDescription }
                }
                .buttonStyle(LumenButton(.primary))
                .disabled(accountDraft == saved)
            }
            if let accountError {
                settingsNotice(accountError, kind: .error)
            }
        }
        .padding(16).lumenCard()
        .onAppear { accountDraft = saved }
        .onChange(of: open) { accountDraft = saved }
    }
}

struct TranslationSettings: View {
    let store: Store
    let configureModel: () -> Void
    @State private var first = ""
    @State private var second = ""
    @State private var saved = ""
    @State private var model = ""
    @State private var error = ""

    var body: some View {
        let pair = first + ":" + second
        let explanation: String? = TranslationLanguages(rawValue: pair).map { languages in
            let target = TranslationLanguages.name(languages.first)
            let alternate = TranslationLanguages.name(languages.second)
            return "文本翻译时，\(target)默认译为\(alternate)，其他语言默认译为\(target)。画框翻译始终译为\(target)。"
        }
        VStack(alignment: .leading, spacing: 14) {
            SettingsSection(title: "常用语言", footer: explanation) {
                HStack(spacing: 12) {
                    Text("首选语言").font(.system(size: 14, weight: .medium))
                    Spacer()
                    LanguagePicker(label: "首选语言", prompt: "请选择", selection: $first)
                        .frame(width: SettingsLayout.widePickerWidth)
                }
                .frame(minHeight: SettingsLayout.compactRowHeight + 6)
                Divider()
                HStack(spacing: 12) {
                    Text("第二语言").font(.system(size: 14, weight: .medium))
                    Spacer()
                    LanguagePicker(label: "第二语言", prompt: "请选择", selection: $second)
                        .frame(width: SettingsLayout.widePickerWidth)
                }
                .frame(minHeight: SettingsLayout.compactRowHeight + 6)
            }

            HStack {
                if !error.isEmpty {
                    settingsNotice(error, kind: .error)
                } else if !first.isEmpty && first == second {
                    settingsNotice("请选择两种不同的语言", kind: .warning)
                } else if pair == saved {
                    Label("已保存", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(LumenStyle.mint)
                }
                Spacer()
                Button("保存语言") {
                    do {
                        try store.set("translation_languages", pair)
                        saved = pair
                        error = ""
                    } catch { self.error = error.localizedDescription }
                }
                .buttonStyle(LumenButton(.primary)).controlSize(.large)
                .disabled(pair == saved || TranslationLanguages(rawValue: pair) == nil)
            }

            SettingsSection(
                title: "翻译模型",
                footer: "翻译时只将文字发送给模型，可能产生费用。画框翻译的截图保留在本机。"
            ) {
                HStack(spacing: 12) {
                    Label(model.isEmpty ? "尚未配置大模型" : model, systemImage: "cpu")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(model.isEmpty ? LumenStyle.secondary : LumenStyle.ink)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("大模型设置…", action: configureModel)
                        .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                }
                .frame(minHeight: SettingsLayout.compactRowHeight + 6)
            }
        }
        .font(.system(size: 13))
        .onAppear {
            do {
                model = try store.get("model_name")
                saved = try store.get("translation_languages")
                if let languages = TranslationLanguages(rawValue: saved) {
                    first = languages.first
                    second = languages.second
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}
