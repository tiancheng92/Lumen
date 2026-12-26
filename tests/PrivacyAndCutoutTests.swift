import AppKit

@MainActor func testPrivacyAndCutout() throws {
    // 1. PrivacyRedactor — placeholder & mask modes, overlap resolution, checksum validation, non-false-positives.
    let pem = """
    -----BEGIN PRIVATE KEY-----
    MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC
    -----END PRIVATE KEY-----
    """
    let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
    let sample = """
    \(pem)
    curl -H "Authorization: Bearer \(jwt)" -H "Cookie: sid=abc123def456" https://admin:s3cr3tPass@10.0.1.8:8080/api
    OPENAI_API_KEY=sk-proj-1234567890abcdef1234567890
    AWS_KEY=AKIAIOSFODNN7EXAMPLE
    GH=ghp_1234567890abcdefghij1234567890
    password="MyRealPassword99"
    token=null
    phone=+86 138-1234-5678, 13987654321, ts=1735689600123
    email=alice.wang@company.com
    id=11010519491231002X bad_id=110105194912310021
    card=4242 4242 4242 4242 bad_card=4242 4242 4242 4243
    lan=192.168.1.23 pub=8.8.8.8 loop=127.0.0.1 ver=v1.2.3.4 mac=aa:bb:cc:dd:ee:ff
    """

    let redacted = PrivacyRedactor.redact(sample, mode: .placeholder)
    precondition(redacted.output.contains("[PRIVATE_KEY]") && !redacted.output.contains("MIIEvQIBADAN"))
    precondition(redacted.output.contains("Authorization: Bearer [JWT]") && !redacted.output.contains("eyJhbGci"))
    precondition(redacted.output.contains("Cookie: [COOKIE]") && !redacted.output.contains("abc123def456"))
    precondition(redacted.output.contains("https://[USER]:[PASSWORD]@[PRIVATE_IP]:8080/api") && !redacted.output.contains("s3cr3tPass"))
    precondition(redacted.output.contains("OPENAI_API_KEY=[API_KEY]") && !redacted.output.contains("sk-proj-"))
    precondition(redacted.output.contains("AWS_KEY=[API_KEY]") && !redacted.output.contains("AKIAIOSFODNN7EXAMPLE"))
    precondition(redacted.output.contains("GH=[API_KEY]") && !redacted.output.contains("ghp_1234"))
    precondition(redacted.output.contains("password=\"[SECRET]\"") && !redacted.output.contains("MyRealPassword99"))
    precondition(redacted.output.contains("token=null")) // benign literal preserved
    precondition(redacted.output.contains("phone=[PHONE], [PHONE], ts=1735689600123")) // timestamp untouched
    precondition(redacted.output.contains("email=[EMAIL]"))
    precondition(redacted.output.contains("id=[ID_CARD] bad_id=110105194912310021")) // invalid ID checksum untouched
    precondition(redacted.output.contains("card=[BANK_CARD] bad_card=4242 4242 4242 4243")) // invalid Luhn untouched
    precondition(redacted.output.contains("lan=[PRIVATE_IP] pub=[IP] loop=127.0.0.1 ver=v1.2.3.4 mac=[MAC]"))
    precondition((redacted.counts[.secrets] ?? 0) >= 8)
    precondition(redacted.counts[.phone] == 2)
    precondition(redacted.counts[.email] == 1)
    precondition(redacted.counts[.identity] == 2)
    precondition(redacted.counts[.network] == 4)

    // Mask mode verification
    let masked = PrivacyRedactor.redact("13812345678 alice.wang@company.com 192.168.1.23 11010519491231002X 4242424242424242",
                                        mode: .mask)
    precondition(masked.output.contains("138****5678"))
    precondition(masked.output.contains("al***@c***.com"))
    precondition(masked.output.contains("192.168.*.*"))
    precondition(masked.output.contains("110105********002X"))
    precondition(masked.output.contains("4242 **** **** 4242"))

    // JSON headers, RFC 6265 quoted cookies, and space-containing passwords must all be redacted
    let jsonLog = """
    {"Authorization": "Bearer opaque_oauth_token_12345", "Cookie": "sid=secret123456", "password": "my secret passphrase"}
    Cookie: theme="dark"; session_id=secret987654
    """
    let jsonRedacted = PrivacyRedactor.redact(jsonLog, mode: .placeholder)
    precondition(!jsonRedacted.output.contains("opaque_oauth_token_12345"))
    precondition(!jsonRedacted.output.contains("secret123456"))
    precondition(!jsonRedacted.output.contains("my secret passphrase"))
    precondition(!jsonRedacted.output.contains("secret987654"))

    let mixedCookies = """
    Cookie: sid=demoSession; auth=\(jwt); other=demoValue
    {"Set-Cookie": "auth=ghp_1234567890abcdefghij1234567890; sid=anotherSession"}
    """
    for mode in RedactionMode.allCases {
        let cookies = PrivacyRedactor.redact(mixedCookies, mode: mode)
        let marker = mode == .placeholder ? "[COOKIE]" : "****"
        precondition(cookies.output == "Cookie: \(marker)\n{\"Set-Cookie\": \"\(marker)\"}")
        precondition(cookies.counts == [.secrets: 2])
    }

    let ipv6 = "2001:0DB8:0000:0000:0000:0000:abcd:1234 fd12:3456::42 https://[2001:db8::5]:8443/a ::ffff:192.168.1.2"
    let addresses = PrivacyRedactor.redact(ipv6, categories: [.network])
    precondition(addresses.output == "[IP] [PRIVATE_IP] https://[IP]:8443/a [PRIVATE_IP]")
    precondition(addresses.counts == [.network: 4])
    precondition(PrivacyRedactor.redact("ip:2001:db8::1 peer:[fd12::8]:443").output == "ip:[IP] peer:[PRIVATE_IP]:443")
    precondition(PrivacyRedactor.redact(ipv6, mode: .mask).output == "****:**** ****:**** https://[****:****]:8443/a ****:****")
    precondition(PrivacyRedactor.redact(ipv6, categories: [.secrets]).output == ipv6)
    let notAddresses = "12:34:56 https://example.com:8443/a ::1 [::]:80 2001:db8::1::2"
    precondition(PrivacyRedactor.redact(notAddresses).output == notAddresses)

    // Category filtering
    let onlyPhone = PrivacyRedactor.redact("13812345678 192.168.1.23", categories: [.phone], mode: .placeholder)
    precondition(onlyPhone.output == "[PHONE] 192.168.1.23" && onlyPhone.totalCount == 1)
    precondition(PrivacyRedactor.redact("普通文本 without secrets").totalCount == 0)

    // 2. SubjectCutout — file extension checks, transparent edge trimming, PNG + pasteboard roundtrip.
    for valid in ["/tmp/a.png", "/tmp/b.JPG", "/tmp/c.heic", "/tmp/d.webp"] {
        precondition(SubjectCutout.supportsFile(URL(fileURLWithPath: valid)))
    }
    for invalid in ["/tmp/a.txt", "/tmp/b.pdf", "/tmp/c.mp4", "/tmp/noext"] {
        precondition(!SubjectCutout.supportsFile(URL(fileURLWithPath: invalid)))
    }

    // Build synthetic 100x80 RGBA transparent canvas with an opaque 20x16 block at (30, 25).
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    let ctx = CGContext(data: nil, width: 100, height: 80, bitsPerComponent: 8, bytesPerRow: 400,
                        space: colorSpace, bitmapInfo: info)!
    ctx.clear(CGRect(x: 0, y: 0, width: 100, height: 80))
    let emptyCanvas = ctx.makeImage()!
    precondition(SubjectCutout.trimTransparentEdges(emptyCanvas) == nil)

    ctx.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1)
    ctx.fill(CGRect(x: 30, y: 25, width: 20, height: 16))
    let subjectCanvas = ctx.makeImage()!
    let trimmed = SubjectCutout.trimTransparentEdges(subjectCanvas, padding: 4)!
    precondition(trimmed.width == 28 && trimmed.height == 24)

    // PNG encode + pasteboard copy + reload roundtrip.
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    precondition(SubjectCutout.copy(trimmed, to: board))
    let reloaded = SubjectCutout.loadFromPasteboard(board)!
    precondition(reloaded.image.width == 28 && reloaded.image.height == 24)

    // Finder copies of non-image files place both fileURL and an icon TIFF on the pasteboard: must NOT load the icon.
    let finderBoard = NSPasteboard.withUniqueName()
    defer { finderBoard.releaseGlobally() }
    finderBoard.clearContents()
    finderBoard.writeObjects([URL(fileURLWithPath: "/tmp/non-image-document.pdf") as NSURL])
    if let tiff = NSImage(cgImage: trimmed, size: NSSize(width: 28, height: 24)).tiffRepresentation {
        finderBoard.setData(tiff, forType: .tiff)
    }
    precondition(SubjectCutout.loadFromPasteboard(finderBoard) == nil)

    do {
        _ = try SubjectCutout.loadCGImage(from: URL(fileURLWithPath: "/tmp/nonexistent-lumen-cutout-image.png"))
        preconditionFailure("Missing image file should fail")
    } catch is LumenError {}

    print("Privacy redaction rules, checksums, masking and Vision cutout alpha/PNG pipeline OK")
}
