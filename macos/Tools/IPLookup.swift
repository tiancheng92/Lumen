import AppKit
import SystemConfiguration

struct LocalIPAddress: Identifiable, Equatable, Sendable {
    enum Kind: Int, Equatable, Sendable {
        case physical = 0
        case bridge = 1
        case vpn = 2
        case proxyTun = 3
        case other = 4
    }

    let interface: String
    let displayName: String
    let address: String
    let isIPv6: Bool
    let kind: Kind
    let isPrimary: Bool

    var id: String { "\(interface)-\(address)" }

    var label: String {
        displayName.isEmpty ? interface : "\(displayName) · \(interface)"
    }
}

enum LocalNetworkInspector {
    struct RawInterfaceAddress: Equatable, Sendable {
        let interface: String
        let address: String
        let isIPv6: Bool
        let displayName: String?
    }

    static func addresses() -> [LocalIPAddress] {
        let primary = primaryIPv4Interface()
        let names = interfaceDisplayNames()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(first) }

        var raw: [RawInterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let iface = String(cString: current.pointee.ifa_name)
            guard !isExcludedInterface(iface) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                              &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let rawHost = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let cleaned = rawHost.split(separator: "%", maxSplits: 1).first.map(String.init) ?? rawHost
            raw.append(RawInterfaceAddress(interface: iface, address: cleaned,
                                           isIPv6: family == AF_INET6, displayName: names[iface]))
        }
        return sortAndFilter(raw, primaryInterface: primary)
    }

    static func sortAndFilter(_ candidates: [RawInterfaceAddress], primaryInterface: String?) -> [LocalIPAddress] {
        var seenAddresses = Set<String>()
        var seenIPv6Interfaces = Set<String>()
        var entries: [(item: LocalIPAddress, rank: (Int, Int, Int, Int, String))] = []

        for candidate in candidates {
            guard !isExcludedInterface(candidate.interface) else { continue }
            guard case .valid(let canonical, let isIPv6, let special) = IPAddressInput.parse(candidate.address) else { continue }
            // Skip loopback, link-local, unspecified, and multicast addresses.
            if let special, [.loopback, .linkLocal, .unspecified, .multicast].contains(special) { continue }
            guard seenAddresses.insert(canonical).inserted else { continue }
            // Keep at most one non-link-local IPv6 per interface to avoid privacy-extension clutter.
            if isIPv6 && !seenIPv6Interfaces.insert(candidate.interface).inserted { continue }

            let kind = classifyInterface(candidate.interface, special: special)
            let displayName = friendlyName(interface: candidate.interface, kind: kind, localized: candidate.displayName)
            let isPrimaryMatch = candidate.interface == primaryInterface && kind == .physical && !isIPv6
            let versionOrder = isIPv6 ? 1 : 0
            let primaryOrder = isPrimaryMatch ? 0 : 1
            let privateOrder = (!isIPv6 && special == .privateLAN) ? 0 : 1
            let ifaceNumber = Int(candidate.interface.drop { !$0.isNumber }) ?? 999

            let entry = LocalIPAddress(
                interface: candidate.interface,
                displayName: displayName,
                address: canonical,
                isIPv6: isIPv6,
                kind: kind,
                isPrimary: false
            )
            entries.append((entry, (versionOrder, kind.rawValue, primaryOrder, privateOrder * 1000 + ifaceNumber, candidate.interface)))
        }

        entries.sort { $0.rank < $1.rank }
        return entries.enumerated().map { index, pair in
            LocalIPAddress(
                interface: pair.item.interface,
                displayName: pair.item.displayName,
                address: pair.item.address,
                isIPv6: pair.item.isIPv6,
                kind: pair.item.kind,
                isPrimary: index == 0
            )
        }
    }

    private static func isExcludedInterface(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasPrefix("lo") || lower.hasPrefix("awdl") || lower.hasPrefix("llw")
            || lower.hasPrefix("anpi") || lower.hasPrefix("ap") || lower.hasPrefix("stf")
            || lower.hasPrefix("gif") || lower.hasPrefix("XHC".lowercased())
    }

    private static func classifyInterface(_ name: String, special: IPAddressInput.SpecialRange?) -> LocalIPAddress.Kind {
        let lower = name.lowercased()
        if lower.hasPrefix("en") { return .physical }
        if lower.hasPrefix("bridge") { return .bridge }
        if lower.hasPrefix("utun") || lower.hasPrefix("ppp") || lower.hasPrefix("ipsec") || lower.hasPrefix("feth") {
            return special == .benchmarkOrProxy ? .proxyTun : .vpn
        }
        return .other
    }

    private static func friendlyName(interface: String, kind: LocalIPAddress.Kind, localized: String?) -> String {
        if let localized, !localized.isEmpty { return localized }
        switch kind {
        case .physical: return interface == "en0" ? "Wi-Fi / 主网卡" : "局域网"
        case .bridge: return "网桥"
        case .vpn: return "VPN / 虚拟网卡"
        case .proxyTun: return "代理虚拟网卡"
        case .other: return "网络接口"
        }
    }

    private static func primaryIPv4Interface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "Lumen.IPLookup" as CFString, nil, nil),
              let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any] else {
            return nil
        }
        return dict["PrimaryInterface"] as? String
    }

    private static func interfaceDisplayNames() -> [String: String] {
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var map: [String: String] = [:]
        for item in all {
            guard let bsd = SCNetworkInterfaceGetBSDName(item) as String?,
                  let title = SCNetworkInterfaceGetLocalizedDisplayName(item) as String? else { continue }
            map[bsd] = title
        }
        return map
    }
}

enum IPAddressInput {
    enum SpecialRange: Equatable, Sendable {
        case loopback
        case privateLAN
        case carrierNAT
        case linkLocal
        case benchmarkOrProxy
        case documentation
        case multicast
        case unspecified
        case reserved

        var title: String {
            switch self {
            case .loopback: "本机回环地址"
            case .privateLAN: "私有局域网地址"
            case .carrierNAT: "运营商级 NAT 共享地址"
            case .linkLocal: "链路本地地址"
            case .benchmarkOrProxy: "基准测试 / 代理虚拟网段"
            case .documentation: "文档示例保留地址"
            case .multicast: "组播地址"
            case .unspecified: "未指定地址"
            case .reserved: "保留 / 广播地址"
            }
        }

        var detail: String {
            switch self {
            case .loopback: "仅指向本机（Loopback），无公网地域归属。"
            case .privateLAN: "RFC 1918 / ULA 内网保留地址，仅在局域网内有效，未向外部服务发送。"
            case .carrierNAT: "RFC 6598 运营商级共享地址空间（100.64.0.0/10），常用于内网穿透或 Tailscale。"
            case .linkLocal: "仅在当前物理链路有效（APIPA / fe80::），不可跨网段路由。"
            case .benchmarkOrProxy: "RFC 2544 保留网段（198.18.0.0/15），常见于本机代理 TUN 虚拟网卡。"
            case .documentation: "RFC 5737 / RFC 3849 示例文档保留网段，不用于公网路由。"
            case .multicast: "用于多播通信的保留地址，无单一地域归属。"
            case .unspecified: "表示未绑定或全部监听接口的占位地址。"
            case .reserved: "IANA 保留或广播用途地址，无公网地域归属。"
            }
        }
    }

    enum Parsed: Equatable, Sendable {
        case empty
        case valid(canonical: String, isIPv6: Bool, special: SpecialRange?)
        case invalid(String)
    }

    static func parse(_ raw: String) -> Parsed {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        guard trimmed.utf8.count <= 96, !trimmed.utf8.contains(0) else { return .invalid(trimmed) }

        let candidate = stripPortAndBrackets(trimmed)
        var v4 = in_addr()
        if inet_pton(AF_INET, candidate, &v4) == 1 {
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &v4, &buf, socklen_t(buf.count)) != nil else { return .invalid(trimmed) }
            let canonical = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let hostOrder = UInt32(bigEndian: v4.s_addr)
            return .valid(canonical: canonical, isIPv6: false, special: classifyIPv4(hostOrder))
        }

        var v6 = in6_addr()
        if inet_pton(AF_INET6, candidate, &v6) == 1 {
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &v6, &buf, socklen_t(buf.count)) != nil else { return .invalid(trimmed) }
            let canonical = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            return .valid(canonical: canonical, isIPv6: true, special: classifyIPv6(bytes))
        }

        return .invalid(trimmed)
    }

    private static func stripPortAndBrackets(_ value: String) -> String {
        if value.hasPrefix("["), let end = value.firstIndex(of: "]") {
            let inside = String(value[value.index(after: value.startIndex)..<end])
            let remainder = value[value.index(after: end)...]
            if remainder.isEmpty || (remainder.hasPrefix(":") && remainder.dropFirst().allSatisfy(\.isASCII)
                                     && Int(remainder.dropFirst()).map({ (1...65535).contains($0) }) == true) {
                return inside
            }
            return value
        }
        // Strip IPv4:port when there is exactly one colon and a valid numeric port.
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let port = Int(parts[1]), (1...65535).contains(port), parts[0].contains(".") {
            return String(parts[0])
        }
        return value
    }

    private static func classifyIPv4(_ ip: UInt32) -> SpecialRange? {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        let c = (ip >> 8) & 0xFF
        if ip == 0 { return .unspecified }
        if a == 0 { return .reserved }
        if a == 127 { return .loopback }
        if a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) { return .privateLAN }
        if a == 100 && (64...127).contains(b) { return .carrierNAT }
        if a == 169 && b == 254 { return .linkLocal }
        if a == 198 && (b == 18 || b == 19) { return .benchmarkOrProxy }
        if (a == 192 && b == 0 && c == 2) || (a == 198 && b == 51 && c == 100) || (a == 203 && b == 0 && c == 113) {
            return .documentation
        }
        if (224...239).contains(a) { return .multicast }
        if a >= 240 { return .reserved }
        return nil
    }

    private static func classifyIPv6(_ bytes: [UInt8]) -> SpecialRange? {
        guard bytes.count == 16 else { return nil }
        if bytes.allSatisfy({ $0 == 0 }) { return .unspecified }
        if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return .loopback }
        // IPv4-mapped IPv6 (::ffff:a.b.c.d)
        if bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            let v4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return classifyIPv4(v4)
        }
        if (bytes[0] & 0xFE) == 0xFC { return .privateLAN }
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return .linkLocal }
        if bytes[0] == 0xFF { return .multicast }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8 { return .documentation }
        return nil
    }
}

struct IPGeoInfo: Equatable, Sendable {
    let ip: String
    let isIPv6: Bool
    let isEgress: Bool
    let country: String
    let countryCode: String
    let region: String
    let city: String
    let isp: String
    let organization: String
    let asn: String
    let timezone: String
    let utcOffset: String
    let latitude: Double?
    let longitude: Double?
    let flagEmoji: String
    let source: String
    let specialRange: IPAddressInput.SpecialRange?
    let tags: [String]

    var locationText: String {
        if let specialRange { return specialRange.title }
        var parts: [String] = []
        for candidate in [country, region, city] {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if parts.last?.caseInsensitiveCompare(trimmed) == .orderedSame { continue }
            parts.append(trimmed)
        }
        return parts.isEmpty ? "未知地区" : parts.joined(separator: " · ")
    }

    var regionCityText: String {
        var parts: [String] = []
        for candidate in [region, city] {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if parts.last?.caseInsensitiveCompare(trimmed) == .orderedSame { continue }
            parts.append(trimmed)
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    var countryDisplay: String {
        if !country.isEmpty && !countryCode.isEmpty { return "\(country) (\(countryCode))" }
        if !country.isEmpty { return country }
        return countryCode.isEmpty ? "—" : countryCode
    }

    var asnDisplay: String {
        var parts: [String] = []
        if !asn.isEmpty { parts.append(asn) }
        if !organization.isEmpty && organization.caseInsensitiveCompare(isp) != .orderedSame {
            parts.append(organization)
        } else if !organization.isEmpty && parts.isEmpty {
            parts.append(organization)
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    var ispDisplay: String {
        if !isp.isEmpty { return isp }
        if !organization.isEmpty { return organization }
        return "—"
    }

    var timezoneDisplay: String? {
        guard !timezone.isEmpty else { return nil }
        return utcOffset.isEmpty ? timezone : "\(timezone) (UTC\(utcOffset))"
    }

    var coordinatesDisplay: String? {
        guard let latitude, let longitude, latitude.isFinite, longitude.isFinite else { return nil }
        return String(format: "%.4f, %.4f", latitude, longitude)
    }

    var summary: String {
        var segments = [ip, locationText]
        if let specialRange {
            segments.append(specialRange.detail)
        } else {
            let network = [isp.isEmpty ? organization : isp, asn].filter { !$0.isEmpty }.joined(separator: " ")
            if !network.isEmpty { segments.append(network) }
        }
        return segments.joined(separator: " · ")
    }

    static func localSpecial(ip: String, isIPv6: Bool, range: IPAddressInput.SpecialRange) -> Self {
        Self(
            ip: ip,
            isIPv6: isIPv6,
            isEgress: false,
            country: "",
            countryCode: "",
            region: "",
            city: "",
            isp: "",
            organization: "",
            asn: "",
            timezone: "",
            utcOffset: "",
            latitude: nil,
            longitude: nil,
            flagEmoji: "",
            source: "本地识别",
            specialRange: range,
            tags: []
        )
    }

    static func flag(for countryCode: String) -> String {
        let code = countryCode.uppercased()
        guard code.count == 2, code.unicodeScalars.allSatisfy({ (65...90).contains($0.value) }) else { return "" }
        let scalars = code.unicodeScalars.compactMap { UnicodeScalar(0x1F1E6 + ($0.value - 65)) }
        return String(String.UnicodeScalarView(scalars))
    }

    static func localizedCountry(code: String, fallback: String) -> String {
        let upper = code.uppercased()
        if upper.count == 2, let zh = Locale(identifier: "zh-Hans").localizedString(forRegionCode: upper), !zh.isEmpty {
            return zh
        }
        return fallback
    }

    static func formatOffset(_ seconds: Int?) -> String {
        guard let seconds, (-50400...50400).contains(seconds) else { return "" }
        let sign = seconds >= 0 ? "+" : "-"
        let absSeconds = abs(seconds)
        let hours = absSeconds / 3600
        let minutes = (absSeconds % 3600) / 60
        return String(format: "%@%02d:%02d", sign, hours, minutes)
    }
}

actor IPLookupService {
    typealias Fetch = @Sendable (URL) async throws -> (Data, Int)

    private struct CacheEntry {
        let info: IPGeoInfo
        let expires: ContinuousClock.Instant
    }

    private struct IPWhoIsReply: Decodable {
        struct Flag: Decodable { let emoji: String? }
        struct Connection: Decodable {
            let asn: Int?
            let org: String?
            let isp: String?
        }
        struct Timezone: Decodable {
            let id: String?
            let utc: String?
            let offset: Int?
        }
        struct Security: Decodable {
            let proxy: Bool?
            let vpn: Bool?
            let tor: Bool?
            let hosting: Bool?
            let mobile: Bool?
        }

        let ip: String?
        let success: Bool?
        let message: String?
        let country: String?
        let country_code: String?
        let region: String?
        let city: String?
        let latitude: Double?
        let longitude: Double?
        let flag: Flag?
        let connection: Connection?
        let timezone: Timezone?
        let security: Security?
    }

    private struct IPSBReply: Decodable {
        let ip: String?
        let country: String?
        let country_code: String?
        let region: String?
        let city: String?
        let latitude: Double?
        let longitude: Double?
        let timezone: String?
        let offset: Int?
        let asn: Int?
        let asn_organization: String?
        let organization: String?
        let isp: String?
    }

    private struct IPAPICoReply: Decodable {
        let ip: String?
        let error: Bool?
        let reason: String?
        let country_name: String?
        let country_code: String?
        let region: String?
        let city: String?
        let latitude: Double?
        let longitude: Double?
        let timezone: String?
        let utc_offset: String?
        let asn: String?
        let org: String?
    }

    static let shared = IPLookupService()
    private static let maxBytes = 128 * 1024
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config)
    }()

    private let fetch: Fetch
    private var cache: [String: CacheEntry] = [:]

    init(fetch: @escaping Fetch = IPLookupService.liveFetch) {
        self.fetch = fetch
    }

    private static func liveFetch(_ url: URL) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Lumen/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LumenError("未收到有效的网络响应")
        }
        guard data.count <= maxBytes else {
            throw LumenError("响应体积超出限制")
        }
        return (data, http.statusCode)
    }

    func lookup(target: String?, forceRefresh: Bool = false) async throws -> IPGeoInfo {
        let canonicalTarget: String?
        if let target, !target.isEmpty {
            switch IPAddressInput.parse(target) {
            case .empty:
                canonicalTarget = nil
            case .valid(let canonical, let isIPv6, let special):
                if let special {
                    return .localSpecial(ip: canonical, isIPv6: isIPv6, range: special)
                }
                canonicalTarget = canonical
            case .invalid:
                throw LumenError("请输入有效的 IPv4 或 IPv6 地址")
            }
        } else {
            canonicalTarget = nil
        }

        let cacheKey = canonicalTarget ?? "__egress__"
        if !forceRefresh, let entry = cache[cacheKey], entry.expires > .now {
            return entry.info
        }

        let providers: [(name: String, run: (String?) async throws -> IPGeoInfo)] = [
            ("ipwho.is", queryIPWhoIs),
            ("ip.sb", queryIPSB),
            ("ipapi.co", queryIPAPICo)
        ]

        var lastError: Error?
        for (index, provider) in providers.enumerated() {
            try Task.checkCancellation()
            do {
                let info = try await provider.run(canonicalTarget)
                let ttl: Duration = canonicalTarget == nil ? .seconds(60) : .seconds(300)
                cache = cache.filter { $0.value.expires > .now }
                if cache.count >= 64, let oldest = cache.min(by: { $0.value.expires < $1.value.expires }) {
                    cache[oldest.key] = nil
                }
                cache[cacheKey] = CacheEntry(info: info, expires: .now + ttl)
                return info
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                LumenLog.network.error("IP lookup provider \(index) failed, code \((error as NSError).code)")
            }
        }

        if let urlError = lastError as? URLError {
            switch urlError.code {
            case .notConnectedToInternet: throw LumenError("网络不可用，请检查网络连接")
            case .timedOut: throw LumenError("IP 查询超时，请稍后重试")
            default: break
            }
        }
        if let lumenError = lastError as? LumenError { throw lumenError }
        throw LumenError("暂时无法获取 IP 地域信息，请稍后重试")
    }

    private func queryIPWhoIs(_ target: String?) async throws -> IPGeoInfo {
        let encoded = target.flatMap { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) }
        let rawURL = encoded.map { "https://ipwho.is/\($0)?lang=zh-CN" } ?? "https://ipwho.is/?lang=zh-CN"
        guard let url = URL(string: rawURL) else { throw LumenError("无效的查询地址") }
        let (data, status) = try await fetch(url)
        guard status == 200 else { throw LumenError("查询服务返回状态 \(status)") }
        let reply = try JSONDecoder().decode(IPWhoIsReply.self, from: data)
        guard reply.success != false, let rawIP = reply.ip,
              case .valid(let ip, let isIPv6, _) = IPAddressInput.parse(rawIP) else {
            throw LumenError(reply.message?.isEmpty == false ? "查询服务暂不可用" : "返回数据格式无效")
        }
        let code = (reply.country_code ?? "").uppercased()
        let country = (reply.country ?? "").isEmpty ? IPGeoInfo.localizedCountry(code: code, fallback: "") : reply.country!
        let asnText = reply.connection?.asn.flatMap { $0 > 0 ? "AS\($0)" : nil } ?? ""
        var tags: [String] = []
        if reply.security?.vpn == true { tags.append("VPN") }
        if reply.security?.proxy == true { tags.append("代理") }
        if reply.security?.tor == true { tags.append("Tor") }
        if reply.security?.hosting == true { tags.append("机房 / 云主机") }
        if reply.security?.mobile == true { tags.append("移动网络") }
        let utc = reply.timezone?.utc ?? IPGeoInfo.formatOffset(reply.timezone?.offset)
        return IPGeoInfo(
            ip: ip,
            isIPv6: isIPv6,
            isEgress: target == nil,
            country: country,
            countryCode: code,
            region: reply.region ?? "",
            city: reply.city ?? "",
            isp: reply.connection?.isp ?? "",
            organization: reply.connection?.org ?? "",
            asn: asnText,
            timezone: reply.timezone?.id ?? "",
            utcOffset: utc,
            latitude: reply.latitude,
            longitude: reply.longitude,
            flagEmoji: reply.flag?.emoji ?? IPGeoInfo.flag(for: code),
            source: "ipwho.is",
            specialRange: nil,
            tags: tags
        )
    }

    private func queryIPSB(_ target: String?) async throws -> IPGeoInfo {
        let encoded = target.flatMap { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) }
        let rawURL = encoded.map { "https://api.ip.sb/geoip/\($0)" } ?? "https://api.ip.sb/geoip"
        guard let url = URL(string: rawURL) else { throw LumenError("无效的查询地址") }
        let (data, status) = try await fetch(url)
        guard status == 200 else { throw LumenError("查询服务返回状态 \(status)") }
        let reply = try JSONDecoder().decode(IPSBReply.self, from: data)
        guard let rawIP = reply.ip, case .valid(let ip, let isIPv6, _) = IPAddressInput.parse(rawIP) else {
            throw LumenError("返回数据格式无效")
        }
        let code = (reply.country_code ?? "").uppercased()
        let country = IPGeoInfo.localizedCountry(code: code, fallback: reply.country ?? "")
        let asnText = reply.asn.flatMap { $0 > 0 ? "AS\($0)" : nil } ?? ""
        return IPGeoInfo(
            ip: ip,
            isIPv6: isIPv6,
            isEgress: target == nil,
            country: country,
            countryCode: code,
            region: reply.region ?? "",
            city: reply.city ?? "",
            isp: reply.isp ?? "",
            organization: reply.asn_organization ?? reply.organization ?? "",
            asn: asnText,
            timezone: reply.timezone ?? "",
            utcOffset: IPGeoInfo.formatOffset(reply.offset),
            latitude: reply.latitude,
            longitude: reply.longitude,
            flagEmoji: IPGeoInfo.flag(for: code),
            source: "ip.sb",
            specialRange: nil,
            tags: []
        )
    }

    private func queryIPAPICo(_ target: String?) async throws -> IPGeoInfo {
        let encoded = target.flatMap { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) }
        let rawURL = encoded.map { "https://ipapi.co/\($0)/json/" } ?? "https://ipapi.co/json/"
        guard let url = URL(string: rawURL) else { throw LumenError("无效的查询地址") }
        let (data, status) = try await fetch(url)
        guard status == 200 else { throw LumenError("查询服务返回状态 \(status)") }
        let reply = try JSONDecoder().decode(IPAPICoReply.self, from: data)
        guard reply.error != true, let rawIP = reply.ip,
              case .valid(let ip, let isIPv6, _) = IPAddressInput.parse(rawIP) else {
            throw LumenError("查询服务暂不可用")
        }
        let code = (reply.country_code ?? "").uppercased()
        let country = IPGeoInfo.localizedCountry(code: code, fallback: reply.country_name ?? "")
        var offset = reply.utc_offset ?? ""
        if offset.count == 5, (offset.hasPrefix("+") || offset.hasPrefix("-")),
           offset.dropFirst().allSatisfy(\.isNumber) {
            offset = "\(offset.prefix(3)):\(offset.suffix(2))"
        }
        return IPGeoInfo(
            ip: ip,
            isIPv6: isIPv6,
            isEgress: target == nil,
            country: country,
            countryCode: code,
            region: reply.region ?? "",
            city: reply.city ?? "",
            isp: "",
            organization: reply.org ?? "",
            asn: reply.asn ?? "",
            timezone: reply.timezone ?? "",
            utcOffset: offset,
            latitude: reply.latitude,
            longitude: reply.longitude,
            flagEmoji: IPGeoInfo.flag(for: code),
            source: "ipapi.co",
            specialRange: nil,
            tags: []
        )
    }
}

@MainActor @Observable
final class IPLookupFlow {
    private let service: IPLookupService
    private let localProvider: @Sendable () -> [LocalIPAddress]
    private let board: NSPasteboard
    private(set) var localAddresses: [LocalIPAddress] = []
    private(set) var info: IPGeoInfo?
    private(set) var loading = false
    private(set) var error = ""
    private(set) var validationHint = ""
    private(set) var waitingForCompleteInput = false
    private(set) var copied = ""
    private var currentQuery = IPAddressInput.Parsed.empty
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var copyReset: Task<Void, Never>?

    init(service: IPLookupService = .shared,
         localProvider: @escaping @Sendable () -> [LocalIPAddress] = LocalNetworkInspector.addresses,
         board: NSPasteboard = .general) {
        self.service = service
        self.localProvider = localProvider
        self.board = board
    }

    var primaryLocalIP: LocalIPAddress? { localAddresses.first }

    func refreshLocal() {
        localAddresses = localProvider()
    }

    func updateInline(_ raw: String, immediate: Bool = false) {
        update(IPAddressInput.parse(raw), immediate: immediate)
    }

    private func update(_ query: IPAddressInput.Parsed, immediate: Bool) {
        if currentQuery != query {
            reset()
            currentQuery = query
        }
        refreshLocal()
        validationHint = ""
        error = ""

        switch query {
        case .empty:
            startLookup(target: nil, forceRefresh: immediate)
        case .valid(let canonical, let isIPv6, let special):
            if let special {
                info = .localSpecial(ip: canonical, isIPv6: isIPv6, range: special)
            } else {
                startLookup(target: canonical, forceRefresh: immediate)
            }
        case .invalid(let text):
            if immediate {
                waitingForCompleteInput = false
                validationHint = "「\(text)」不是有效的 IPv4 或 IPv6 地址，请检查输入。"
            } else {
                waitingForCompleteInput = true
            }
        }
    }

    func submit(_ raw: String) {
        updateInline(raw, immediate: true)
    }

    func refresh() {
        update(currentQuery, immediate: true)
    }

    func cancel() {
        task?.cancel()
        task = nil
        loading = false
        waitingForCompleteInput = false
        validationHint = ""
    }

    func reset() {
        cancel()
        copyReset?.cancel()
        copyReset = nil
        currentQuery = .empty
        info = nil
        error = ""
        copied = ""
    }

    @discardableResult
    func copy(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        board.clearContents()
        let ok = board.setString(value, forType: .string)
        if ok {
            copied = value
            copyReset?.cancel()
            copyReset = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1.8)) } catch { return }
                if !Task.isCancelled, self?.copied == value { self?.copied = "" }
            }
        } else {
            NSSound.beep()
        }
        return ok
    }

    @discardableResult
    func copySummary() -> Bool {
        guard let info else { return false }
        return copy(info.summary)
    }

    private func startLookup(target: String?, forceRefresh: Bool) {
        if !forceRefresh, info != nil || task != nil { return }
        task?.cancel()
        loading = true
        task = Task { [weak self, service] in
            if !forceRefresh {
                do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            do {
                let result = try await service.lookup(target: target, forceRefresh: forceRefresh)
                guard !Task.isCancelled, let self else { return }
                self.info = result
                self.error = ""
                self.loading = false
                self.task = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.error = error.localizedDescription
                self.loading = false
                self.task = nil
            }
        }
    }
}
