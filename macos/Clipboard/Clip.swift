import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

enum ClipKind: String, Codable, CaseIterable, Sendable {
    case text, link, email, color, image, files, pdf

    var title: String {
        switch self {
        case .text: "文本"
        case .link: "链接"
        case .email: "邮箱"
        case .color: "颜色"
        case .image: "图片"
        case .files: "文件"
        case .pdf: "PDF"
        }
    }

    var symbol: String {
        switch self {
        case .text: "text.alignleft"
        case .link: "link"
        case .email: "envelope"
        case .color: "paintpalette"
        case .image: "photo"
        case .files: "doc.on.doc"
        case .pdf: "doc.richtext"
        }
    }
}

// The resident history and extraction queue only need metadata, never the payload.
struct ClipHeader: Identifiable, Codable, Sendable {
    let id: UUID
    var pinned: Bool
    var date: Date
    let kind: ClipKind
    let byteCount: Int
    var extraction: Clip.Extraction?
    let fingerprint: Data

    init(_ clip: Clip) {
        id = clip.id
        pinned = clip.pinned
        date = clip.date
        kind = clip.kind
        byteCount = clip.byteCount
        extraction = clip.extraction
        fingerprint = clip.fingerprint
    }
}

struct ClipSummary: Identifiable, Codable, Sendable, Equatable {
    let id: UUID
    var pinned: Bool
    var date: Date
    let kind: ClipKind
    let source: String
    let bundleID: String?
    let title: String
    let byteCount: Int
    let text: String
    let truncated: Bool
    let extractedText: String?
    let canAsk: Bool
    private let hasSearchDetails: Bool
    private let colorHex: String?

    init(_ clip: Clip) {
        id = clip.id
        pinned = clip.pinned
        date = clip.date
        kind = clip.kind
        source = clip.source
        bundleID = clip.bundleID
        title = clip.title
        byteCount = clip.byteCount
        let value = clip.text
        text = Clip.preview(value, limit: 260)
        truncated = text.utf8.count < value.utf8.count
        extractedText = clip.extractedText
        canAsk = clip.canAsk
        hasSearchDetails = !clip.searchDetails.isEmpty
        colorHex = clip.colorHex
    }

    var searchDetails: String { hasSearchDetails ? extractedText ?? "" : "" }
    @MainActor var swatch: NSColor? { Clip.swatch(colorHex) }
}

struct Clip: Identifiable, Codable, Sendable {
    // Exercise the row, thumbnail area and actions without decrypting a real record.
    static let layoutSample = ClipSummary(Clip(id: UUID(), kind: .text, source: "", bundleID: nil,
                                              content: .string(" ", rtf: nil, url: nil)))

    let id: UUID
    var pinned = false
    var date = Date()
    let kind: ClipKind
    let source: String
    let bundleID: String?
    private let content: Content
    // nil covers both pending work and records saved before text extraction existed.
    var extractedText: String?
    private var html: Data?

    private enum Content: Codable, Equatable, Sendable {
        case string(String, rtf: Data?, url: String?)
        case image(Data, type: String, width: Int, height: Int)
        case files([URL])
        case document(Data, type: String)
    }

    var text: String {
        switch content {
        case let .string(value, _, _): value.isEmpty ? extractedText ?? "" : value
        case let .files(urls): urls.map(\.path).joined(separator: "\n")
        case .image: ""
        case .document: extractedText ?? ""
        }
    }

    // A single grapheme can span megabytes of combining marks. Bound scalars first.
    fileprivate static func preview(_ value: String, limit: Int) -> String {
        let bounded = String(value.unicodeScalars.prefix(2048))
        return String(bounded.prefix(limit))
    }

    var title: String {
        switch content {
        case .document where kind == .pdf: return "PDF 文档"
        case .string, .document:
            let line = Self.preview(text, limit: 120).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return line.isEmpty ? kind.title : line
        case let .image(_, _, width, height):
            return "图片 · \(width) × \(height)"
        case let .files(urls):
            let first = Self.preview(urls.first?.lastPathComponent ?? "文件", limit: 260)
            return urls.count > 1 ? "\(first) 等 \(urls.count) 项" : first
        }
    }

    var imageData: Data? {
        if case let .image(data, _, _, _) = content { return data }
        return nil
    }

    var byteCount: Int {
        switch content {
        case let .string(value, rtf, url): value.utf8.count + (rtf?.count ?? 0) + (url?.utf8.count ?? 0) + (html?.count ?? 0)
        case let .files(urls): urls.reduce(0) { $0 + $1.absoluteString.utf8.count }
        case let .image(data, _, _, _), let .document(data, _): data.count
        }
    }

    func sameContent(as other: Clip) -> Bool { content == other.content && html == other.html }

    static func normalizedBytes(_ text: String, lowercase: Bool) -> Data {
        guard !text.isEmpty else { return Data() }
        var input = text
        let output = input.withUTF8 { lumen_clip_text($0.baseAddress, UInt($0.count), lowercase) }
        let length = output.length
        guard let bytes = output.bytes, let count = Int(exactly: length), count > 0 else {
            lumen_clip_text_free(output)
            return Data((lowercase ? text.lowercased() : text).precomposedStringWithCanonicalMapping.utf8)
        }
        return Data(bytesNoCopy: bytes, count: count, deallocator: .custom { ptr, _ in
            lumen_clip_text_free(LumenClipText(bytes: ptr.assumingMemoryBound(to: UInt8.self), length: length))
        })
    }

    var fingerprint: Data {
        var hash = SHA256()
        // Fixed-width big-endian lengths delimit fields. -1 distinguishes nil from empty.
        func number(_ value: Int) {
            withUnsafeBytes(of: Int64(value).bigEndian) { hash.update(bufferPointer: $0) }
        }
        func bytes(_ value: Data?) {
            guard let value else { return number(-1) }
            number(value.count)
            hash.update(data: value)
        }
        func string(_ value: String?) {
            bytes(value.map { Self.normalizedBytes($0, lowercase: false) })
        }
        switch content {
        case let .string(value, rtf, url):
            number(1)
            string(value)
            bytes(rtf)
            string(url)
        case let .image(data, type, width, height):
            number(2)
            bytes(data)
            string(type)
            number(width)
            number(height)
        case let .files(urls):
            number(3)
            number(urls.count)
            for url in urls { string(url.absoluteString) }
        case let .document(data, type):
            number(4)
            bytes(data)
            string(type)
        }
        bytes(html)
        return Data(hash.finalize())
    }

    enum Extraction: String, CaseIterable, Codable, Sendable { case image, document }

    var extraction: Extraction? {
        guard extractedText == nil else { return nil }
        switch content {
        case .image: return .image
        case let .files(urls):
            if urls.count == 1, UTType(filenameExtension: urls[0].pathExtension)?.conforms(to: .image) == true {
                return .image
            }
            return .document
        case .document: return .document
        case let .string(_, rtf, url):
            return html != nil || rtf != nil || url != nil || kind == .link ? .document : nil
        }
    }

    func extract() async throws -> String {
        let result: String
        switch content {
        case let .image(data, _, _, _): result = try await ClipRecognition.image(data)
        case let .files(urls): result = await ClipDocuments.extract(urls, copiedAt: date)
        case let .document(data, type):
            switch NSPasteboard.PasteboardType(type) {
            case .pdf: result = await ClipRecognition.pdf(data)
            case .rtfd: result = NSAttributedString(rtfd: data, documentAttributes: nil)?.string ?? ""
            default: result = ClipMarkup.plainText(data)
            }
        case let .string(value, rtf, url):
            var parts: [String] = []
            if let url = url ?? (kind == .link ? value : nil) {
                if url != value { parts.append(url) }
                if let decoded = url.removingPercentEncoding, decoded != url { parts.append(decoded) }
            }
            if let html { parts.append(ClipMarkup.text(html)) }
            if let rtf { parts.append(ClipMarkup.richText(rtf)) }
            result = parts.filter { !$0.isEmpty && $0 != value }.joined(separator: "\n")
        }
        return String(decoding: result.utf8.prefix(65_536), as: UTF8.self)
            .replacingOccurrences(of: "\0", with: " ")
            .replacingOccurrences(of: #"(?<=\p{Han})[ \t]+(?=\p{Han})"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var canAsk: Bool { kind != .files && kind != .pdf && !text.isEmpty }

    var searchDetails: String {
        if case .document = content { return "" }
        if case .string("", _, _) = content { return "" }
        return extractedText ?? ""
    }

    fileprivate var colorHex: String? {
        guard kind == .color else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.utf8.count <= 9 ? String(value.dropFirst()) : nil
    }

    @MainActor var swatch: NSColor? { Self.swatch(colorHex) }

    @MainActor fileprivate static func swatch(_ value: String?) -> NSColor? {
        guard var hex = value else { return nil }
        if hex.count == 3 || hex.count == 4 { hex = hex.map { "\($0)\($0)" }.joined() }
        if hex.count == 6 { hex += "FF" }
        guard hex.count == 8, let rgba = UInt32(hex, radix: 16) else { return nil }
        func channel(_ shift: Int) -> CGFloat { CGFloat((rgba >> shift) & 255) / 255 }
        return NSColor(srgbRed: channel(24), green: channel(16), blue: channel(8), alpha: channel(0))
    }

    static let byteLimit = 24 * 1024 * 1024
    // https://nspasteboard.org/ specifies both universal and legacy privacy markers.
    private static let ignoredTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword", "de.petermaurer.TransientPasteboardType", "com.typeit4me.clipping",
        "Pasteboard generator type"
    ]

    private static func sensitive(_ name: String) -> Bool {
        let value = name.lowercased()
        return ["1password", "onepassword", "bitwarden", "keepass", "lastpass", "dashlane",
                "enpass", "strongbox", "keepersecurity", "proton.pass", "proton pass",
                "keychainaccess", "com.apple.passwords"].contains(where: value.contains)
            || ["密码", "passwords", "钥匙串访问", "keychain access"].contains(value)
    }

    @MainActor static func readableTypes(from board: NSPasteboard, source: String = "",
                                        bundleID: String? = nil) -> [NSPasteboard.PasteboardType]? {
        guard !sensitive(source), !sensitive(bundleID ?? ""),
              let types = board.types, !types.contains(where: { ignoredTypes.contains($0.rawValue) }),
              let items = board.pasteboardItems, !items.isEmpty else { return nil }
        let origin = NSPasteboard.PasteboardType("org.nspasteboard.source")
        for item in items {
            if item.types.contains(where: { ignoredTypes.contains($0.rawValue) }) { return nil }
            if item.types.contains(origin), sensitive(item.string(forType: origin) ?? "") { return nil }
        }
        return types
    }

    @MainActor static func read(from board: NSPasteboard, source: String, bundleID: String?) -> Clip? {
        let change = board.changeCount
        guard let types = readableTypes(from: board, source: source, bundleID: bundleID) else { return nil }

        func make(_ kind: ClipKind, _ content: Content, html: Data? = nil) -> Clip? {
            var clip = Clip(id: UUID(), kind: kind, source: source, bundleID: bundleID, content: content)
            if let html, html.count <= byteLimit - clip.byteCount { clip.html = html }
            return board.changeCount == change && clip.byteCount <= byteLimit ? clip : nil
        }

        if types.contains(.fileURL) {
            guard let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
                  !urls.isEmpty else { return nil }
            return make(.files, .files(urls))
        }

        if types.contains(.pdf), let data = board.data(forType: .pdf), data.count <= byteLimit {
            return make(.pdf, .document(data, type: NSPasteboard.PasteboardType.pdf.rawValue))
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .png, .init("public.jpeg"), .init("public.heic"), .init("public.heif"), .init("org.webmproject.webp"),
            .init("com.compuserve.gif"), .init("com.microsoft.bmp"), .init("public.avif"), .tiff
        ]
        for type in imageTypes where types.contains(type) {
            guard let data = board.data(forType: type), data.count <= byteLimit,
                  let image = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else { continue }
            return make(.image, .image(data, type: type.rawValue, width: width, height: height))
        }

        if types.contains(.color), let color = NSColor(from: board)?.usingColorSpace(.sRGB) {
            var components = [color.redComponent, color.greenComponent, color.blueComponent]
            if color.alphaComponent < 1 { components.append(color.alphaComponent) }
            let value = "#" + components.map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
            return make(.color, .string(value, rtf: nil, url: nil))
        }

        let html = types.contains(.html) ? board.data(forType: .html) : nil
        let rtf = types.contains(.rtf) ? board.data(forType: .rtf) : nil
        let url = types.contains(.URL) ? board.string(forType: .URL) : nil
        // Keep UTF-8 native. A bridged NSString rescans a large paste on every byte count.
        let plain: String?
        if types.contains(.string), let data = board.data(forType: .string) {
            guard data.count <= byteLimit, let text = String(data: data, encoding: .utf8) else { return nil }
            plain = text
        } else {
            plain = board.string(forType: .string) ?? url
        }
        if plain == nil && html == nil && rtf == nil {
            let documentTypes: [NSPasteboard.PasteboardType] = [
                .rtfd, .tabularText, .init("public.json"), .init("public.xml"), .init("public.comma-separated-values-text"),
                .init("public.utf16-plain-text"), .init("public.plain-text"), .init("net.daringfireball.markdown")
            ]
            for type in documentTypes where types.contains(type) {
                if let data = board.data(forType: type), !data.isEmpty, data.count <= byteLimit {
                    return make(.text, .document(data, type: type.rawValue))
                }
            }
            return nil
        }
        guard (rtf?.count ?? 0) <= byteLimit else { return nil }
        let value = plain ?? rtf.map(ClipMarkup.richText) ?? ""
        guard value.utf8.count <= byteLimit,
              !value.isEmpty || html.map({ !$0.isEmpty && $0.count <= byteLimit }) == true else { return nil }
        let content = Content.string(value, rtf: rtf, url: url == value ? nil : url)
        let sample = value.utf8.count <= 8192 ? value.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let kind: ClipKind
        if sample.wholeMatch(of: /#[0-9a-fA-F]{3,4}|#[0-9a-fA-F]{6}|#[0-9a-fA-F]{8}/) != nil {
            kind = .color
        } else if sample.wholeMatch(of: /[^\s@]+@[^\s@]+\.[^\s@]+/) != nil {
            kind = .email
        } else if url != nil || (sample.contains("://") && URL(string: sample, encodingInvalidCharacters: false)?.host != nil) {
            kind = .link
        } else {
            kind = .text
        }
        return make(kind, content, html: html)
    }

    @MainActor func write(to board: NSPasteboard, plain: Bool) -> Bool {
        guard byteCount <= Self.byteLimit else { return false }
        let item = NSPasteboardItem()
        if plain {
            guard !text.isEmpty, item.setString(text, forType: .string) else { return false }
        } else {
            switch content {
            case let .files(urls):
                guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
                board.clearContents()
                return board.writeObjects(urls as [NSURL])
            case let .image(data, type, _, _), let .document(data, type):
                guard item.setData(data, forType: .init(type)) else { return false }
            case let .string(value, rtf, url):
                if let html, !item.setData(html, forType: .html) { return false }
                if let rtf, !item.setData(rtf, forType: .rtf) { return false }
                if kind == .link, !item.setString(url ?? value, forType: .URL) { return false }
                if !text.isEmpty, !item.setString(text, forType: .string) { return false }
            }
        }
        board.clearContents()
        return board.writeObjects([item])
    }
}
