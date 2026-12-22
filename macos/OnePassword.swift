import Foundation
import Security

struct PasswordItem: Identifiable, Sendable {
    let account: String
    let vault: String
    let vaultName: String
    let itemID: String
    let title: String
    let username: String?
    let hosts: [String]
    var host: String? { hosts.first }
    func matches(_ tokens: [String]) -> Bool {
        tokens.allSatisfy { token in
            title.localizedCaseInsensitiveContains(token) || vaultName.localizedCaseInsensitiveContains(token) ||
                username?.localizedCaseInsensitiveContains(token) == true ||
                hosts.contains { $0.localizedCaseInsensitiveContains(token) }
        }
    }
    let login: Bool
    var updated: Date?
    var id: String { "\(account)/\(vault)/\(itemID)" }
    var canFill: Bool { login && host != nil }
    var link: URL? {
        var link = URLComponents(string: "onepassword://view-item/")
        var query = [URLQueryItem(name: "v", value: vault), URLQueryItem(name: "i", value: itemID)]
        if account.wholeMatch(of: /[a-zA-Z0-9]{26}/) != nil {
            query.append(URLQueryItem(name: "a", value: account))
        }
        link?.queryItems = query
        return link?.url
    }
}

struct PasswordField: Decodable, Sendable {
    let name: String
    let path: String
}

struct PasswordRequest: Encodable, Sendable {
    let action: String
    let account: String
    var vault = ""
    var item = ""
    var field = ""
}

struct OnePassword: Sendable {
    private let accounts: [String]
    private let run: @Sendable (PasswordRequest) async throws -> Data

    init(accounts: [String], run: @escaping @Sendable (PasswordRequest) async throws -> Data = {
        try await PasswordSDK.shared.request($0)
    }) {
        self.accounts = accounts
        self.run = run
    }

    static func signed(_ url: URL, identifier: String) -> Bool {
        let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"2BUA8C4S2C\""
        var requirement: SecRequirement?
        var code: SecStaticCode?
        let flags = SecCSFlags()
        guard SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    private func fetch<T: Decodable>(_ request: PasswordRequest) async throws -> T {
        try Task.checkCancellation()
        let data = try await run(request)
        try Task.checkCancellation()
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch {
            let failure = try? JSONDecoder().decode([String: String].self, from: data)
            switch failure?["error"] {
            case "field": throw LumenError("未找到可读取的字段或动态验证码。")
            case "denied": throw LumenError("1Password 授权已取消或被拒绝。")
            case "network": throw LumenError("无法连接 1Password 服务，请检查网络后重试。")
            case "sdk": throw LumenError("请检查账户名，打开 1Password 并在「设置 → 开发者」启用「与 1Password SDK 集成」。")
            default: throw LumenError("无法解析 1Password 返回的数据。")
            }
        }
    }

    func list(progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil) async throws -> [PasswordItem] {
        struct Entry: Decodable {
            let id, title, vault, vaultName: String
            let login: Bool
            let hosts: [String]
            let username: String?
            let updated: TimeInterval?
        }
        guard !accounts.isEmpty else { throw LumenError("请先在 Lumen「设置 → 通用」中填写 1Password 账户名或 UUID。") }
        var items: [PasswordItem] = []
        for (index, account) in accounts.enumerated() {
            guard !account.isEmpty, account.utf8.count <= 256,
                  account.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw LumenError("请检查 1Password 账户名。")
            }
            await progress?(index + 1, accounts.count)
            let entries: [Entry] = try await fetch(PasswordRequest(action: "list", account: account))
            for entry in entries {
                guard entry.id.wholeMatch(of: /[a-zA-Z0-9]{26}/) != nil,
                      entry.vault.wholeMatch(of: /[a-zA-Z0-9]{26}/) != nil else { continue }
                items.append(PasswordItem(account: account, vault: entry.vault, vaultName: entry.vaultName,
                                          itemID: entry.id, title: entry.title,
                                          username: entry.login ? entry.username : nil,
                                          hosts: entry.hosts, login: entry.login,
                                          updated: entry.updated.map(Date.init(timeIntervalSince1970:))))
            }
        }
        return items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func detail<T: Decodable>(_ item: PasswordItem, _ action: String, field: String = "") async throws -> T {
        guard accounts.contains(item.account) else { throw LumenError("1Password 账户已更改，请刷新。") }
        return try await fetch(PasswordRequest(action: action, account: item.account,
                                               vault: item.vault, item: item.itemID, field: field))
    }

    func website(_ item: PasswordItem) async throws -> String {
        let raw: String = try await detail(item, "website")
        guard let url = URL(string: raw), ["https", "http"].contains(url.scheme?.lowercased()),
              url.user == nil, url.password == nil, let host = url.host(percentEncoded: false),
              !host.isEmpty, host.caseInsensitiveCompare(item.host ?? "") == .orderedSame else {
            throw LumenError("条目网址已更改，请刷新后重试。")
        }
        return raw
    }

    func fields(_ item: PasswordItem) async throws -> [PasswordField] {
        try await detail(item, "fields")
    }

    func read(_ item: PasswordItem, field: String) async throws -> String {
        guard field.wholeMatch(of: /(?:[A-Za-z0-9_-]+\/)?[A-Za-z0-9_-]+(?:\?attribute=totp)?/) != nil else {
            throw LumenError("无效的字段。")
        }
        let value: String = try await detail(item, "read", field: field)
        guard !value.isEmpty else { throw LumenError("该字段为空。") }
        return field.hasSuffix("?attribute=totp") ? try digits(value) : value
    }

    func otp(_ item: PasswordItem) async throws -> String {
        try digits(await detail(item, "otp"))
    }

    private func digits(_ code: String) throws -> String {
        guard code.wholeMatch(of: /[0-9]{5,10}/) != nil else { throw LumenError("没有可用的动态验证码。") }
        return code
    }
}
