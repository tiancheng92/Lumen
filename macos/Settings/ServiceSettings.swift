import SwiftUI

struct PasswordAccountSettings: View {
    let launcher: Launcher
    let open: Bool
    @State private var accountDraft = ""
    @State private var accountError: String?

    var body: some View {
        let saved = launcher.passwordAccounts.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 14) {
            Text("在 1Password 的「设置 → 开发者」中开启「与 1Password SDK 集成」，再填写要搜索的账户。")
                .fixedSize(horizontal: false, vertical: true)
            settingsCaption("1Password 账户", "多个账户用逗号或换行分隔。请勿输入密码或令牌。")
            HStack(spacing: 12) {
                TextField("账户名或 UUID", text: $accountDraft, axis: .vertical)
                    .lineLimit(1...3).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("1Password 账户名或 UUID")
                    .onChange(of: accountDraft) { accountError = nil }
                Button("保存") {
                    do {
                        try launcher.savePasswordAccounts(accountDraft)
                        accountDraft = launcher.passwordAccounts.joined(separator: ", ")
                        accountError = nil
                    } catch { accountError = error.localizedDescription }
                }
                .buttonStyle(LumenButton(.secondary))
                .disabled(accountDraft == saved)
            }
            if let accountError {
                Text(accountError).font(.system(size: 12)).foregroundStyle(.orange)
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
        VStack(alignment: .leading, spacing: 12) {
            Text("常用语言").font(.system(size: 14, weight: .semibold))
            VStack(spacing: 12) {
                HStack {
                    Text("首选语言")
                    Spacer()
                    LanguagePicker(label: "首选语言", prompt: "请选择", selection: $first).frame(width: 170)
                }
                Divider()
                HStack {
                    Text("第二语言")
                    Spacer()
                    LanguagePicker(label: "第二语言", prompt: "请选择", selection: $second).frame(width: 170)
                }
            }.padding(16).lumenCard()
            if let languages = TranslationLanguages(rawValue: pair) {
                let target = TranslationLanguages.name(languages.first)
                let alternate = TranslationLanguages.name(languages.second)
                Text("文本翻译时，\(target)默认译为\(alternate)，其他语言默认译为\(target)。画框翻译始终译为\(target)。")
                    .foregroundStyle(LumenStyle.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                else if !first.isEmpty && first == second { Text("请选择两种不同的语言").foregroundStyle(.orange) }
                else if pair == saved { Label("已保存", systemImage: "checkmark").foregroundStyle(.tint) }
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
            Divider()
            HStack {
                Label(model.isEmpty ? "尚未配置大模型" : model, systemImage: "cpu")
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("大模型设置…", action: configureModel)
            }
            Text("翻译时只将文字发送给模型，可能产生费用。画框翻译的截图保留在本机。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
