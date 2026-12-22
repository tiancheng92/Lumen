import Foundation

func testClipMarkup() throws {
    let html = Data("""
        <!doctype html><html><head><title>标题</title>
        <STYLE>body { display:none }</STYLE></head><body>
        <p>你<b>好</b>&nbsp;Lumen &amp; &#x1F64C; &#169; &copy;</p>
        <!-- don't index --><sCrIpT>const secret = "<tag>";</sCrIpT>
        <template><div>inert</div></template>
        <div>换行<br>下文</div><img src="https://example.invalid/a.png" alt="山 &amp; 海">
        <table><tr><td>甲</td><td>乙</td></tr></table></body></html>
        """.utf8)
    let expected = "标题\n你好 Lumen & 🙌 © ©\n换行\n下文\n山 & 海\n甲\n乙"
    precondition(ClipMarkup.text(html) == expected)
    let fragment = "Version:1.0\r\nStartHTML:0\r\n<!--StartFragment--><b>仅正文</b><!--EndFragment-->尾注"
    precondition(ClipMarkup.text(Data(fragment.utf8)) == "仅正文")
    precondition(ClipMarkup.text(Data("<p>未闭合&amp;段落".utf8)) == "未闭合&段落")
    precondition(ClipMarkup.text(Data("<style>css</style><script>only()</script>".utf8)).isEmpty)
    let external = #"<!DOCTYPE html SYSTEM "file:///nonexistent.dtd"><p>正文</p>"#
    precondition(ClipMarkup.text(Data(external.utf8)) == "正文")
    precondition(ClipMarkup.text(Data()).isEmpty)

    let rtf = Data(#"{\rtf1\ansi\uc1 \u20320?\u22909? \b Caf\'e9\b0\par next}"#.utf8)
    precondition(ClipMarkup.richText(rtf) == "你好 Café\nnext")
    precondition(ClipMarkup.richText(html).isEmpty)
    precondition(ClipMarkup.richText(Data()).isEmpty)

    let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
    let sample = "流光一闪 Lumen\n123"
    for encoding: String.Encoding in [.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian, .utf32, .init(rawValue: gb)] {
        let data = sample.data(using: encoding)!
        precondition(ClipMarkup.plainText(data) == sample)
    }
    precondition(ClipMarkup.plainText(Data("\u{FEFF}前后 空格 ".utf8)) == "前后 空格 ")
    precondition(ClipMarkup.plainText(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])).isEmpty)
    precondition(ClipMarkup.plainText(Data(repeating: 0, count: 128)).isEmpty)
    precondition(ClipMarkup.text(Data(repeating: 65, count: 24 * 1024 * 1024 + 1)).isEmpty)

    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        precondition(ClipMarkup.text(html) == expected)
        precondition(ClipMarkup.richText(rtf) == "你好 Café\nnext")
        done.signal()
    }
    precondition(done.wait(timeout: .now() + 5) == .success)
}
