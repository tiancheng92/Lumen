import AppKit
import os

@MainActor func testIPLookup() async throws {
    // 1. IP parsing, port/bracket stripping, canonicalization, and special range classification.
    precondition(IPAddressInput.parse("") == .empty)
    precondition(IPAddressInput.parse("   \t\n ") == .empty)
    precondition(IPAddressInput.parse("8.8.8.8") == .valid(canonical: "8.8.8.8", isIPv6: false, special: nil))
    precondition(IPAddressInput.parse(" 1.1.1.1:443 ") == .valid(canonical: "1.1.1.1", isIPv6: false, special: nil))
    precondition(IPAddressInput.parse("2400:3200:0000::1") == .valid(canonical: "2400:3200::1", isIPv6: true, special: nil))
    precondition(IPAddressInput.parse("[2606:4700:4700::1111]:443") == .valid(canonical: "2606:4700:4700::1111", isIPv6: true, special: nil))

    let specials: [(String, IPAddressInput.SpecialRange)] = [
        ("192.168.1.23", .privateLAN), ("10.0.0.1", .privateLAN), ("172.16.8.1", .privateLAN),
        ("fc00::1", .privateLAN), ("fd12:3456::1", .privateLAN), ("::ffff:192.168.1.1", .privateLAN),
        ("127.0.0.1", .loopback), ("::1", .loopback),
        ("100.64.0.1", .carrierNAT), ("169.254.1.2", .linkLocal), ("fe80::1", .linkLocal),
        ("198.18.0.1", .benchmarkOrProxy), ("224.0.0.1", .multicast), ("ff02::1", .multicast),
        ("192.0.2.1", .documentation), ("2001:db8::1", .documentation),
        ("0.0.0.0", .unspecified), ("::", .unspecified)
    ]
    for (raw, expected) in specials {
        guard case .valid(_, _, let range) = IPAddressInput.parse(raw), range == expected else {
            preconditionFailure("Expected \(expected) for \(raw)")
        }
    }
    for bad in ["abc", "999.1.1.1", "8.8.8", "8.8.8.8:99999", "8.8.8.8:0", "[2400:3200::1]:abc", "1.2.3.4\0"] {
        guard case .invalid = IPAddressInput.parse(bad) else {
            preconditionFailure("Expected invalid for \(bad)")
        }
    }

    // 2. Local LAN interface filtering and ranking.
    let rawInterfaces: [LocalNetworkInspector.RawInterfaceAddress] = [
        .init(interface: "lo0", address: "127.0.0.1", isIPv6: false, displayName: nil),
        .init(interface: "awdl0", address: "fe80::1234", isIPv6: true, displayName: nil),
        .init(interface: "en0", address: "169.254.10.2", isIPv6: false, displayName: "Wi-Fi"),
        .init(interface: "utun3", address: "198.18.0.1", isIPv6: false, displayName: nil),
        .init(interface: "utun4", address: "100.64.0.5", isIPv6: false, displayName: nil),
        .init(interface: "bridge100", address: "192.168.64.1", isIPv6: false, displayName: nil),
        .init(interface: "en7", address: "10.0.1.9", isIPv6: false, displayName: "USB LAN"),
        .init(interface: "en0", address: "192.168.1.23", isIPv6: false, displayName: "Wi-Fi"),
        .init(interface: "en0", address: "192.168.1.23", isIPv6: false, displayName: "Wi-Fi"),
        .init(interface: "en0", address: "240e:3b1::1", isIPv6: true, displayName: "Wi-Fi"),
        .init(interface: "en0", address: "240e:3b1::2", isIPv6: true, displayName: "Wi-Fi")
    ]
    let ranked = LocalNetworkInspector.sortAndFilter(rawInterfaces, primaryInterface: "en0")
    precondition(ranked.map(\.address) == ["192.168.1.23", "10.0.1.9", "192.168.64.1", "100.64.0.5", "198.18.0.1", "240e:3b1::1"])
    precondition(ranked[0].isPrimary && ranked[0].displayName == "Wi-Fi")
    precondition(ranked[3].kind == .vpn && ranked[4].kind == .proxyTun)
    precondition(ranked.dropFirst().allSatisfy { !$0.isPrimary })

    // 3. Multi-provider geolocation client, fallback chain, caching, and local short-circuit.
    let requested = OSAllocatedUnfairLock(initialState: [String]())
    let service = IPLookupService { url in
        requested.withLock { $0.append(url.absoluteString) }
        switch url.host {
        case "ipwho.is":
            if url.path == "/" {
                let json = """
                {"ip":"114.114.114.114","success":true,"country":"中国","country_code":"CN",
                 "region":"江苏省","city":"南京市","latitude":32.0603,"longitude":118.7969,
                 "flag":{"emoji":"🇨🇳"},"connection":{"asn":4134,"org":"Chinanet","isp":"China Telecom"},
                 "timezone":{"id":"Asia/Shanghai","utc":"+08:00"},"security":{"proxy":false,"vpn":false}}
                """
                return (Data(json.utf8), 200)
            }
            if url.path == "/8.8.8.8" {
                return (Data(#"{"success":false,"message":"rate limit"}"#.utf8), 200)
            }
            return (Data(), 503)
        case "api.ip.sb":
            if url.path == "/geoip/8.8.8.8" {
                let json = """
                {"ip":"8.8.8.8","country":"United States","country_code":"US","region":"California",
                 "city":"Mountain View","latitude":37.386,"longitude":-122.0838,"timezone":"America/Los_Angeles",
                 "offset":-28800,"asn":15169,"asn_organization":"Google LLC","isp":"Google LLC"}
                """
                return (Data(json.utf8), 200)
            }
            return (Data(), 502)
        case "ipapi.co":
            if url.absoluteString == "https://ipapi.co/1.1.1.1/json/" {
                let json = """
                {"ip":"1.1.1.1","country_name":"Australia","country_code":"AU","region":"Queensland",
                 "city":"South Brisbane","latitude":-27.4766,"longitude":153.0166,"timezone":"Australia/Brisbane",
                 "utc_offset":"+1000","asn":"AS13335","org":"Cloudflare, Inc."}
                """
                return (Data(json.utf8), 200)
            }
            return (Data(), 500)
        default:
            throw URLError(.notConnectedToInternet)
        }
    }

    // Private IP never touches the network.
    let privateInfo = try await service.lookup(target: "192.168.1.1")
    precondition(privateInfo.specialRange == .privateLAN && privateInfo.source == "本地识别")
    precondition(requested.withLock { $0.isEmpty })

    // Primary provider (egress IP) + cache hit + force refresh.
    let egress = try await service.lookup(target: nil)
    precondition(egress.isEgress && egress.ip == "114.114.114.114" && egress.source == "ipwho.is")
    precondition(egress.locationText == "中国 · 江苏省 · 南京市" && egress.asn == "AS4134" && egress.flagEmoji == "🇨🇳")
    let cachedEgress = try await service.lookup(target: nil)
    precondition(cachedEgress == egress && requested.withLock { $0.count } == 1)
    _ = try await service.lookup(target: nil, forceRefresh: true)
    precondition(requested.withLock { $0.count } == 2)

    // Fallback #1 -> api.ip.sb.
    let google = try await service.lookup(target: "8.8.8.8")
    precondition(!google.isEgress && google.ip == "8.8.8.8" && google.source == "ip.sb")
    precondition(google.countryCode == "US" && google.flagEmoji == "🇺🇸" && google.utcOffset == "-08:00" && google.asn == "AS15169")

    // Fallback #2 -> ipapi.co.
    let cloudflare = try await service.lookup(target: "1.1.1.1")
    precondition(cloudflare.ip == "1.1.1.1" && cloudflare.source == "ipapi.co" && cloudflare.utcOffset == "+10:00")
    precondition(cloudflare.organization == "Cloudflare, Inc." && cloudflare.asn == "AS13335")

    // Offline failure.
    let offline = IPLookupService { _ in throw URLError(.notConnectedToInternet) }
    do {
        _ = try await offline.lookup(target: "9.9.9.9")
        preconditionFailure("Offline lookup should fail")
    } catch let error as LumenError {
        precondition(error.message.contains("网络不可用"))
    }

    // 4. IPLookupFlow state transitions, default LAN IP, and pasteboard copy.
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let flow = IPLookupFlow(service: service, localProvider: { ranked }, board: board)
    func waitForLookup(_ loading: @autoclosure () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while loading() && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!loading())
    }
    flow.updateInline("192.168.1.23")
    precondition(flow.primaryLocalIP?.address == "192.168.1.23")
    precondition(flow.info?.specialRange == .privateLAN && !flow.loading && flow.validationHint.isEmpty)
    flow.updateInline("8.8.")
    precondition(flow.waitingForCompleteInput && flow.validationHint.isEmpty && flow.info == nil)
    flow.submit("not-an-ip")
    precondition(!flow.waitingForCompleteInput && !flow.validationHint.isEmpty)
    precondition(!flow.copySummary())
    flow.submit("")
    try await waitForLookup(flow.loading)
    precondition(flow.info?.ip == "114.114.114.114" && flow.info?.isEgress == true)
    precondition(flow.copySummary() && board.string(forType: .string) == flow.info?.summary)

    // Returning to the original target must cancel a different pending lookup.
    flow.updateInline("8.8.8.8")
    precondition(flow.info == nil && flow.copied.isEmpty && !flow.copySummary())
    flow.updateInline("")
    try await waitForLookup(flow.loading)
    precondition(flow.info == egress)

    let beforeRefresh = requested.withLock { $0.count }
    flow.refresh()
    flow.updateInline("")
    precondition(flow.info == egress && flow.loading)
    try await waitForLookup(flow.loading)
    precondition(requested.withLock { $0.count } == beforeRefresh + 1)

    // An explicit query for the same IP is distinct from the egress query.
    flow.submit(egress.ip)
    try await waitForLookup(flow.loading)
    precondition(!flow.error.isEmpty && flow.info == nil && !flow.copySummary())
    precondition(board.string(forType: .string) == egress.summary)
    flow.reset()
    precondition(flow.info == nil && flow.error.isEmpty && flow.validationHint.isEmpty)

    let domain = DomainLookup { query in
        if query == "invalid" { throw LumenError("invalid") }
        return query
    }
    domain.submit("stale")
    domain.submit("  example.com\n")
    try await waitForLookup(domain.loading)
    precondition(domain.result == "example.com" && domain.error.isEmpty)
    domain.submit("invalid")
    try await waitForLookup(domain.loading)
    precondition(domain.result == "example.com" && domain.error == "invalid")
    domain.submit("cancelled")
    domain.submit(" \n")
    precondition(domain.result == nil && !domain.loading && domain.error.isEmpty)
    precondition(flow.clipboard.copy("first") && flow.clipboard.copy("second"))
    precondition(!flow.clipboard.copy("") && flow.copied == "second" && board.string(forType: .string) == "second")
    flow.reset()
    precondition(flow.copied.isEmpty && board.string(forType: .string) == "second")

    let first = try await withLookupTimeout(timeoutSeconds: 2, onTimeout: { .success("timeout") }) { finish in
        finish(.success("first"))
        finish(.success("late"))
    }
    expectEqual(first, "first")
    let partial = try await withLookupTimeout(timeoutSeconds: 0.001, onTimeout: { .success("partial") }) { _ in }
    expectEqual(partial, "partial")
    let pending = Task {
        try await withLookupTimeout(timeoutSeconds: 2, onTimeout: { .success("timeout") }) { _ in }
    }
    pending.cancel()
    do {
        _ = try await pending.value
        preconditionFailure("Cancelled lookup completed")
    } catch is CancellationError {}
    print("IP geolocation, domain query state, cancellation and clipboard feedback OK")
}
