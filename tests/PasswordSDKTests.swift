import Foundation

func testSDKTransport() async throws {
    let sdk = PasswordSDK {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", #"""
            n=0
            while IFS= read -r request; do
                n=$((n+1))
                case "$request" in
                    *stalled*) read -r ignored ;;
                    *broken*) exit 1 ;;
                    *partial*) printf 'bad'; exit 1 ;;
                    *split*) printf 'first'; /bin/sleep 0.02; printf 'second\n' ;;
                    *) printf '%s' "$n"; printf '\n' ;;
                esac
            done
            """#]
        return process
    }
    func check(_ account: String, _ count: Int) async throws {
        let data = try await sdk.request(PasswordRequest(action: "list", account: account))
        precondition(String(decoding: data, as: UTF8.self) == "\(count)\n")
    }
    try await check("personal", 1)
    try await check("work", 1)
    try await check("personal", 2)
    for n in 3...202 { try await check("personal", n) }
    let split = try await sdk.request(PasswordRequest(action: "split", account: "personal"))
    expectEqual(split, Data("firstsecond\n".utf8))
    do {
        _ = try await sdk.request(PasswordRequest(action: "partial", account: "personal"))
        preconditionFailure("Truncated SDK response succeeded")
    } catch is LumenError {}
    try await check("personal", 1)
    let waiting = Task { try await sdk.request(PasswordRequest(action: "stalled", account: "work")) }
    try await Task.sleep(for: .milliseconds(50))
    do {
        _ = try await sdk.request(PasswordRequest(action: "list", account: "work"))
        preconditionFailure("Concurrent request succeeded")
    } catch let error as LumenError { precondition(error.message.contains("稍后")) }
    try await check("personal", 2)
    waiting.cancel()
    do {
        _ = try await waiting.value
        preconditionFailure("Cancelled SDK request succeeded")
    } catch is CancellationError {}
    try await check("work", 1)
    do {
        _ = try await sdk.request(PasswordRequest(action: "broken", account: "work"))
        preconditionFailure("Broken SDK process succeeded")
    } catch is LumenError {}
    try await check("work", 1)
    await sdk.close()
    try await check("personal", 1)
    await sdk.close()
    print("1Password SDK process reuse, isolation, cancellation, EOF and reset OK")
}
