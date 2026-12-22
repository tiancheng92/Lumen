import AppKit
import libxml2

enum ClipMarkup {
    static func plainText(_ data: Data) -> String {
        guard !data.isEmpty, data.count <= Clip.byteLimit else { return "" }
        let decoded: String?
        if data.starts(with: [0xFF, 0xFE, 0, 0]) || data.starts(with: [0, 0, 0xFE, 0xFF]) {
            decoded = String(data: data, encoding: .utf32)
        } else if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            decoded = String(data: data, encoding: .utf16)
        } else if data.prefix(512).contains(0) {
            // ASCII runs in UTF-16 without a BOM contain zeros on one side of each pair.
            let sample = data.prefix(512)
            var even = 0, odd = 0
            for (index, byte) in sample.enumerated() where byte == 0 {
                if index.isMultiple(of: 2) { even += 1 } else { odd += 1 }
            }
            guard data.count.isMultiple(of: 2), max(even, odd) * 8 >= sample.count,
                  max(even, odd) > min(even, odd) * 3 else { return "" }
            decoded = String(data: data, encoding: even > odd ? .utf16BigEndian : .utf16LittleEndian)
        } else if let utf8 = String(data: data, encoding: .utf8) {
            decoded = utf8.hasPrefix("\u{FEFF}") ? String(utf8.dropFirst()) : utf8
        } else {
            let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            var text: NSString?
            _ = NSString.stringEncoding(for: data, encodingOptions: [
                .suggestedEncodingsKey: [gb, String.Encoding.shiftJIS.rawValue],
                .allowLossyKey: false
            ], convertedString: &text, usedLossyConversion: nil)
            decoded = text as String?
        }
        guard let decoded, !decoded.utf8.contains(where: { $0 < 9 || (14...31).contains($0) }) else { return "" }
        return decoded
    }

    static func richText(_ data: Data) -> String {
        guard data.count <= Clip.byteLimit, data.starts(with: #"{\rtf"#.utf8),
              let value = try? NSAttributedString(data: data,
                    options: [.documentType: NSAttributedString.DocumentType.rtf],
                    documentAttributes: nil) else { return "" }
        return value.string.replacingOccurrences(of: "\u{FFFC}", with: " ")
    }

    static func text(_ data: Data) -> String {
        var html = plainText(data)
        guard !html.isEmpty else { return "" }
        if html.hasPrefix("Version:"), let start = html.range(of: "<!--StartFragment-->"),
           let end = html.range(of: "<!--EndFragment-->", range: start.upperBound..<html.endIndex) {
            html = String(html[start.upperBound..<end.lowerBound])
        }

        // Parse bytes only. No browser, base URL, DTD loader or external entity resolver.
        var sax = htmlSAXHandler()
        sax.resolveEntity = { _, _, _ in nil }
        sax.startElement = { context, name, attributes in
            guard let context, let name else { return }
            let output = Unmanaged<HTMLText>.fromOpaque(context).takeUnretainedValue()
            output.open(String(cString: name), attributes)
        }
        sax.endElement = { context, name in
            guard let context, let name else { return }
            let output = Unmanaged<HTMLText>.fromOpaque(context).takeUnretainedValue()
            output.close(String(cString: name))
        }
        sax.characters = { context, bytes, count in
            guard let context, let bytes, count > 0 else { return }
            let output = Unmanaged<HTMLText>.fromOpaque(context).takeUnretainedValue()
            output.append(UnsafeBufferPointer(start: bytes, count: Int(count)))
        }
        sax.cdataBlock = sax.characters
        let output = HTMLText()
        let context = Unmanaged.passUnretained(output).toOpaque()
        guard let parser = htmlCreatePushParserCtxt(&sax, context, nil, 0, nil, XML_CHAR_ENCODING_UTF8) else { return "" }
        defer { htmlFreeParserCtxt(parser) }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_IGNORE_ENC.rawValue
            | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        htmlCtxtUseOptions(parser, Int32(options))
        htmlParseChunk(parser, html, Int32(html.utf8.count), 1)
        return String(decoding: output.bytes, as: UTF8.self).replacingOccurrences(of: "\u{A0}", with: " ")
    }
}

// Per-parse SAX state keeps memory proportional to the text, even for markup with many tags.
private final class HTMLText {
    private static let blocks: Set<String> = [
        "address", "article", "aside", "blockquote", "br", "caption", "dd", "div", "dl", "dt",
        "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header",
        "hr", "li", "main", "nav", "ol", "p", "pre", "section", "table", "td", "th", "title", "tr", "ul"
    ]
    private var hiddenDepth = 0
    private var separator: UInt8?
    var bytes: [UInt8] = []

    func open(_ tag: String, _ attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>?) {
        if hiddenDepth > 0 || tag == "script" || tag == "style" || tag == "template" {
            hiddenDepth += 1
            return
        }
        if Self.blocks.contains(tag) { separator = 10 }
        if tag == "img", var pair = attributes {
            while let name = pair.pointee {
                if String(cString: name) == "alt", let alt = pair[1] {
                    append(UnsafeBufferPointer(start: alt, count: Int(xmlStrlen(alt))))
                    break
                }
                pair = pair.advanced(by: 2)
            }
        }
    }

    func close(_ tag: String) {
        if hiddenDepth > 0 { hiddenDepth -= 1 }
        else if Self.blocks.contains(tag) { separator = 10 }
    }

    func append(_ text: UnsafeBufferPointer<UInt8>) {
        guard hiddenDepth == 0 else { return }
        for byte in text {
            if byte == 32 || (9...13).contains(byte) {
                if separator == nil { separator = 32 }
            } else {
                if let separator, !bytes.isEmpty { bytes.append(separator) }
                separator = nil
                bytes.append(byte)
            }
        }
    }
}
