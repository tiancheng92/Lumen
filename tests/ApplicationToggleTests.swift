import Foundation

@MainActor func testApplicationToggle() async throws {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
    for url in [missing, URL(fileURLWithPath: "/Applications"), URL(string: "https://example.com/Example.app")!] {
        do {
            try await ApplicationToggle.toggle(url)
            preconditionFailure("Invalid application accepted")
        } catch is LumenError {}
    }
}
