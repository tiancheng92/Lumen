import AppKit
import Foundation
import Network
import os

struct WHOISTarget: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case domain
        case ip
    }

    let query: String
    let kind: Kind

    static func parse(_ raw: String) throws -> WHOISTarget {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw LumenError("请输入域名或公网 IP，例如 apple.com 或 1.1.1.1。")
        }
        if let schemeRange = text.range(of: "://") {
            let scheme = text[..<schemeRange.lowerBound].lowercased()
            guard scheme == "https" || scheme == "http" || scheme == "whois" else {
                throw LumenError("仅支持域名、公网 IP 或 http(s):// 链接。")
            }
            text = String(text[schemeRange.upperBound...])
        }
        if let slash = text.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            text = String(text[..<slash])
        }
        if let at = text.lastIndex(of: "@") {
            text = String(text[text.index(after: at)...])
        }
        if text.hasPrefix("["), let closing = text.firstIndex(of: "]") {
            text = String(text[text.index(after: text.startIndex)..<closing])
        } else if case .valid = IPAddressInput.parse(text) {
            // Keep bare IPv4 or IPv6 literal intact.
        } else if let colon = text.lastIndex(of: ":"), text[..<colon].firstIndex(of: ":") == nil {
            let portPart = text[text.index(after: colon)...]
            if !portPart.isEmpty && portPart.allSatisfy(\.isNumber) {
                text = String(text[..<colon])
            }
        }

        let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        guard !cleaned.isEmpty, cleaned.utf8.count <= 253 else {
            throw LumenError("域名或 IP 地址格式无效。")
        }

        if case .valid(let canonical, _, let special) = IPAddressInput.parse(cleaned) {
            if special != nil {
                throw LumenError("「\(canonical)」属于本地或保留 IP 地址，无公网 WHOIS 注册信息。")
            }
            return WHOISTarget(query: canonical, kind: .ip)
        }

        var domain = cleaned
        let labels = domain.split(separator: ".")
        if labels.count >= 3 && labels.first == "www" {
            domain = labels.dropFirst().joined(separator: ".")
        }
        guard TLSTarget.isValidHostname(domain) else {
            throw LumenError("「\(domain)」不是有效的域名或公网 IP 地址。")
        }
        return WHOISTarget(query: domain, kind: .domain)
    }

    var tld: String? {
        guard kind == .domain else { return nil }
        return query.split(separator: ".").last.map(String.init)
    }
}

struct WHOISResult: Equatable, Sendable {
    let target: WHOISTarget
    let servers: [String]
    let latencyMs: Int
    let notFound: Bool
    let domainName: String
    let registrar: String
    let registrarURL: String
    let createdRaw: String
    let createdDate: Date?
    let updatedRaw: String
    let updatedDate: Date?
    let expiryRaw: String
    let expiryDate: Date?
    let statuses: [String]
    let nameServers: [String]
    let dnssec: String
    let registrantOrg: String
    let registrantCountry: String
    let abuseEmail: String
    // IP WHOIS fields
    let networkName: String
    let networkRange: String
    let cidr: String
    let description: String
    let referralNote: String?
    let rawText: String
    let inspectedAt: Date

    var isDomain: Bool { target.kind == .domain }

    var hasStructuredRecord: Bool {
        !registrar.isEmpty || !createdRaw.isEmpty || !expiryRaw.isEmpty
            || !nameServers.isEmpty || !networkName.isEmpty || !networkRange.isEmpty || !cidr.isEmpty
    }

    var daysRemaining: Int? {
        guard let expiryDate else { return nil }
        return Int(floor(expiryDate.timeIntervalSince(inspectedAt) / 86_400))
    }

    var isExpired: Bool {
        guard let expiryDate else { return false }
        return expiryDate <= inspectedAt
    }

    var statusBadge: String {
        if notFound { return "未注册 / 未找到记录" }
        if !hasStructuredRecord { return "无结构化记录 / 可能受限" }
        if !isDomain { return "公网 IP 分配记录" }
        if isExpired {
            if let days = daysRemaining { return "已过期 \(abs(days)) 天" }
            return "域名已过期"
        }
        if let days = daysRemaining, days <= 30 {
            return "即将到期 · 剩 \(max(0, days)) 天"
        }
        if let days = daysRemaining {
            return "已注册 · 剩余 \(days) 天"
        }
        return "已注册"
    }

    var displayTitle: String {
        if !domainName.isEmpty { return domainName }
        if !networkName.isEmpty { return "\(target.query) (\(networkName))" }
        return target.query
    }

    var summary: String {
        var lines = ["目标：\(target.query)"]
        lines.append("状态：\(statusBadge)")
        if !servers.isEmpty { lines.append("服务器：\(servers.joined(separator: " → "))") }
        if isDomain {
            if !registrar.isEmpty { lines.append("注册商：\(registrar)") }
            if !createdDisplay.isEmpty { lines.append("注册时间：\(createdDisplay)") }
            if !updatedDisplay.isEmpty { lines.append("更新时间：\(updatedDisplay)") }
            if !expiryDisplay.isEmpty { lines.append("到期时间：\(expiryDisplay)") }
            if !registrantOrg.isEmpty { lines.append("组织：\(registrantOrg)") }
            if !registrantCountry.isEmpty { lines.append("国家/地区：\(registrantCountry)") }
            if !dnssec.isEmpty { lines.append("DNSSEC：\(dnssec)") }
            if !statuses.isEmpty { lines.append("状态标记：\(statuses.joined(separator: ", "))") }
            if !nameServers.isEmpty { lines.append("NS：\(nameServers.joined(separator: ", "))") }
            if !abuseEmail.isEmpty { lines.append("滥用举报邮箱：\(abuseEmail)") }
        } else {
            if !networkName.isEmpty { lines.append("网络名称：\(networkName)") }
            if !networkRange.isEmpty { lines.append("地址段：\(networkRange)") }
            if !cidr.isEmpty { lines.append("CIDR：\(cidr)") }
            if !registrantOrg.isEmpty { lines.append("组织：\(registrantOrg)") }
            if !registrantCountry.isEmpty { lines.append("国家/地区：\(registrantCountry)") }
            if !description.isEmpty { lines.append("描述：\(description)") }
            if !createdDisplay.isEmpty { lines.append("分配时间：\(createdDisplay)") }
            if !updatedDisplay.isEmpty { lines.append("更新时间：\(updatedDisplay)") }
        }
        return lines.joined(separator: "\n")
    }

    var createdDisplay: String {
        createdDate.map(Self.formatDate) ?? createdRaw
    }

    var updatedDisplay: String {
        updatedDate.map(Self.formatDate) ?? updatedRaw
    }

    var expiryDisplay: String {
        if let expiryDate {
            let base = Self.formatDate(expiryDate)
            if let days = daysRemaining {
                return days < 0 ? "\(base)（已过期 \(abs(days)) 天）" : "\(base)（剩 \(days) 天）"
            }
            return base
        }
        return expiryRaw
    }

    static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

enum WHOISParser {
    static let tldServers: [String: String] = [
        "com": "whois.verisign-grs.com",
        "net": "whois.verisign-grs.com",
        "org": "whois.pir.org",
        "cn": "whois.cnnic.cn",
        "io": "whois.nic.io",
        "dev": "whois.nic.google",
        "app": "whois.nic.google",
        "page": "whois.nic.google",
        "ai": "whois.nic.ai",
        "co": "whois.registry.co",
        "me": "whois.nic.me",
        "jp": "whois.jprs.jp",
        "uk": "whois.nic.uk",
        "de": "whois.denic.de",
        "fr": "whois.nic.fr",
        "hk": "whois.hkirc.hk",
        "tw": "whois.twnic.net.tw",
        "sg": "whois.sgnic.sg",
        "kr": "whois.kr",
        "au": "whois.auda.org.au",
        "ca": "whois.cira.ca",
        "eu": "whois.eu",
        "nl": "whois.domain-registry.nl",
        "ch": "whois.nic.ch",
        "se": "whois.iis.se",
        "ru": "whois.tcinet.ru",
        "in": "whois.nixiregistry.in",
        "br": "whois.registro.br",
        "edu": "whois.educause.edu",
        "gov": "whois.dotgov.gov",
        "info": "whois.nic.info",
        "biz": "whois.nic.biz",
        "xyz": "whois.nic.xyz",
        "top": "whois.nic.top",
        "cc": "whois.nic.cc",
        "tv": "whois.nic.tv",
        "cloud": "whois.nic.cloud",
        "sh": "whois.nic.sh",
        "gg": "whois.gg",
        "so": "whois.nic.so",
        "to": "whois.tonic.to",
        "pro": "whois.nic.pro",
        "tech": "whois.nic.tech",
        "site": "whois.nic.site",
        "online": "whois.nic.online",
        "store": "whois.nic.store",
        "run": "whois.nic.run"
    ]

    static func initialServer(for target: WHOISTarget) -> String {
        if let tld = target.tld, let server = tldServers[tld] {
            return server
        }
        return "whois.iana.org"
    }

    static func wireQuery(for target: WHOISTarget, server: String) -> String {
        let lower = server.lowercased()
        if lower == "whois.verisign-grs.com" {
            return "domain \(target.query)\r\n"
        }
        if lower == "whois.denic.de" {
            return "-T dn,ace \(target.query)\r\n"
        }
        if lower == "whois.jprs.jp" {
            return "\(target.query)/e\r\n"
        }
        if lower == "whois.arin.net" && target.kind == .ip {
            return "n + \(target.query)\r\n"
        }
        return "\(target.query)\r\n"
    }

    static func extractReferral(from raw: String, visited: Set<String>) -> String? {
        let lines = raw.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("%"), !trimmed.hasPrefix("#") else { continue }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let rawValue = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !rawValue.isEmpty else { continue }
            guard key == "registrar whois server" || key == "refer" || key == "whois" || key == "referralserver" else {
                continue
            }
            if let host = sanitizeReferralHost(rawValue), !visited.contains(host) {
                return host
            }
        }
        return nil
    }

    static func sanitizeReferralHost(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("rwhois://") { return nil }
        if value.hasPrefix("whois://") {
            value = String(value.dropFirst("whois://".count))
        } else if value.hasPrefix("http://") || value.hasPrefix("https://") {
            return nil
        }
        if let slash = value.firstIndex(of: "/") {
            value = String(value[..<slash])
        }
        if let colon = value.firstIndex(of: ":") {
            let portText = value[value.index(after: colon)...]
            guard portText == "43" else { return nil }
            value = String(value[..<colon])
        }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard TLSTarget.isValidHostname(value) else { return nil }
        if value == "localhost" || value.hasSuffix(".local") || value.hasSuffix(".internal") || value.hasSuffix(".localhost") {
            return nil
        }
        if case .valid = IPAddressInput.parse(value) { return nil }
        return value
    }

    static func parse(
        target: WHOISTarget,
        responses: [(server: String, raw: String)],
        latencyMs: Int,
        referralNote: String? = nil,
        now: Date = Date()
    ) -> WHOISResult {
        var domainName = ""
        var registrar = ""
        var registrarURL = ""
        var createdRaw = ""
        var createdDate: Date?
        var updatedRaw = ""
        var updatedDate: Date?
        var expiryRaw = ""
        var expiryDate: Date?
        var statuses: [String] = []
        var seenStatuses = Set<String>()
        var nameServers: [String] = []
        var seenNS = Set<String>()
        var dnssec = ""
        var registrantOrg = ""
        var registrantCountry = ""
        var abuseEmail = ""
        var networkName = ""
        var networkRange = ""
        var cidr = ""
        var descriptions: [String] = []
        var seenDesc = Set<String>()

        // Parse responses in order; later registrar responses fill gaps without erasing registry dates/statuses.
        for (_, raw) in responses {
            for line in raw.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("%"), !trimmed.hasPrefix("#"), !trimmed.hasPrefix(">>>") else {
                    continue
                }
                // Handle JPRS bracket style: [Domain Name] EXAMPLE.JP
                let pair: (String, String)?
                if trimmed.hasPrefix("["), let end = trimmed.firstIndex(of: "]") {
                    let k = trimmed[trimmed.index(after: trimmed.startIndex)..<end]
                        .trimmingCharacters(in: .whitespaces).lowercased()
                    let v = trimmed[trimmed.index(after: end)...].trimmingCharacters(in: .whitespaces)
                    pair = v.isEmpty ? nil : (k, v)
                } else if let colon = trimmed.firstIndex(of: ":") {
                    let k = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    pair = v.isEmpty ? nil : (k, v)
                } else {
                    pair = nil
                }
                guard let (key, value) = pair else { continue }

                switch key {
                case "domain name", "domain":
                    if domainName.isEmpty { domainName = value.lowercased() }
                case "registrar", "sponsoring registrar", "registrar name":
                    if registrar.isEmpty { registrar = value }
                case "registrar url":
                    if registrarURL.isEmpty { registrarURL = value }
                case "creation date", "created on", "created", "registration time", "registered on",
                     "registered", "domain registration date", "created date", "regdate":
                    if createdRaw.isEmpty {
                        createdRaw = value
                        createdDate = parseDate(value)
                    }
                case "updated date", "last updated on", "last updated", "last modified", "last-modified",
                     "updated", "changed", "domain last updated date":
                    if updatedRaw.isEmpty {
                        updatedRaw = value
                        updatedDate = parseDate(value)
                    }
                case "registry expiry date", "registrar registration expiration date",
                     "expiration time", "expiration date", "expiry date", "expires on",
                     "paid-till", "registry expiration date", "domain expiration date":
                    if expiryRaw.isEmpty {
                        expiryRaw = value
                        expiryDate = parseDate(value)
                    }
                case "domain status", "status":
                    let clean = cleanStatus(value)
                    if !clean.isEmpty, seenStatuses.insert(clean.lowercased()).inserted {
                        statuses.append(clean)
                    }
                case "name server", "nserver", "nameserver", "dns":
                    let host = value.split(whereSeparator: \.isWhitespace).first
                        .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() } ?? ""
                    if !host.isEmpty, seenNS.insert(host).inserted {
                        nameServers.append(host)
                    }
                case "dnssec":
                    if dnssec.isEmpty { dnssec = value }
                case "registrant organization", "orgname", "org-name", "organization", "registrant", "owner":
                    if registrantOrg.isEmpty, !isRedacted(value) { registrantOrg = value }
                case "registrant country", "country":
                    if registrantCountry.isEmpty, !isRedacted(value) { registrantCountry = value.uppercased() }
                case "registrar abuse contact email", "abuse-mailbox":
                    if abuseEmail.isEmpty { abuseEmail = value }
                case "netname":
                    if networkName.isEmpty { networkName = value }
                case "netrange", "inetnum", "inet6num":
                    if networkRange.isEmpty { networkRange = value }
                case "cidr", "route", "route6":
                    if cidr.isEmpty { cidr = value }
                case "descr", "comment":
                    if descriptions.count < 3, !value.isEmpty, seenDesc.insert(value).inserted {
                        descriptions.append(value)
                    }
                default:
                    break
                }
            }
        }

        let combinedRaw: String
        if responses.count <= 1 {
            combinedRaw = (responses.first?.raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            combinedRaw = responses.map { "=== \($0.server) ===\n\($0.raw.trimmingCharacters(in: .whitespacesAndNewlines))" }
                .joined(separator: "\n\n")
        }

        let hasStructuredRecord = !registrar.isEmpty || !createdRaw.isEmpty || !expiryRaw.isEmpty
            || !nameServers.isEmpty || !networkName.isEmpty || !networkRange.isEmpty || !cidr.isEmpty
        let notFound = !hasStructuredRecord && detectNotFound(in: combinedRaw)

        return WHOISResult(
            target: target,
            servers: responses.map(\.server),
            latencyMs: latencyMs,
            notFound: notFound,
            domainName: domainName,
            registrar: registrar,
            registrarURL: registrarURL,
            createdRaw: createdRaw,
            createdDate: createdDate,
            updatedRaw: updatedRaw,
            updatedDate: updatedDate,
            expiryRaw: expiryRaw,
            expiryDate: expiryDate,
            statuses: statuses,
            nameServers: nameServers,
            dnssec: dnssec,
            registrantOrg: registrantOrg,
            registrantCountry: registrantCountry,
            abuseEmail: abuseEmail,
            networkName: networkName,
            networkRange: networkRange,
            cidr: cidr,
            description: descriptions.joined(separator: " · "),
            referralNote: referralNote,
            rawText: combinedRaw,
            inspectedAt: now
        )
    }

    static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFrac.date(from: trimmed) { return d }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) { return d }

        let formats = [
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd'T'HH:mm:ssXXXXX",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm:ss 'UTC'",
            "yyyy-MM-dd HH:mm:ssZ",
            "yyyy-MM-dd",
            "yyyy/MM/dd",
            "yyyy.MM.dd",
            "dd-MMM-yyyy",
            "dd-MMM-yyyy HH:mm:ss 'UTC'",
            "yyyyMMdd"
        ]
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        let head = trimmed.split(separator: "(").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? trimmed
        for format in formats {
            formatter.dateFormat = format
            if let d = formatter.date(from: head) { return d }
        }
        return nil
    }

    private static func cleanStatus(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: "http://", options: .caseInsensitive)
            ?? trimmed.range(of: "https://", options: .caseInsensitive) {
            trimmed = String(trimmed[..<range.lowerBound])
        }
        return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: " \t,;()"))
    }

    private static func isRedacted(_ value: String) -> Bool {
        let lower = value.lowercased()
        return lower.contains("redacted") || lower == "data protected" || lower == "statutory masking enabled"
    }

    private static func detectNotFound(in raw: String) -> Bool {
        let lower = raw.lowercased()
        let markers = [
            "no match for",
            "not found",
            "no entries found",
            "no data found",
            "domain not found",
            "status: free",
            "status: available",
            "the queried object does not exist",
            "object does not exist",
            "no object found",
            "returned 0 objects",
            "nothing found",
            "no matching record",
            "is free",
            "no such domain"
        ]
        return markers.contains { lower.contains($0) }
    }
}

final class WHOISService: Sendable {
    static let shared = WHOISService()
    private static let maxResponseBytes = 256 * 1024

    func lookup(_ raw: String) async throws -> WHOISResult {
        let target = try WHOISTarget.parse(raw)
        return try await lookup(target: target)
    }

    func lookup(target: WHOISTarget) async throws -> WHOISResult {
        let startedAt = CFAbsoluteTimeGetCurrent()
        var currentServer = WHOISParser.initialServer(for: target)
        var visited = Set<String>()
        var responses: [(server: String, raw: String)] = []
        var referralNote: String?

        // At most 3 hops: e.g. IANA -> Registry -> Registrar.
        for hop in 0..<3 {
            try Task.checkCancellation()
            guard visited.insert(currentServer).inserted else { break }
            let queryText = WHOISParser.wireQuery(for: target, server: currentServer)
            let timeout = hop == 0 ? 8.0 : 6.0
            do {
                let text = try await queryServer(host: currentServer, query: queryText, timeoutSeconds: timeout)
                try Task.checkCancellation()
                let isIANADiscovery = currentServer == "whois.iana.org"
                if !isIANADiscovery {
                    responses.append((server: currentServer, raw: text))
                }
                if let next = WHOISParser.extractReferral(from: text, visited: visited) {
                    currentServer = next
                    continue
                }
                if isIANADiscovery && responses.isEmpty {
                    responses.append((server: currentServer, raw: text))
                }
                break
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // If we already have the authoritative registry record, degrade gracefully on registrar timeout/block.
                if !responses.isEmpty {
                    referralNote = "注册商服务器（\(currentServer)）未响应，当前仅展示注册局记录。"
                    break
                }
                throw error
            }
        }

        guard !responses.isEmpty else {
            throw LumenError("未从 WHOIS 服务器获取到任何记录。")
        }
        let latencyMs = max(1, Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000))
        return WHOISParser.parse(target: target, responses: responses, latencyMs: latencyMs, referralNote: referralNote)
    }

    private struct StreamState: Sendable {
        var finished = false
        var cancelled = false
        var buffer = Data()
        var timeoutTask: Task<Void, Never>?
        var continuation: CheckedContinuation<String, any Error>?
    }

    private func queryServer(host: String, query: String, timeoutSeconds: Double) async throws -> String {
        guard let port = NWEndpoint.Port(rawValue: 43) else {
            throw LumenError("无效的 WHOIS 端口。")
        }
        let queue = DispatchQueue(label: "local.lumen.whois", qos: .userInitiated)
        let state = OSAllocatedUnfairLock(initialState: StreamState())
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = max(2, Int(ceil(timeoutSeconds)))
        let parameters = NWParameters(tls: nil, tcp: tcp)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        let payload = Data(query.utf8)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
                @Sendable func finish(_ outcome: Result<String, any Error>) {
                    let cont = state.withLock { box -> CheckedContinuation<String, any Error>? in
                        guard !box.finished else { return nil }
                        box.finished = true
                        box.timeoutTask?.cancel()
                        box.timeoutTask = nil
                        let c = box.continuation
                        box.continuation = nil
                        return c
                    }
                    guard let cont else { return }
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    cont.resume(with: outcome)
                }

                let alreadyCancelled = state.withLock { box -> Bool in
                    if box.cancelled || box.finished || Task.isCancelled {
                        box.finished = true
                        box.cancelled = true
                        return true
                    }
                    box.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    connection.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }

                @Sendable func decodeBuffer() -> String {
                    let data = state.withLock { $0.buffer }
                    return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                }

                @Sendable func receiveNext() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
                        var reachedCap = false
                        if let data, !data.isEmpty {
                            reachedCap = state.withLock { box -> Bool in
                                let remaining = Self.maxResponseBytes - box.buffer.count
                                if remaining > 0 {
                                    box.buffer.append(data.prefix(remaining))
                                }
                                return box.buffer.count >= Self.maxResponseBytes
                            }
                        }
                        if isComplete || reachedCap {
                            let text = decodeBuffer()
                            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                finish(.failure(LumenError("WHOIS 服务器返回了空响应，可能受到频控或不支持该查询。")))
                            } else {
                                finish(.success(text))
                            }
                            return
                        }
                        if let error {
                            let existing = decodeBuffer()
                            if !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                finish(.success(existing))
                            } else {
                                LumenLog.network.error("WHOIS receive failed, code \(error.errorCode)")
                                finish(.failure(LumenError("读取 WHOIS 响应失败。")))
                            }
                            return
                        }
                        receiveNext()
                    }
                }

                let timeout = Task {
                    try? await Task.sleep(for: .seconds(timeoutSeconds))
                    guard !Task.isCancelled else { return }
                    let existing = decodeBuffer()
                    if !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        finish(.success(existing))
                    } else {
                        LumenLog.network.error("WHOIS query timed out")
                        finish(.failure(LumenError("WHOIS 查询超时，目标服务器无响应或网络限制了 43 端口。")))
                    }
                }
                let cancelTimeoutImmediately = state.withLock { box -> Bool in
                    if box.finished || box.cancelled { return true }
                    box.timeoutTask = timeout
                    return false
                }
                if cancelTimeoutImmediately {
                    timeout.cancel()
                    return
                }

                connection.stateUpdateHandler = { newState in
                    switch newState {
                    case .ready:
                        connection.send(content: payload, completion: .contentProcessed { error in
                            if let error {
                                LumenLog.network.error("WHOIS send failed, code \(error.errorCode)")
                                finish(.failure(LumenError("发送 WHOIS 请求失败。")))
                                return
                            }
                            receiveNext()
                        })
                    case .waiting(let error):
                        if case .dns = error {
                            LumenLog.network.error("WHOIS DNS failed, code \(error.errorCode)")
                            finish(.failure(LumenError("无法解析 WHOIS 服务器地址，请检查网络连接。")))
                        } else if case .posix(let code) = error,
                                  code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH {
                            LumenLog.network.error("WHOIS connection unreachable, code \(code.rawValue)")
                            finish(.failure(LumenError("无法连接 WHOIS 服务器（43 端口可能被网络拦截或服务器不可达）。")))
                        }
                    case .failed(let error):
                        let existing = decodeBuffer()
                        if !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            finish(.success(existing))
                        } else {
                            LumenLog.network.error("WHOIS connection failed, code \(error.errorCode)")
                            finish(.failure(LumenError("连接 WHOIS 服务器失败，请检查网络或稍后重试。")))
                        }
                    case .cancelled:
                        finish(.failure(CancellationError()))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            let cont = state.withLock { box -> CheckedContinuation<String, any Error>? in
                box.cancelled = true
                guard !box.finished else { return nil }
                box.finished = true
                box.timeoutTask?.cancel()
                box.timeoutTask = nil
                let c = box.continuation
                box.continuation = nil
                return c
            }
            connection.stateUpdateHandler = nil
            connection.cancel()
            cont?.resume(throwing: CancellationError())
        }
    }
}

@MainActor @Observable
final class WHOISFlow {
    private let service: WHOISService
    private let board: NSPasteboard
    private(set) var result: WHOISResult?
    private(set) var loading = false
    private(set) var error = ""
    private(set) var copied = ""
    private var lastQuery = ""
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var copyReset: Task<Void, Never>?

    init(service: WHOISService = .shared, board: NSPasteboard = .general) {
        self.service = service
        self.board = board
    }

    func lookup(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cancel()
            result = nil
            error = ""
            lastQuery = ""
            return
        }
        lastQuery = trimmed
        task?.cancel()
        loading = true
        error = ""
        task = Task { [weak self, service] in
            do {
                let lookedUp = try await service.lookup(trimmed)
                guard !Task.isCancelled, let self else { return }
                self.result = lookedUp
                self.error = ""
                self.loading = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.error = error.localizedDescription
                self.loading = false
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        loading = false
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
        guard let result else { return false }
        return copy(result.summary)
    }
}
