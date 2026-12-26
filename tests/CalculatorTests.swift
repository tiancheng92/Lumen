import AppKit
import Carbon.HIToolbox

@MainActor func testCalculator(_ store: Store) async throws {
    try store.set("file_roots", "")
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let launcher = try Launcher(store: store, board: board)
    let panel = SearchPanel(launcher)
    let calculator = launcher.calculator
    func copyResult() -> String? {
        let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: UInt16(kVK_Return))!
        precondition(panel.performKeyEquivalent(with: enter))
        return board.string(forType: .string)
    }
    launcher.editField("1+2*3")
    precondition(launcher.hits.first == .calculation && launcher.selected == 0)
    precondition(calculator.result?.source == "1 + 2 × 3" && calculator.result?.output == "7")
    launcher.open()
    precondition(!calculator.copied && board.string(forType: .string) == nil)
    precondition(copyResult() == "7" && calculator.copied)
    launcher.editField("1/0")
    precondition(calculator.result?.error != nil && copyResult() == "7" && !calculator.copied)
    launcher.editField("100GB to Bytes")
    precondition(calculator.result?.output == "100,000,000,000" && calculator.result?.to == "Bytes")
    precondition(copyResult() == "100000000000")
    launcher.editField("200usd to jpy")
    precondition(calculator.result?.output == nil && copyResult() == "100000000000" && !calculator.copied)
    await calculator.lookup?.value
    precondition(calculator.result?.from == "USD" && calculator.result?.to == "JPY")
    precondition(calculator.result?.rateTime?.contains("2025-01-02") == true)
    precondition(calculator.result?.rateTime?.contains("文件更新") == true && copyResult() == "24000.00")
    launcher.editField("1 USD to EUR")
    let old = calculator.lookup
    launcher.editField("0.1+0.2")
    await old?.value
    precondition(copyResult() == "0.3")
    for input in ["1+2+", "2+3.txt", "Ghostty", "123", "1kg to km", ""] {
        launcher.editField(input)
        precondition(calculator.result == nil && !launcher.hits.contains(.calculation))
    }
    for scope in [Scope.apps, .files] {
        launcher.scope = scope
        launcher.editField("1+2*3")
        precondition(calculator.result == nil)
    }
    launcher.scope = .all

    // 1. Base conversion & bitwise operations
    launcher.editField("0xff to dec")
    expectEqual(calculator.result?.output, "255")
    expectEqual(copyResult(), "255")
    launcher.editField("255 to hex")
    expectEqual(calculator.result?.output, "0xFF")
    expectEqual(copyResult(), "0xFF")
    launcher.editField("42 to bin")
    expectEqual(calculator.result?.copyText, "0b101010")
    launcher.editField("0b101010")
    expectEqual(calculator.result?.output, "42")
    precondition(calculator.result?.detail?.contains("HEX 0x2A") == true)
    launcher.editField("1 << 20")
    expectEqual(calculator.result?.output, "1,048,576")
    expectEqual(copyResult(), "1048576")
    precondition(calculator.result?.detail?.contains("1 MiB") == true)
    launcher.editField("0xff & 0x0f")
    expectEqual(calculator.result?.output, "15")
    launcher.editField("0x10 ^ 0x03")
    expectEqual(calculator.result?.output, "19")
    precondition(calculator.result?.detail?.contains("HEX 0x13") == true)
    // Exponentiation `^` without hex/bitwise stays exponentiation in Rust!
    launcher.editField("2^3^2")
    expectEqual(calculator.result?.output, "512")

    // 2. Scientific functions & constants (via Rust arithmetic)
    launcher.editField("sqrt(144)")
    expectEqual(calculator.result?.output, "12")
    launcher.editField("log2(1024)")
    expectEqual(calculator.result?.output, "10")
    launcher.editField("ln(e)")
    expectEqual(calculator.result?.output, "1")
    launcher.editField("sin(30deg)")
    expectEqual(calculator.result?.output, "0.5")
    launcher.editField("abs(-5)")
    expectEqual(calculator.result?.output, "5")
    launcher.editField("10!")
    expectEqual(calculator.result?.output, "3,628,800")
    launcher.editField("17 mod 5")
    expectEqual(calculator.result?.output, "2")
    launcher.editField("pi * 5^2")
    precondition(calculator.result?.output?.hasPrefix("78.539816") == true)

    // 3. Natural-language percentages, discounts, growth & tax
    launcher.editField("20% of 1500")
    expectEqual(calculator.result?.output, "300")
    launcher.editField("1500 打8折")
    expectEqual(calculator.result?.output, "1,200")
    precondition(calculator.result?.detail?.contains("300") == true)
    launcher.editField("1500 打85折")
    expectEqual(calculator.result?.output, "1,275")
    launcher.editField("200 到 260 涨了多少")
    expectEqual(calculator.result?.output, "+30%")
    expectEqual(copyResult(), "+30%")
    launcher.editField("1280 加 13% 税")
    expectEqual(calculator.result?.output, "1,446.4")
    precondition(calculator.result?.detail?.contains("166.4") == true)
    launcher.editField("1446.4 去 13% 税")
    expectEqual(calculator.result?.output, "1,280")

    // 4. Timezone & duration arithmetic
    let refDate = Date(timeIntervalSince1970: 1_766_664_000) // 2025-12-25 12:00:00 UTC
    let beijingTZ = TimeZone(identifier: "Asia/Shanghai")!
    let utcToBJ = SmartCalculator.evaluate("14:00 UTC to 北京", now: refDate, localTimeZone: beijingTZ)
    expectEqual(utcToBJ?.output, "22:00")
    let pstToCST = SmartCalculator.evaluate("9:30 PST to CST", now: refDate, localTimeZone: beijingTZ)
    expectEqual(pstToCST?.output, "01:30 (+1天)")
    let nowTokyo = SmartCalculator.evaluate("now in Tokyo", now: refDate, localTimeZone: beijingTZ)
    expectEqual(nowTokyo?.output, "21:00")
    launcher.editField("2h30m + 45m")
    expectEqual(calculator.result?.output, "3h 15m")
    precondition(calculator.result?.detail?.contains("195 分钟") == true)

    // 5. Dev quick calculators: CIDR, chmod, transfer time, CSS
    launcher.editField("192.168.1.0/24")
    expectEqual(calculator.result?.output, "254 可用主机")
    expectEqual(calculator.result?.to, "192.168.1.1 – 192.168.1.254")
    precondition(calculator.result?.detail?.contains("192.168.1.255") == true)
    launcher.editField("10.0.0.1/32")
    expectEqual(calculator.result?.output, "1 个地址")
    launcher.editField("chmod 755")
    expectEqual(calculator.result?.output, "rwxr-xr-x")
    expectEqual(copyResult(), "rwxr-xr-x")
    launcher.editField("chmod 644")
    expectEqual(calculator.result?.output, "rw-r--r--")
    launcher.editField("rwxr-xr-x")
    expectEqual(calculator.result?.output, "755")
    expectEqual(copyResult(), "755")
    launcher.editField("10GB @ 100Mbps")
    expectEqual(calculator.result?.output, "13 分 20 秒")
    launcher.editField("4GB / 50MB/s")
    expectEqual(calculator.result?.output, "1 分 20 秒")
    launcher.editField("24px to rem")
    expectEqual(calculator.result?.output, "1.5rem")
    expectEqual(copyResult(), "1.5rem")
    launcher.editField("1.5rem to px")
    expectEqual(calculator.result?.output, "24px")
    launcher.editField("24px to rem @ 14px")
    expectEqual(calculator.result?.output, "1.7143rem")

    // 6. RMB uppercase
    launcher.editField("12345.67 大写")
    expectEqual(calculator.result?.output, "壹万贰仟叁佰肆拾伍元陆角柒分")
    expectEqual(copyResult(), "壹万贰仟叁佰肆拾伍元陆角柒分")
    expectEqual(SmartCalculator.formatRMBUppercase("10000"), "壹万元整")
    expectEqual(SmartCalculator.formatRMBUppercase("100000.05"), "壹拾万元零伍分")
    expectEqual(SmartCalculator.formatRMBUppercase("100500.05"), "壹拾万零伍佰元零伍分")
    expectEqual(SmartCalculator.formatRMBUppercase("100000001"), "壹亿零壹元整")
    expectEqual(SmartCalculator.formatRMBUppercase("0"), "零元整")
    expectEqual(SmartCalculator.formatRMBUppercase("0.5"), "伍角")

    // 7. Aspect ratio & screen dimensions
    launcher.editField("1920:1080")
    expectEqual(calculator.result?.output, "16:9")
    expectEqual(copyResult(), "16:9")
    launcher.editField("16:9 width 2560")
    expectEqual(calculator.result?.output, "2560 × 1440")
    expectEqual(copyResult(), "2560x1440")
    launcher.editField("16:9 height 1080")
    expectEqual(calculator.result?.output, "1920 × 1080")

    // Regression tests: crash safety, overflow guards, case-sensitive transfer units, discounts, bitwise, chmod, RMB, local TZ
    for partialTZ in ["now in utc+", "14:00 to gmt-", "utc+: 时间", "now in utc+14:59", "now in utc+8:00:99", "now in utc++8"] {
        precondition(SmartCalculator.evaluate(partialTZ) == nil, "Should not crash or match: \(partialTZ)")
    }
    precondition(SmartCalculator.evaluate("2000PB @ 1bps")?.error != nil)
    precondition(SmartCalculator.evaluate("200000000000000d + 1d")?.error != nil)
    precondition(SmartCalculator.evaluate("(1 << 63) / -1")?.error != nil)
    precondition(SmartCalculator.evaluate("(1 << 63) % -1")?.error != nil)
    precondition(SmartCalculator.evaluate("-(1 << 63)")?.error != nil)
    expectEqual(SmartCalculator.evaluate("5000000000:5000000000")?.output, "1:1")
    expectEqual(SmartCalculator.evaluate("1500 打10折")?.output, "1,500")
    precondition(SmartCalculator.evaluate("1500 打12.5折") == nil)
    expectEqual(SmartCalculator.evaluate("10GB @ 100MB/S")?.output, "1 分 40 秒")
    expectEqual(SmartCalculator.evaluate("100Gb @ 100Mbps")?.output, "16 分 40 秒")
    expectEqual(SmartCalculator.evaluate("0xff 转 10进制")?.output, "255")
    expectEqual(SmartCalculator.evaluate("0x10 × 2")?.output, "32")
    expectEqual(SmartCalculator.evaluate("0x10 mod 3")?.output, "1")
    expectEqual(SmartCalculator.evaluate("0xFFFFFFFFFFFFFFFF & 0xFF")?.output, "255")
    precondition(SmartCalculator.evaluate("chmod 700")?.detail == "u=rwx,g=,o=")
    precondition(SmartCalculator.evaluate(", 大写") == nil && SmartCalculator.evaluate(",.5 大写") == nil)
    let tokyoTZ = TimeZone(secondsFromGMT: 9 * 3600)!
    let tzFixedNow = Date(timeIntervalSince1970: 1_766_620_800)
    expectEqual(SmartCalculator.evaluate("14:00 UTC to local", now: tzFixedNow, localTimeZone: tokyoTZ)?.output, "23:00")

    // Zero false positives on ordinary queries, times, bare constants, or invalid tokens
    for nonCalc in ["pi", "e", "9:30", "时间", "16x9", "hello!", "192.168.1.1", "chmod 999", "0xGG", "README.md"] {
        launcher.editField(nonCalc)
        precondition(calculator.result == nil, "Unexpected calculation for \(nonCalc)")
    }
    print("Calculator, unit, currency, scientific, base/bitwise, percent, timezone, dev, RMB and ratio OK")
}
