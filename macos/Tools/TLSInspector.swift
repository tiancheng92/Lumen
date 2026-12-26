import AppKit
import CryptoKit
import Foundation
import Network
import os
import Security

struct TLSTarget: Equatable, Sendable {
    let host: String
    let port: UInt16
    let isIPAddress: Bool

    var displayAddress: String {
        if isIPAddress && host.contains(":") {
            return port == 443 ? "[\(host)]" : "[\(host)]:\(port)"
        }
        return port == 443 ? host : "\(host):\(port)"
    }

    static func parse(_ raw: String) throws -> TLSTarget {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw LumenError("请输入域名或主机地址，例如 apple.com 或 example.com:8443。")
        }
        if let schemeRange = text.range(of: "://") {
            let scheme = text[..<schemeRange.lowerBound].lowercased()
            guard scheme == "https" || scheme == "http" || scheme == "tls" || scheme == "ssl" else {
                throw LumenError("仅支持域名、主机地址或 http(s):// 链接。")
            }
            text = String(text[schemeRange.upperBound...])
        }
        // Strip userinfo if pasted from a URL (without leaking it back in errors).
        if let slash = text.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            text = String(text[..<slash])
        }
        if let at = text.lastIndex(of: "@") {
            text = String(text[text.index(after: at)...])
        }
        guard !text.isEmpty else {
            throw LumenError("无法识别有效的主机地址。")
        }

        let host: String
        var port: UInt16 = 443

        if text.hasPrefix("[") {
            guard let closing = text.firstIndex(of: "]") else {
                throw LumenError("IPv6 地址缺少右括号 `]`。")
            }
            host = String(text[text.index(after: text.startIndex)..<closing])
            let remainder = text[text.index(after: closing)...]
            if !remainder.isEmpty {
                guard remainder.hasPrefix(":"),
                      let parsedPort = UInt16(remainder.dropFirst()), parsedPort > 0 else {
                    throw LumenError("端口号必须在 1 到 65535 之间。")
                }
                port = parsedPort
            }
        } else if let colon = text.lastIndex(of: ":"), text[..<colon].firstIndex(of: ":") == nil {
            host = String(text[..<colon])
            let portPart = text[text.index(after: colon)...]
            guard let parsedPort = UInt16(portPart), parsedPort > 0 else {
                throw LumenError("端口号必须在 1 到 65535 之间。")
            }
            port = parsedPort
        } else if case .valid(let canonical, _, _) = IPAddressInput.parse(text) {
            host = canonical
        } else {
            host = text
        }

        let trimmedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        guard !trimmedHost.isEmpty, trimmedHost.utf8.count <= 253 else {
            throw LumenError("主机名无效或过长。")
        }

        if case .valid(let canonical, _, _) = IPAddressInput.parse(trimmedHost) {
            return TLSTarget(host: canonical, port: port, isIPAddress: true)
        }

        guard isValidHostname(trimmedHost) else {
            throw LumenError("「\(trimmedHost)」不是有效的域名或 IP 地址。")
        }
        return TLSTarget(host: trimmedHost, port: port, isIPAddress: false)
    }

    static func isValidHostname(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, label.utf8.count <= 63 else { return false }
            guard !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            for scalar in label.unicodeScalars {
                let ascii = scalar.value
                let valid = (ascii >= 48 && ascii <= 57) // 0-9
                    || (ascii >= 97 && ascii <= 122) // a-z
                    || ascii == 45 // -
                    || ascii == 95 // _ (occasional internal/wildcard labels)
                if !valid { return false }
            }
        }
        return true
    }
}

struct TLSCertificateSummary: Identifiable, Equatable, Sendable {
    let index: Int
    let commonName: String
    let organization: String
    let issuerName: String
    let issuerOrganization: String
    let notBefore: Date?
    let notAfter: Date?
    let serialNumber: String
    let keyDescription: String
    let sha256Fingerprint: String
    let sanDNS: [String]
    let sanIP: [String]

    var id: String { "\(index)-\(sha256Fingerprint)" }

    var issuerDisplay: String {
        if !issuerOrganization.isEmpty && !issuerName.isEmpty && issuerOrganization != issuerName {
            return "\(issuerName) (\(issuerOrganization))"
        }
        return !issuerName.isEmpty ? issuerName : issuerOrganization
    }

    var allSANs: [String] { sanDNS + sanIP }

    func daysRemaining(from now: Date = Date()) -> Int? {
        guard let notAfter else { return nil }
        return Int(floor(notAfter.timeIntervalSince(now) / 86_400))
    }

    func isExpired(at now: Date = Date()) -> Bool {
        guard let notAfter else { return false }
        return notAfter <= now
    }

    func isNotYetValid(at now: Date = Date()) -> Bool {
        guard let notBefore else { return false }
        return notBefore > now
    }
}

struct TLSInspectionResult: Equatable, Sendable {
    enum Health: Equatable, Sendable {
        case healthy
        case expiringSoon
        case untrusted
        case expired
    }

    let target: TLSTarget
    let protocolVersion: String
    let cipherSuite: String
    let latencyMs: Int
    let trusted: Bool
    let trustError: String?
    let chain: [TLSCertificateSummary]
    let inspectedAt: Date

    var leaf: TLSCertificateSummary? { chain.first }
    var daysRemaining: Int? { leaf?.daysRemaining(from: inspectedAt) }
    var isExpired: Bool { leaf?.isExpired(at: inspectedAt) ?? false }
    var isNotYetValid: Bool { leaf?.isNotYetValid(at: inspectedAt) ?? false }

    var health: Health {
        if isExpired || isNotYetValid { return .expired }
        if !trusted { return .untrusted }
        if let days = daysRemaining, days <= 30 { return .expiringSoon }
        return .healthy
    }

    var statusLabel: String {
        if isExpired {
            if let days = daysRemaining {
                return "已过期 \(abs(days)) 天"
            }
            return "证书已过期"
        }
        if isNotYetValid { return "证书尚未生效" }
        if !trusted { return "不受系统信任" }
        if let days = daysRemaining, days <= 30 {
            return "即将到期 · 剩余 \(max(0, days)) 天"
        }
        if let days = daysRemaining {
            return "系统受信任 · 剩余 \(days) 天"
        }
        return "系统受信任"
    }

    var summary: String {
        var lines = ["目标：\(target.displayAddress)"]
        lines.append("状态：\(statusLabel)")
        if !protocolVersion.isEmpty {
            let suitePart = cipherSuite.isEmpty ? "" : " (\(cipherSuite))"
            lines.append("协议：\(protocolVersion)\(suitePart)")
        }
        lines.append("握手耗时：\(latencyMs) ms")
        if let leaf {
            lines.append("主体：\(leaf.commonName)")
            if !leaf.issuerDisplay.isEmpty { lines.append("签发者：\(leaf.issuerDisplay)") }
            if let notBefore = leaf.notBefore { lines.append("生效时间：\(Self.formatDate(notBefore))") }
            if let notAfter = leaf.notAfter { lines.append("到期时间：\(Self.formatDate(notAfter))") }
            if !leaf.keyDescription.isEmpty { lines.append("公钥：\(leaf.keyDescription)") }
            if !leaf.sha256Fingerprint.isEmpty { lines.append("SHA-256：\(leaf.sha256Fingerprint)") }
            if !leaf.allSANs.isEmpty {
                let sample = leaf.allSANs.prefix(12).joined(separator: ", ")
                let extra = leaf.allSANs.count > 12 ? " 等共 \(leaf.allSANs.count) 项" : ""
                lines.append("SAN：\(sample)\(extra)")
            }
        }
        if let trustError, !trustError.isEmpty, !trusted {
            lines.append("校验详情：\(trustError)")
        }
        return lines.joined(separator: "\n")
    }

    static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

enum TLSCertificateParser {
    static func parse(_ cert: SecCertificate, index: Int) -> TLSCertificateSummary {
        let der = SecCertificateCopyData(cert) as Data
        let digest = SHA256.hash(data: der)
        let fingerprint = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
        let fallbackSummary = (SecCertificateCopySubjectSummary(cert) as String?) ?? ""

        let values = (SecCertificateCopyValues(cert, nil, nil) as? [CFString: Any]) ?? [:]
        let subject = extractDistinguishedName(values[kSecOIDX509V1SubjectName])
        let issuer = extractDistinguishedName(values[kSecOIDX509V1IssuerName])
        let notBefore = extractDate(values[kSecOIDX509V1ValidityNotBefore])
        let notAfter = extractDate(values[kSecOIDX509V1ValidityNotAfter])
        let serial = extractSerial(values[kSecOIDX509V1SerialNumber])
        let (sanDNS, sanIP) = extractSANs(values[kSecOIDSubjectAltName])
        let keyDescription = extractKeyDescription(cert)

        let cn = !subject.cn.isEmpty ? subject.cn : (!fallbackSummary.isEmpty ? fallbackSummary : subject.org)
        return TLSCertificateSummary(
            index: index,
            commonName: cn.isEmpty ? "(未知主体)" : cn,
            organization: subject.org,
            issuerName: issuer.cn,
            issuerOrganization: issuer.org,
            notBefore: notBefore,
            notAfter: notAfter,
            serialNumber: serial,
            keyDescription: keyDescription,
            sha256Fingerprint: fingerprint,
            sanDNS: sanDNS,
            sanIP: sanIP
        )
    }

    static func protocolVersionName(_ version: tls_protocol_version_t) -> String {
        switch version.rawValue {
        case 0x0304: "TLS 1.3"
        case 0x0303: "TLS 1.2"
        case 0x0302: "TLS 1.1"
        case 0x0301: "TLS 1.0"
        case 0xFEFD: "DTLS 1.2"
        case 0xFEFF: "DTLS 1.0"
        default:
            String(format: "TLS 0x%04X", version.rawValue)
        }
    }

    static func cipherSuiteName(_ suite: tls_ciphersuite_t) -> String {
        switch suite {
        case .AES_128_GCM_SHA256: "TLS_AES_128_GCM_SHA256"
        case .AES_256_GCM_SHA384: "TLS_AES_256_GCM_SHA384"
        case .CHACHA20_POLY1305_SHA256: "TLS_CHACHA20_POLY1305_SHA256"
        case .ECDHE_ECDSA_WITH_AES_128_GCM_SHA256: "ECDHE_ECDSA_AES_128_GCM_SHA256"
        case .ECDHE_ECDSA_WITH_AES_256_GCM_SHA384: "ECDHE_ECDSA_AES_256_GCM_SHA384"
        case .ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256: "ECDHE_ECDSA_CHACHA20_POLY1305"
        case .ECDHE_RSA_WITH_AES_128_GCM_SHA256: "ECDHE_RSA_AES_128_GCM_SHA256"
        case .ECDHE_RSA_WITH_AES_256_GCM_SHA384: "ECDHE_RSA_AES_256_GCM_SHA384"
        case .ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256: "ECDHE_RSA_CHACHA20_POLY1305"
        case .RSA_WITH_AES_128_GCM_SHA256: "RSA_AES_128_GCM_SHA256"
        case .RSA_WITH_AES_256_GCM_SHA384: "RSA_AES_256_GCM_SHA384"
        case .ECDHE_RSA_WITH_AES_128_CBC_SHA: "ECDHE_RSA_AES_128_CBC_SHA"
        case .ECDHE_RSA_WITH_AES_256_CBC_SHA: "ECDHE_RSA_AES_256_CBC_SHA"
        case .ECDHE_RSA_WITH_AES_128_CBC_SHA256: "ECDHE_RSA_AES_128_CBC_SHA256"
        case .ECDHE_RSA_WITH_AES_256_CBC_SHA384: "ECDHE_RSA_AES_256_CBC_SHA384"
        case .ECDHE_ECDSA_WITH_AES_128_CBC_SHA: "ECDHE_ECDSA_AES_128_CBC_SHA"
        case .ECDHE_ECDSA_WITH_AES_256_CBC_SHA: "ECDHE_ECDSA_AES_256_CBC_SHA"
        case .ECDHE_ECDSA_WITH_AES_128_CBC_SHA256: "ECDHE_ECDSA_AES_128_CBC_SHA256"
        case .ECDHE_ECDSA_WITH_AES_256_CBC_SHA384: "ECDHE_ECDSA_AES_256_CBC_SHA384"
        default:
            suite.rawValue == 0 ? "" : String(format: "0x%04X", suite.rawValue)
        }
    }

    private static func extractDistinguishedName(_ entry: Any?) -> (cn: String, org: String) {
        guard let dict = entry as? [CFString: Any],
              let items = dict[kSecPropertyKeyValue] as? [[CFString: Any]] else {
            return ("", "")
        }
        var cn = ""
        var org = ""
        for item in items {
            let label = (item[kSecPropertyKeyLabel] as? String) ?? ""
            let value = (item[kSecPropertyKeyValue] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !value.isEmpty else { continue }
            if (label == "2.5.4.3" || label == "CN") && cn.isEmpty {
                cn = value
            } else if (label == "2.5.4.10" || label == "O") && org.isEmpty {
                org = value
            }
        }
        return (cn, org)
    }

    private static func extractDate(_ entry: Any?) -> Date? {
        guard let dict = entry as? [CFString: Any], let raw = dict[kSecPropertyKeyValue] else { return nil }
        if let date = raw as? Date { return date }
        if let number = raw as? NSNumber {
            return Date(timeIntervalSinceReferenceDate: number.doubleValue)
        }
        return nil
    }

    private static func extractSerial(_ entry: Any?) -> String {
        guard let dict = entry as? [CFString: Any], let raw = dict[kSecPropertyKeyValue] else { return "" }
        if let string = raw as? String {
            return string.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let data = raw as? Data {
            return data.map { String(format: "%02X", $0) }.joined(separator: ":")
        }
        return ""
    }

    private static func extractSANs(_ entry: Any?) -> (dns: [String], ip: [String]) {
        guard let dict = entry as? [CFString: Any],
              let items = dict[kSecPropertyKeyValue] as? [[CFString: Any]] else {
            return ([], [])
        }
        var dns: [String] = []
        var ips: [String] = []
        var seenDNS = Set<String>()
        var seenIP = Set<String>()
        for item in items {
            let label = ((item[kSecPropertyKeyLabel] as? String) ?? "").lowercased()
            if label.contains("dns") {
                if let name = item[kSecPropertyKeyValue] as? String {
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, seenDNS.insert(trimmed).inserted {
                        dns.append(trimmed)
                    }
                }
            } else if label.contains("ip") {
                if let string = item[kSecPropertyKeyValue] as? String, !string.isEmpty {
                    if seenIP.insert(string).inserted { ips.append(string) }
                } else if let data = item[kSecPropertyKeyValue] as? Data, let formatted = formatIPData(data) {
                    if seenIP.insert(formatted).inserted { ips.append(formatted) }
                }
            }
        }
        return (dns, ips)
    }

    private static func formatIPData(_ data: Data) -> String? {
        if data.count == 4 {
            var addr = in_addr()
            _ = withUnsafeMutableBytes(of: &addr) { data.copyBytes(to: $0) }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil else { return nil }
            return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        if data.count == 16 {
            var addr = in6_addr()
            _ = withUnsafeMutableBytes(of: &addr) { data.copyBytes(to: $0) }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)) != nil else { return nil }
            return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }

    private static func extractKeyDescription(_ cert: SecCertificate) -> String {
        guard let key = SecCertificateCopyKey(cert),
              let attrs = SecKeyCopyAttributes(key) as? [CFString: Any] else {
            return ""
        }
        let bits = (attrs[kSecAttrKeySizeInBits] as? NSNumber)?.intValue ?? 0
        let type = attrs[kSecAttrKeyType] as? String ?? ""
        let alg: String
        if type == (kSecAttrKeyTypeRSA as String) {
            alg = "RSA"
        } else if type == (kSecAttrKeyTypeECSECPrimeRandom as String) || type == (kSecAttrKeyTypeEC as String) {
            alg = "ECDSA"
        } else {
            alg = "Public Key"
        }
        if alg == "ECDSA" {
            switch bits {
            case 256: return "ECDSA P-256"
            case 384: return "ECDSA P-384"
            case 521: return "ECDSA P-521"
            default: break
            }
        }
        return bits > 0 ? "\(alg) \(bits)-bit" : alg
    }
}

final class TLSInspectorService: Sendable {
    static let shared = TLSInspectorService()

    private struct CaptureState: Sendable {
        var finished = false
        var cancelled = false
        var verified = false
        var trusted = false
        var trustError: String?
        var protocolVersion = ""
        var cipherSuite = ""
        var chain: [TLSCertificateSummary] = []
        var timeoutTask: Task<Void, Never>?
        var continuation: CheckedContinuation<TLSInspectionResult, any Error>?
    }

    func inspect(_ raw: String, timeoutSeconds: Double = 8.0) async throws -> TLSInspectionResult {
        let target = try TLSTarget.parse(raw)
        return try await inspect(target: target, timeoutSeconds: timeoutSeconds)
    }

    func inspect(target: TLSTarget, timeoutSeconds: Double = 8.0) async throws -> TLSInspectionResult {
        guard let nwPort = NWEndpoint.Port(rawValue: target.port) else {
            throw LumenError("无效的端口号。")
        }
        let queue = DispatchQueue(label: "local.lumen.tls-inspector", qos: .userInitiated)
        let state = OSAllocatedUnfairLock(initialState: CaptureState())
        let startedAt = CFAbsoluteTimeGetCurrent()

        let tlsOptions = NWProtocolTLS.Options()
        let secOptions = tlsOptions.securityProtocolOptions
        if !target.isIPAddress {
            sec_protocol_options_set_tls_server_name(secOptions, target.host)
        }
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
        // Always perform a full handshake so verify_block runs on every inspection (never skip via session cache).
        sec_protocol_options_set_tls_resumption_enabled(secOptions, false)
        sec_protocol_options_set_tls_tickets_enabled(secOptions, false)

        sec_protocol_options_set_verify_block(secOptions, { secMetadata, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            var cfError: CFError?
            let trusted = SecTrustEvaluateWithError(trust, &cfError)
            let trustError = (cfError as Error?)?.localizedDescription
            let certs = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
            let summaries = certs.enumerated().map { TLSCertificateParser.parse($0.element, index: $0.offset) }
            let proto = TLSCertificateParser.protocolVersionName(
                sec_protocol_metadata_get_negotiated_tls_protocol_version(secMetadata)
            )
            let suite = TLSCertificateParser.cipherSuiteName(
                sec_protocol_metadata_get_negotiated_tls_ciphersuite(secMetadata)
            )
            state.withLock { box in
                box.verified = true
                box.trusted = trusted
                box.trustError = trustError
                box.protocolVersion = proto
                box.cipherSuite = suite
                box.chain = summaries
            }
            // Complete with true so expired/self-signed/mismatched certs still finish the handshake for inspection.
            complete(true)
        }, queue)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = max(2, Int(ceil(timeoutSeconds)))
        let parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: nwPort, using: parameters)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TLSInspectionResult, any Error>) in
                @Sendable func finish(_ outcome: Result<TLSInspectionResult, any Error>) {
                    let cont = state.withLock { box -> CheckedContinuation<TLSInspectionResult, any Error>? in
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

                let timeout = Task {
                    try? await Task.sleep(for: .seconds(timeoutSeconds))
                    guard !Task.isCancelled else { return }
                    LumenLog.network.error("TLS inspection timed out")
                    finish(.failure(LumenError("TLS 握手超时，请检查主机地址、端口或网络连通性。")))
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
                        let latencyMs = max(1, Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000))
                        let snapshot = state.withLock { $0 }
                        var proto = snapshot.protocolVersion
                        var suite = snapshot.cipherSuite
                        var chain = snapshot.chain
                        if let meta = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
                            let secMeta = meta.securityProtocolMetadata
                            if proto.isEmpty {
                                proto = TLSCertificateParser.protocolVersionName(
                                    sec_protocol_metadata_get_negotiated_tls_protocol_version(secMeta)
                                )
                            }
                            if suite.isEmpty {
                                suite = TLSCertificateParser.cipherSuiteName(
                                    sec_protocol_metadata_get_negotiated_tls_ciphersuite(secMeta)
                                )
                            }
                            if chain.isEmpty {
                                var collected: [SecCertificate] = []
                                sec_protocol_metadata_access_peer_certificate_chain(secMeta) { secCert in
                                    let cert = sec_certificate_copy_ref(secCert).takeRetainedValue()
                                    collected.append(cert)
                                }
                                chain = collected.enumerated().map {
                                    TLSCertificateParser.parse($0.element, index: $0.offset)
                                }
                            }
                        }
                        guard !chain.isEmpty else {
                            finish(.failure(LumenError("对方已完成连接，但未返回可解析的服务器证书。")))
                            return
                        }
                        let trusted = snapshot.verified && snapshot.trusted
                        let trustError = snapshot.verified ? snapshot.trustError : "未能执行系统证书信任校验"
                        let result = TLSInspectionResult(
                            target: target,
                            protocolVersion: proto,
                            cipherSuite: suite,
                            latencyMs: latencyMs,
                            trusted: trusted,
                            trustError: trustError,
                            chain: chain,
                            inspectedAt: Date()
                        )
                        finish(.success(result))

                    case .waiting(let error):
                        if let immediate = Self.immediateErrorMessage(error) {
                            LumenLog.network.error("TLS waiting error, code \(error.errorCode)")
                            finish(.failure(LumenError(immediate)))
                        }

                    case .failed(let error):
                        LumenLog.network.error("TLS inspection failed, code \(error.errorCode)")
                        finish(.failure(LumenError(Self.friendlyErrorMessage(error))))

                    case .cancelled:
                        finish(.failure(CancellationError()))

                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            let cont = state.withLock { box -> CheckedContinuation<TLSInspectionResult, any Error>? in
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

    private static func immediateErrorMessage(_ error: NWError) -> String? {
        switch error {
        case .dns:
            return "无法解析该域名，请检查拼写或 DNS 配置。"
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return "连接被拒绝，目标端口未开启 HTTPS/TLS 服务。"
            case .EHOSTUNREACH, .ENETUNREACH: return "目标主机或网络不可达。"
            case .ECONNRESET: return "连接被对端重置，可能不支持 TLS 握手。"
            default: return nil
            }
        default:
            return nil
        }
    }

    private static func friendlyErrorMessage(_ error: NWError) -> String {
        if let immediate = immediateErrorMessage(error) { return immediate }
        switch error {
        case .tls(let status):
            return "TLS 握手失败（状态码 \(status)），目标服务可能不支持 HTTPS 或协议版本不兼容。"
        case .posix(let code):
            if code == .ETIMEDOUT { return "连接超时，目标服务无响应。" }
            return "网络连接失败（错误码 \(code.rawValue)）。"
        default:
            return "无法建立 TLS 连接，请检查地址与端口。"
        }
    }
}

@MainActor @Observable
final class TLSInspectorFlow {
    private let service: TLSInspectorService
    private let board: NSPasteboard
    private(set) var result: TLSInspectionResult?
    private(set) var loading = false
    private(set) var error = ""
    private(set) var copied = ""
    private var lastQuery = ""
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var copyReset: Task<Void, Never>?

    init(service: TLSInspectorService = .shared, board: NSPasteboard = .general) {
        self.service = service
        self.board = board
    }

    func inspect(_ raw: String) {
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
                let inspected = try await service.inspect(trimmed)
                guard !Task.isCancelled, let self else { return }
                self.result = inspected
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

    func refresh() {
        guard !lastQuery.isEmpty else { return }
        inspect(lastQuery)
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
