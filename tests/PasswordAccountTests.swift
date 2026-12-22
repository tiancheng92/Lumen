import Foundation

@MainActor func testPasswordAccounts(_ launcher: Launcher) throws {
    let store = launcher.store
    let initial = try store.get("onepassword_accounts")
    precondition(initial.isEmpty && launcher.passwordAccounts.isEmpty)
    let cache = launcher.passwordList
    let before = cache.generation
    precondition(cache.store([], ifCurrent: before))
    let id = String(repeating: "a", count: 26)
    try launcher.savePasswordAccounts(" Team  One ，个人, \(id)\r\n 个人 \nTeam  One, ,")
    let accounts = ["Team  One", "个人", id]
    precondition(launcher.passwordAccounts == accounts)
    precondition(cache.cached() == nil && !cache.store([], ifCurrent: before))
    let persisted = try store.get("onepassword_accounts")
    precondition(persisted == accounts.joined(separator: "\n"))
    let reopened = try Launcher(store: Store(directory: URL(fileURLWithPath: store.directory)))
    precondition(reopened.passwordAccounts == accounts)

    let current = cache.generation
    precondition(cache.store([], ifCurrent: current))
    try launcher.savePasswordAccounts("Team  One, 个人，\(id)")
    precondition(cache.generation == current && cache.cached() != nil)
    for invalid in ["bad\u{0}name", "bad\tname", "op://vault/item/field", "HTTPS://invalid.test",
                    "ops_fixture", "OP_SESSION_fixture=secret", "Bearer fixture", "eyJabc.def.ghi",
                    String(repeating: "x", count: 257), String(repeating: "中", count: 86)] {
        do {
            try launcher.savePasswordAccounts("Other, \(invalid)")
            preconditionFailure("Invalid account accepted")
        } catch is LumenError {}
    }
    let untouched = try store.get("onepassword_accounts")
    precondition(untouched == persisted && launcher.passwordAccounts == accounts)
    precondition(cache.generation == current && cache.cached() != nil)

    try launcher.savePasswordAccounts(" ， ,\n")
    let cleared = try store.get("onepassword_accounts")
    precondition(cleared.isEmpty && launcher.passwordAccounts.isEmpty && cache.cached() == nil)
}
