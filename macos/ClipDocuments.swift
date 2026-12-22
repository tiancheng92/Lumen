import Compression
import Darwin
import Foundation
import UniformTypeIdentifiers

enum ClipDocuments {
    private static let fileLimit = 8 * 1024 * 1024
    private static let characterLimit = 32_768
    private static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "log", "csv", "tsv", "json", "jsonl", "xml", "yaml", "yml",
        "toml", "ini", "conf", "sql", "sh", "zsh", "bash", "swift", "rs", "go", "py", "js",
        "ts", "tsx", "jsx", "vue", "java", "kt", "cs", "rb", "php", "css", "srt", "vtt"
    ]

    static func extract(_ urls: [URL], copiedAt: Date = .now) -> String {
        var result = ""
        var bytesLeft = 2 * fileLimit
        for url in urls.prefix(8) {
            guard !Task.isCancelled else { return "" }
            if result.count >= characterLimit || bytesLeft <= 0 { break }
            let text = autoreleasepool {
                guard let decode = decoder(url),
                      let data = read(url, copiedAt: copiedAt, budget: &bytesLeft),
                      !Task.isCancelled else { return "" }
                return decode(data).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if text.isEmpty { continue }
            if !result.isEmpty { result.append("\n") }
            result += text.prefix(characterLimit - result.count)
        }
        return Task.isCancelled ? "" : result
    }

    private static func decoder(_ url: URL) -> ((Data) -> String)? {
        guard !url.pathComponents.contains(where: { $0.hasPrefix(".") }) else { return nil }
        let name = url.lastPathComponent.lowercased()
        let sensitive = ["credential", "password", "passwd", "secret", "token", "private_key",
                         "private-key", "privatekey", "id_rsa", "id_ed25519", "keychain",
                         "accesskey", "access_key", "service-account", "密钥", "密码"]
        guard !sensitive.contains(where: { name.contains($0) }),
              !["auth", "oauth", "key", "keys"].contains(url.deletingPathExtension().lastPathComponent.lowercased()),
              !name.hasPrefix("env."), !name.contains(".env.") else { return nil }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "pdf": return ClipRecognition.pdf
        case "rtf": return ClipMarkup.richText
        case "htm", "html", "xhtml": return ClipMarkup.text
        case "docx", "xlsx", "pptx", "odt", "ods", "odp":
            return { OfficeText().extract($0, format: ext, limit: characterLimit) }
        case "pem", "key", "p12", "pfx", "env", "mobileprovision", "ovpn", "kdbx": return nil
        case "":
            guard ["readme", "license", "makefile", "dockerfile"].contains(name) else { return nil }
            return ClipMarkup.plainText
        default:
            if textExtensions.contains(ext) { return ClipMarkup.plainText }
            guard let type = UTType(filenameExtension: ext) else { return nil }
            if type.conforms(to: .image) { return { (try? ClipRecognition.image($0)) ?? "" } }
            guard type.conforms(to: .text) else { return nil }
            return ClipMarkup.plainText
        }
    }

    static func read(_ url: URL, copiedAt: Date, budget: inout Int) -> Data? {
        guard url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              !url.path.utf8.contains(0) else { return nil }
        // macOS exposes /var and /tmp as symlinks. Only expand these known aliases.
        let path = url.path
        let localPath = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        var volume = statfs()
        var initial = stat()
        let limit = min(budget, fileLimit)
        func eligible(_ info: stat) -> Bool {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0,
                  info.st_size > 0, info.st_size <= limit else { return false }
            return [info.st_mtimespec, info.st_ctimespec].allSatisfy {
                Double($0.tv_sec) + Double($0.tv_nsec) / 1e9 <= copiedAt.timeIntervalSince1970
            }
        }
        guard lstat(localPath, &initial) == 0, eligible(initial),
              statfs(localPath, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let fd = open(localPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var current = stat()
        func unchanged() -> Bool {
            fstat(fd, &current) == 0 && current.st_dev == initial.st_dev && current.st_ino == initial.st_ino
                && current.st_size == initial.st_size && eligible(current)
                && current.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec
                && current.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec
        }
        let size = Int(initial.st_size)
        guard unchanged() else { return nil }
        budget -= size
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: size), data.count == size, unchanged() else { return nil }
        return data
    }
}

// Read selected XML parts directly from the ZIP central directory. Never extract
// paths to disk or load document relationships, macros or external resources.
private final class OfficeText: NSObject, XMLParserDelegate {
    private var result = ""
    private var remaining = 0
    private var inText = false
    private var sharedIndex = false
    private var openDocument = false

    func extract(_ archive: Data, format: String, limit: Int) -> String {
        remaining = limit
        openDocument = format.hasPrefix("od")
        func wanted(_ name: String) -> Bool {
            switch format {
            case "docx": return name == "word/document.xml"
            case "xlsx": return name == "xl/sharedStrings.xml" || name.wholeMatch(of: /xl\/worksheets\/sheet[0-9]+\.xml/) != nil
            case "pptx": return name.wholeMatch(of: /ppt\/slides\/slide[0-9]+\.xml/) != nil
            default: return name == "content.xml"
            }
        }
        // Bounds are checked for each whole fixed-size header before reading fields.
        func short(_ index: Int) -> Int {
            archive.withUnsafeBytes { Int(UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: index, as: UInt16.self))) }
        }
        func long(_ index: Int) -> Int {
            archive.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: index, as: UInt32.self))) }
        }
        guard let end = archive.range(of: Data([0x50, 0x4b, 5, 6]), options: .backwards,
                                      in: max(0, archive.count - 65_557)..<archive.count)?.lowerBound,
              end + 22 <= archive.count, end + 22 + short(end + 20) == archive.count,
              short(end + 10) <= 4096 else { return "" }
        var offset = long(end + 16)
        var budget = 8 * 1024 * 1024
        for _ in 0..<short(end + 10) {
            guard !Task.isCancelled else { return "" }
            if remaining == 0 || budget <= 0 { break }
            guard offset + 46 <= end, long(offset) == 0x02014b50 else { return "" }
            let nameEnd = offset + 46 + short(offset + 28)
            let next = nameEnd + short(offset + 30) + short(offset + 32)
            guard next <= end else { return "" }
            defer { offset = next }
            guard short(offset + 28) <= 128, short(offset + 8) & 1 == 0,
                  wanted(String(decoding: archive[(offset + 46)..<nameEnd], as: UTF8.self)) else { continue }
            let compressed = long(offset + 20), size = long(offset + 24), header = long(offset + 42)
            guard size > 0, compressed > 0, max(size, compressed) <= budget, header + 30 <= end,
                  long(header) == 0x04034b50 else { continue }
            let start = header + 30 + short(header + 26) + short(header + 28)
            guard start + compressed <= end else { continue }
            budget -= max(size, compressed)
            let xml: Data
            switch short(offset + 10) {
            case 0 where size == compressed:
                xml = archive.subdata(in: start..<(start + size))
            case 8:
                var buffer = Data(count: size + 1)
                let count = archive.withUnsafeBytes { source in
                    buffer.withUnsafeMutableBytes { target in
                        compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, size + 1,
                            source.bindMemory(to: UInt8.self).baseAddress! + start, compressed, nil, COMPRESSION_ZLIB)
                    }
                }
                guard count == size else { continue }
                buffer.removeLast()
                xml = buffer
            default: continue
            }
            guard !xml.contains(0), xml.range(of: Data("<!DOCTYPE".utf8)) == nil else { continue }
            let parser = XMLParser(data: xml)
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            parser.externalEntityResolvingPolicy = .never
            parser.delegate = self
            inText = false
            sharedIndex = false
            if !parser.parse() && remaining > 0 { return "" }
            append("\n")
        }
        return Task.isCancelled ? "" : result
    }

    private func append(_ value: String) {
        let part = value.prefix(remaining)
        result += part
        remaining -= part.count
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        if Task.isCancelled || remaining == 0 { parser.abortParsing(); return }
        if openDocument {
            if element == "p" || element == "h" { inText = true }
        } else {
            if element == "c" { sharedIndex = attributes["t"] == "s" }
            if element == "t" || (element == "v" && !sharedIndex) { inText = true }
        }
        if element == "tab" || element == "br" { append(" ") }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { append(string) }
        if Task.isCancelled || remaining == 0 { parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if openDocument ? (element == "p" || element == "h") : (element == "t" || element == "v") { inText = false }
        if ["p", "h", "c", "si"].contains(element) { append("\n") }
    }
}
