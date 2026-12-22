import Foundation

private actor PasswordListRequests {
    private(set) var accounts: [String] = []
    func record(_ account: String) { accounts.append(account) }
}

@MainActor func testPasswords(_ launcher: Launcher) async throws {
    try await testSDKTransport()
    try testPasswordAccounts(launcher)
    testPasswordListCache()
    let account = String(repeating: "a", count: 26), vault = String(repeating: "v", count: 26)
    let login = String(repeating: "l", count: 26), password = String(repeating: "p", count: 26)
    let client = OnePassword(accounts: [account], run: { request in
        precondition(request.account == account)
        if request.action == "list" {
            precondition(request.item.isEmpty && request.vault.isEmpty && request.field.isEmpty)
            return Data("""
                [{"id":"\(login)","title":"Portal","vault":"\(vault)","vaultName":"Test","login":true,
                  "username":"user@example.com","updated":1774946701,"hosts":["login.example.org","secondary.test"]},
                 {"id":"\(password)","title":"Other","vault":"\(vault)","vaultName":"Test","login":false,"hosts":[]},
                 {"id":"../bad","title":"Invalid item","vault":"\(vault)","vaultName":"Test","login":false,"hosts":[]},
                 {"id":"\(login)","title":"Invalid vault","vault":"bad","vaultName":"Test","login":false,"hosts":[]}]
                """.utf8)
        }
        precondition(request.item == login && request.vault == vault)
        switch request.action {
        case "fields":
            return Data("""
                [{"name":"备注","path":"notesPlain"},{"name":"Extra","path":"details/custom_key"},
                 {"name":"Code · 动态验证码","path":"details/one_time?attribute=totp"}]
                """.utf8)
        case "website": return try JSONEncoder().encode("https://login.example.org/path")
        case "otp": return try JSONEncoder().encode("023456")
        case "read":
            switch request.field {
            case "password": return try JSONEncoder().encode("  fixture\n")
            case "username": return try JSONEncoder().encode("example")
            case "details/custom_key": return try JSONEncoder().encode("extra value")
            case "details/one_time?attribute=totp": return try JSONEncoder().encode("123456")
            default: preconditionFailure("Unexpected field path")
            }
        default: preconditionFailure("Unexpected 1Password request")
        }
    })
    let items = try await client.list()
    guard items.count == 2, let item = items.first(where: { $0.login }),
          let other = items.first(where: { !$0.login }) else { preconditionFailure("Expected login and password") }
    precondition(item.title == "Portal" && item.vaultName == "Test" && item.host == "login.example.org")
    precondition(item.canFill && !other.canFill && item.updated?.timeIntervalSince1970 == 1774946701 && other.updated == nil)
    let panel = SearchPanel(launcher)
    let cache = launcher.passwordList
    precondition(cache.store(items, ifCurrent: cache.generation))
    for _ in 0..<2 {
        let flow = PasswordFlow(panel: panel, client: OnePassword(accounts: [account], run: { _ in
            preconditionFailure("Browsing cached items must not request authorization")
        }))
        flow.refresh(useCache: true)
        precondition(!flow.busy && flow.rows.count == 2)
        flow.loginFilter = false
        precondition(flow.selected?.id == other.id && flow.rows.count == 1)
        flow.loginFilter = true
        flow.query = "portal test"
        precondition(flow.selected?.id == item.id && flow.rows.count == 1)
        flow.close()
        precondition(flow.rows.isEmpty && flow.revealedOTP == nil)
    }
    cache.clear()
    let loading = PasswordListRequests()
    let stalled = PasswordFlow(panel: panel, client: OnePassword(accounts: [account], run: { request in
        precondition(request.action == "list")
        await loading.record(request.account)
        try await Task.sleep(for: .seconds(5))
        preconditionFailure("List request was not cancelled")
    }))
    stalled.refresh()
    precondition(stalled.busy && !stalled.message.isEmpty)
    let deadline = ContinuousClock.now + .seconds(2)
    while await loading.accounts.isEmpty && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    let started = await loading.accounts
    precondition(started == [account] && !stalled.message.isEmpty)
    stalled.cancelLoading()
    await stalled.task?.value
    precondition(!stalled.busy && stalled.error?.contains("取消") == true && cache.cached() == nil)
    precondition(item.matches(["USER@", "portal", "secondary.test", "test"]) && !item.matches(["portal", "missing"]))
    precondition(other.username == nil)
    precondition(item.link?.scheme == "onepassword" && item.link?.absoluteString.contains(login) == true)
    precondition(PasswordFill.matches(item, uniqueTitle: true, identifier: nil, label: "Portal"))
    precondition(!PasswordFill.matches(item, uniqueTitle: false, identifier: nil, label: "Portal"))
    precondition(!PasswordFill.matches(item, uniqueTitle: true, identifier: nil, label: "Portal Admin"))
    precondition(PasswordFill.matches(item, uniqueTitle: false, identifier: "item-" + login, label: nil))
    precondition(!PasswordFill.matches(item, uniqueTitle: true, identifier: "item-" + password, label: "Portal"))
    let site = try await client.website(item)
    let code = try await client.otp(item)
    precondition(site == "https://login.example.org/path" && code == "023456")
    let moved = OnePassword(accounts: [account], run: { _ in try JSONEncoder().encode("https://changed.example.org/path") })
    do {
        _ = try await moved.website(item)
        preconditionFailure("A changed website must require a refresh")
    } catch is LumenError {}
    let preview = PasswordFlow.OTPPreview(digits: code)
    precondition(preview.value() == code && preview.value(at: .now + .seconds(10)) == nil)
    let invalidOTP = OnePassword(accounts: [account], run: { _ in try JSONEncoder().encode("otpauth://totp/ignored-seed") })
    do {
        _ = try await invalidOTP.otp(item)
        preconditionFailure("Only the generated digits may be displayed")
    } catch is LumenError {}
    let value = try await client.read(item, field: "password")
    let username = try await client.read(item, field: "username")
    precondition(value == "  fixture\n" && username == "example")
    let fields = try await client.fields(item)
    precondition(fields.map(\.path).sorted() == ["details/custom_key", "details/one_time?attribute=totp", "notesPlain"])
    precondition(fields.contains { $0.name == "Code · 动态验证码" && $0.path == "details/one_time?attribute=totp" })
    let extra = try await client.read(item, field: "details/custom_key")
    let token = try await client.read(item, field: "details/one_time?attribute=totp")
    precondition(extra == "extra value" && token == "123456")
    do {
        _ = try await invalidOTP.read(item, field: "details/one_time?attribute=totp")
        preconditionFailure("Custom OTP fields must not return a seed")
    } catch is LumenError {}
    for invalid in ["../other", "id?attribute=value", "more/than/two"] {
        do {
            _ = try await client.read(item, field: invalid)
            preconditionFailure("Invalid field path")
        } catch is LumenError {}
    }
    try await testPasswordAccountIsolation(item)
    print("1Password account isolation, cached reopening, refresh, cancellation, filters, OTP and mock copying OK")
}

private func testPasswordAccountIsolation(_ item: PasswordItem) async throws {
    let accounts = [item.account, "Work Account"]
    let calls = PasswordListRequests()
    let client = OnePassword(accounts: accounts, run: { request in
        if request.action == "read" {
            precondition(request.vault == item.vault && request.item == item.itemID && request.field == "username")
            return try JSONEncoder().encode(request.account)
        }
        precondition(request.action == "list")
        await calls.record(request.account)
        await Task.yield()
        await calls.record(request.account)
        return Data("""
            [{"id":"\(item.itemID)","title":"Portal","vault":"\(item.vault)","vaultName":"Test","login":true,"hosts":[]}]
            """.utf8)
    })
    let items = try await client.list()
    let sequence = await calls.accounts
    precondition(sequence == accounts.flatMap { [$0, $0] })
    precondition(Set(items.map(\.account)) == Set(accounts) && Set(items.map(\.id)).count == 2)
    for row in items {
        let username = try await client.read(row, field: "username")
        precondition(username == row.account)
    }
    for malformed in ["", "bad\naccount", String(repeating: "a", count: 257)] {
        let invalid = OnePassword(accounts: [malformed], run: { _ in preconditionFailure("Invalid account reached the client") })
        do {
            _ = try await invalid.list()
            preconditionFailure("Invalid account accepted")
        } catch is LumenError {}
    }
}

@MainActor private func testPasswordListCache() {
    let cache = PasswordListCache()
    let item = PasswordItem(account: "a", vault: "v", vaultName: "Test", itemID: "i",
                            title: "Portal", username: nil, hosts: ["example.org"], login: true)
    precondition(cache.cached() == nil)
    precondition(cache.store([item], ifCurrent: cache.generation))
    let now = ContinuousClock.now
    precondition(cache.cached(at: now + .seconds(299))?.first?.id == item.id)
    precondition(cache.cached(at: now + .seconds(300)) == nil && cache.cached() == nil)
    let pending = cache.generation
    precondition(cache.store([], ifCurrent: pending) && cache.cached()?.isEmpty == true)
    cache.clear()
    precondition(!cache.store([item], ifCurrent: pending) && cache.cached() == nil)
}
