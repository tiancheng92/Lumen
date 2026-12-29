import Foundation
import Security

func testDateTLSWhoisAnnotate() throws {
    testDateCalculator()
    testTLSInspector()
    testWHOISLookup()
    testScreenAnnotateModel()
    print("Date calculator, TLS inspector, WHOIS parser and ScreenAnnotate model OK")
}

private func testDateCalculator() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    cal.firstWeekday = 2
    // Fixed reference date: Friday 2026-12-25
    let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 10, minute: 0))!

    // Anchor offset
    let plus90 = DateCalculator.evaluate("今天 + 90天", now: now, calendar: cal)
    expectEqual(plus90?.output, "2027-03-25")
    expectEqual(plus90?.copyText, "2027-03-25")

    let minus2Weeks = DateCalculator.evaluate("2026-12-25 - 2周", now: now, calendar: cal)
    expectEqual(minus2Weeks?.output, "2026-12-11")

    // Workdays: 2026-12-25 is Friday. +1 workday -> Mon 2026-12-28. +5 workdays -> Fri 2027-01-01. +10 workdays -> Fri 2027-01-08.
    let workdays = DateCalculator.evaluate("今天 + 10个工作日", now: now, calendar: cal)
    expectEqual(workdays?.output, "2027-01-08")

    let relWorkdays = DateCalculator.evaluate("5个工作日后", now: now, calendar: cal)
    expectEqual(relWorkdays?.output, "2027-01-01")

    let relPastWorkdays = DateCalculator.evaluate("5个工作日前", now: now, calendar: cal)
    expectEqual(relPastWorkdays?.output, "2026-12-18")

    // Relative CN & EN
    expectEqual(DateCalculator.evaluate("100天后", now: now, calendar: cal)?.output, "2027-04-04")
    expectEqual(DateCalculator.evaluate("3周前", now: now, calendar: cal)?.output, "2026-12-04")
    expectEqual(DateCalculator.evaluate("in 14 days", now: now, calendar: cal)?.output, "2027-01-08")
    expectEqual(DateCalculator.evaluate("2 weeks ago", now: now, calendar: cal)?.output, "2026-12-11")

    // Countdown
    let untilNewYear = DateCalculator.evaluate("距离 2027-01-01", now: now, calendar: cal)
    expectEqual(untilNewYear?.output, "7 天")
    expectEqual(untilNewYear?.copyText, "7")

    let untilNextFri = DateCalculator.evaluate("距离下周五", now: now, calendar: cal)
    expectEqual(untilNextFri?.output, "7 天")

    // Span between two dates
    let span = DateCalculator.evaluate("2026-12-25 到 2027-01-04", now: now, calendar: cal)
    expectEqual(span?.output, "10 天")
    expectEqual(span?.copyText, "10")
    expectEqual(span?.from, "含 6 个工作日")
    expectEqual(span?.to, "1 周 3 天")

    // Weekday & week of year (including "是星期几"/"是周几", ISO 8601 week numbering, and "本周X")
    let wd = DateCalculator.evaluate("2026-12-25 星期几", now: now, calendar: cal)
    expectEqual(wd?.output, "星期五")
    expectEqual(DateCalculator.evaluate("2026-12-25 是星期几", now: now, calendar: cal)?.output, "星期五")
    expectEqual(DateCalculator.evaluate("明天是周几", now: now, calendar: cal)?.output, "星期六")
    let woy = DateCalculator.evaluate("今天第几周", now: now, calendar: cal)
    expectEqual(woy?.output, "第 52 周")
    expectEqual(woy?.copyText, "52")
    // 2027-01-01 (Friday) belongs to ISO week 53 of 2026; 2027-01-04 (Monday) is ISO week 1 of 2027.
    let jan1_2027 = cal.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 10))!
    let jan4_2027 = cal.date(from: DateComponents(year: 2027, month: 1, day: 4, hour: 10))!
    let woyJan1 = DateCalculator.evaluate("今天第几周", now: jan1_2027, calendar: cal)
    expectEqual(woyJan1?.output, "第 53 周")
    expectEqual(woyJan1?.to, "2026 年 ISO 周次")
    let woyJan4 = DateCalculator.evaluate("今天第几周", now: jan4_2027, calendar: cal)
    expectEqual(woyJan4?.output, "第 1 周")
    expectEqual(woyJan4?.to, "2027 年 ISO 周次")
    // On Wednesday 2026-12-23, "本周三" is today (0 days) and "本周一 到 本周五" is +4 days.
    let wed = cal.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 10))!
    expectEqual(DateCalculator.evaluate("距离本周三", now: wed, calendar: cal)?.output, "0 天")
    expectEqual(DateCalculator.evaluate("距离本周三", now: wed, calendar: cal)?.to, "就是今天")
    expectEqual(DateCalculator.evaluate("本周一 到 本周五", now: wed, calendar: cal)?.output, "4 天")
    // Arbitrary date diffs use "同一天" / "倒序" instead of countdown labels.
    expectEqual(DateCalculator.evaluate("2027-01-01 到 2027-01-01", now: now, calendar: cal)?.to, "同一天")
    precondition(DateCalculator.evaluate("2027-06-01 到 2027-05-01", now: now, calendar: cal)?.to.hasPrefix("倒序") == true)

    // Invalid dates & non-date expressions must NOT trigger false positives
    for nonDate in [
        "100GB to Bytes",
        "100 USD to CNY",
        "1 + 2",
        "README.md",
        "2026-02-30 + 1天",
        "hello world",
        "10kg to lb",
        "a to b"
    ] {
        precondition(DateCalculator.evaluate(nonDate, now: now, calendar: cal) == nil, "False positive on \(nonDate)")
    }
}

private func testTLSInspector() {
    // Target parsing
    let plain = try! TLSTarget.parse("github.com")
    expectEqual(plain, TLSTarget(host: "github.com", port: 443, isIPAddress: false))
    expectEqual(plain.displayAddress, "github.com")

    let fromURL = try! TLSTarget.parse("https://Example.COM:8443/path/to/page?a=1#frag")
    expectEqual(fromURL, TLSTarget(host: "example.com", port: 8443, isIPAddress: false))
    expectEqual(fromURL.displayAddress, "example.com:8443")
    expectEqual(try! TLSTarget.parse("tls://user@example.com:8443?to=@other.org"), fromURL)

    let ipv4 = try! TLSTarget.parse("1.1.1.1:443")
    expectEqual(ipv4, TLSTarget(host: "1.1.1.1", port: 443, isIPAddress: true))

    let ipv4CustomPort = try! TLSTarget.parse("127.0.0.1:8443")
    expectEqual(ipv4CustomPort, TLSTarget(host: "127.0.0.1", port: 8443, isIPAddress: true))
    expectEqual(ipv4CustomPort.displayAddress, "127.0.0.1:8443")

    let ipv4URLPort = try! TLSTarget.parse("https://1.1.1.1:8443/test")
    expectEqual(ipv4URLPort, TLSTarget(host: "1.1.1.1", port: 8443, isIPAddress: true))

    let ipv6 = try! TLSTarget.parse("[2606:4700:4700::1111]:8443")
    expectEqual(ipv6, TLSTarget(host: "2606:4700:4700::1111", port: 8443, isIPAddress: true))
    expectEqual(ipv6.displayAddress, "[2606:4700:4700::1111]:8443")

    for invalid in ["", "   ", "ftp://example.com", "bad host.com", "example.com:0", "example.com:99999", "singlelabel", "[::1"] {
        do {
            _ = try TLSTarget.parse(invalid)
            preconditionFailure("Expected TLSTarget.parse to fail for \(invalid)")
        } catch is LumenError {}
        catch { preconditionFailure("Unexpected error for \(invalid): \(error)") }
    }

    // Health classification
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    func makeResult(days: Double, trusted: Bool) -> TLSInspectionResult {
        let leaf = TLSCertificateSummary(
            index: 0,
            commonName: "example.com",
            organization: "Example Inc",
            issuerName: "Test CA",
            issuerOrganization: "Test Org",
            notBefore: now.addingTimeInterval(-86_400 * 30),
            notAfter: now.addingTimeInterval(86_400 * days),
            serialNumber: "01:02",
            keyDescription: "ECDSA P-256",
            sha256Fingerprint: "AA:BB:CC",
            sanDNS: ["example.com", "*.example.com"],
            sanIP: []
        )
        return TLSInspectionResult(
            target: plain,
            protocolVersion: "TLS 1.3",
            cipherSuite: "TLS_AES_256_GCM_SHA384",
            latencyMs: 42,
            trusted: trusted,
            trustError: trusted ? nil : "Certificate is self-signed",
            chain: [leaf],
            inspectedAt: now
        )
    }

    expectEqual(makeResult(days: 90, trusted: true).health, .healthy)
    expectEqual(makeResult(days: 10, trusted: true).health, .expiringSoon)
    expectEqual(makeResult(days: 90, trusted: false).health, .untrusted)
    expectEqual(makeResult(days: -2, trusted: true).health, .expired)
    precondition(makeResult(days: 90, trusted: true).summary.contains("TLS 1.3"))

    // Parse a real macOS system anchor certificate via SecCertificateCopyValues
    var anchors: CFArray?
    if SecTrustCopyAnchorCertificates(&anchors) == errSecSuccess,
       let certs = anchors as? [SecCertificate],
       let sample = certs.first {
        let parsed = TLSCertificateParser.parse(sample, index: 0)
        precondition(!parsed.commonName.isEmpty)
        // SHA-256 hex with colons: 32 bytes * 2 + 31 colons = 95 chars
        expectEqual(parsed.sha256Fingerprint.count, 95)
        precondition(parsed.notAfter != nil)
        precondition(!parsed.keyDescription.isEmpty)
    }
}

private func testWHOISLookup() {
    // Target parsing
    let domain = try! WHOISTarget.parse("https://www.Apple.com/mac?ref=1")
    expectEqual(domain, WHOISTarget(query: "apple.com", kind: .domain))
    expectEqual(domain.tld, "com")
    expectEqual(try! WHOISTarget.parse("whois://user@www.apple.com:43/path@other.org"), domain)

    let subdomain = try! WHOISTarget.parse("api.github.com:443")
    expectEqual(subdomain, WHOISTarget(query: "api.github.com", kind: .domain))

    let publicIP = try! WHOISTarget.parse("1.1.1.1")
    expectEqual(publicIP, WHOISTarget(query: "1.1.1.1", kind: .ip))

    for invalid in ["", "   ", "192.168.1.1", "127.0.0.1", "10.0.0.1", "not a domain", "localhost"] {
        do {
            _ = try WHOISTarget.parse(invalid)
            preconditionFailure("Expected WHOISTarget.parse to fail for \(invalid)")
        } catch is LumenError {}
        catch { preconditionFailure("Unexpected error for \(invalid): \(error)") }
    }

    // Server discovery & wire query
    expectEqual(WHOISParser.initialServer(for: domain), "whois.verisign-grs.com")
    expectEqual(WHOISParser.wireQuery(for: domain, server: "whois.verisign-grs.com"), "domain apple.com\r\n")
    expectEqual(WHOISParser.initialServer(for: publicIP), "whois.iana.org")
    expectEqual(WHOISParser.wireQuery(for: publicIP, server: "whois.arin.net"), "n + 1.1.1.1\r\n")

    // Referral extraction & SSRF guard
    let verisignRaw = """
       Domain Name: APPLE.COM
       Registry Domain ID: 1225976_DOMAIN_COM-VRSN
       Registrar WHOIS Server: whois.comlaude.com
       Registrar URL: http://www.comlaude.com
       Updated Date: 2026-01-19T12:00:00Z
       Creation Date: 1987-02-19T05:00:00Z
       Registry Expiry Date: 2027-02-20T05:00:00Z
       Registrar: Nom-iq Ltd. dba COM LAUDE
       Domain Status: clientDeleteProhibited https://icann.org/epp#clientDeleteProhibited
       Domain Status: serverTransferProhibited https://icann.org/epp#serverTransferProhibited
       Name Server: A.NS.APPLE.COM
       Name Server: B.NS.APPLE.COM
       DNSSEC: unsigned
    """
    let registrarRaw = """
       Domain Name: apple.com
       Registrant Organization: Apple Inc.
       Registrant Country: US
       Registrar Abuse Contact Email: abuse@comlaude.com
       Name Server: C.NS.APPLE.COM
    """
    expectEqual(WHOISParser.extractReferral(from: verisignRaw, visited: ["whois.verisign-grs.com"]), "whois.comlaude.com")
    precondition(WHOISParser.extractReferral(from: "refer: localhost\n", visited: []) == nil)
    precondition(WHOISParser.extractReferral(from: "refer: 127.0.0.1\n", visited: []) == nil)
    precondition(WHOISParser.extractReferral(from: "ReferralServer: rwhois://example.com:4321\n", visited: []) == nil)
    precondition(WHOISParser.extractReferral(from: "ReferralServer: whois://whois.arin.net:43\n", visited: []) == "whois.arin.net")

    let now = Date(timeIntervalSince1970: 1_798_156_800) // ~2026-12-25
    let parsed = WHOISParser.parse(
        target: domain,
        responses: [("whois.verisign-grs.com", verisignRaw), ("whois.comlaude.com", registrarRaw)],
        latencyMs: 120,
        now: now
    )
    precondition(!parsed.notFound)
    expectEqual(parsed.domainName, "apple.com")
    expectEqual(parsed.registrar, "Nom-iq Ltd. dba COM LAUDE")
    expectEqual(parsed.registrantOrg, "Apple Inc.")
    expectEqual(parsed.registrantCountry, "US")
    expectEqual(parsed.abuseEmail, "abuse@comlaude.com")
    expectEqual(parsed.statuses, ["clientDeleteProhibited", "serverTransferProhibited"])
    expectEqual(parsed.nameServers, ["a.ns.apple.com", "b.ns.apple.com", "c.ns.apple.com"])
    precondition(parsed.createdDate != nil && parsed.expiryDate != nil)
    precondition(parsed.summary.contains("Apple Inc."))

    // Available / NOT FOUND domain
    let missingTarget = try! WHOISTarget.parse("definitely-unregistered-lumen-test.com")
    let missing = WHOISParser.parse(
        target: missingTarget,
        responses: [("whois.verisign-grs.com", "No match for domain \"DEFINITELY-UNREGISTERED-LUMEN-TEST.COM\".")],
        latencyMs: 65,
        now: now
    )
    precondition(missing.notFound)

    // IANA 0-objects response is detected as notFound; unstructured rate-limit response does not claim "已注册"
    let ianaMissing = WHOISParser.parse(
        target: missingTarget,
        responses: [("whois.iana.org", "% IANA WHOIS server\n% This query returned 0 objects.")],
        latencyMs: 30,
        now: now
    )
    precondition(ianaMissing.notFound)
    let rateLimited = WHOISParser.parse(
        target: domain,
        responses: [("whois.verisign-grs.com", "Rate limit exceeded. Please try again later.")],
        latencyMs: 30,
        now: now
    )
    precondition(!rateLimited.notFound && !rateLimited.hasStructuredRecord && rateLimited.statusBadge == "无结构化记录 / 可能受限")

    // IP WHOIS (multi-word status preserved)
    let ipRaw = """
    NetRange:       1.1.1.0 - 1.1.1.255
    CIDR:           1.1.1.0/24
    NetName:        APNIC-LABS
    OrgName:        APNIC and Cloudflare DNS Resolver project
    Country:        AU
    status:         ASSIGNED PORTABLE
    RegDate:        2011-08-11
    Updated:        2020-07-01
    """
    let ipParsed = WHOISParser.parse(target: publicIP, responses: [("whois.apnic.net", ipRaw)], latencyMs: 88, now: now)
    precondition(!ipParsed.notFound && !ipParsed.isDomain && ipParsed.hasStructuredRecord)
    expectEqual(ipParsed.networkName, "APNIC-LABS")
    expectEqual(ipParsed.cidr, "1.1.1.0/24")
    expectEqual(ipParsed.registrantCountry, "AU")
    expectEqual(ipParsed.statuses, ["ASSIGNED PORTABLE"])
}

private func testScreenAnnotateModel() {
    var model = ScreenAnnotateModel()
    precondition(!model.canUndo && !model.canRedo && !model.hasAnnotations)

    let penStroke = ScreenAnnotateModel.Stroke(
        screenID: 1, tool: .pen, points: [CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 50)],
        colorIndex: 0, lineWidth: 4.5, createdAt: 100
    )
    let arrowStroke = ScreenAnnotateModel.Stroke(
        screenID: 1, tool: .arrow, points: [CGPoint(x: 80, y: 20), CGPoint(x: 20, y: 90)],
        colorIndex: 1, lineWidth: 4.5, createdAt: 101
    )
    let laserStroke = ScreenAnnotateModel.Stroke(
        screenID: 1, tool: .laser, points: [CGPoint(x: 5, y: 5), CGPoint(x: 30, y: 30)],
        colorIndex: 0, lineWidth: 4.5, createdAt: 102
    )

    model.addStroke(penStroke)
    model.addStroke(arrowStroke)
    model.addStroke(laserStroke)
    expectEqual(model.strokes.count, 2)
    expectEqual(model.lasers.count, 1)
    precondition(model.canUndo && !model.canRedo && model.hasAnnotations)

    // Undo / Redo affects persistent strokes, not ephemeral laser trails
    precondition(model.undo())
    expectEqual(model.strokes, [penStroke])
    precondition(model.canRedo)
    precondition(model.redo())
    expectEqual(model.strokes, [penStroke, arrowStroke])

    // Laser opacity and expiry pruning
    expectEqual(ScreenAnnotateModel.laserOpacity(age: 0.1), 1)
    let midAlpha = ScreenAnnotateModel.laserOpacity(age: 0.8)
    precondition(midAlpha > 0 && midAlpha < 1)
    expectEqual(ScreenAnnotateModel.laserOpacity(age: 2.0), 0)

    _ = model.pruneLasers(at: 102.5)
    expectEqual(model.lasers.count, 1)
    _ = model.pruneLasers(at: 104.0)
    expectEqual(model.lasers.count, 0)

    // Normalized rect
    expectEqual(
        ScreenAnnotateModel.normalizedRect(from: CGPoint(x: 90, y: 80), to: CGPoint(x: 10, y: 20)),
        CGRect(x: 10, y: 20, width: 80, height: 60)
    )

    model.clear()
    precondition(!model.hasAnnotations && !model.canUndo && !model.canRedo)
}
