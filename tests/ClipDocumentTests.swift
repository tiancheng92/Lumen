import Compression
import Foundation
import zlib

func testClipDocuments(directory: URL) async throws {
    let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let files = FileManager.default
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: folder) }
    func write(_ name: String, _ data: Data) throws -> URL {
        let url = folder.appendingPathComponent(name, isDirectory: false)
        try data.write(to: url)
        return url
    }
    func text(_ name: String, _ string: String) throws -> URL {
        try write(name, Data(string.utf8))
    }

    let samples = try [text("笔记.md", "项目流光"), text("数据.csv", "表格行,42"),
                       text("main.rs", "fn launch() {}"), text("对象.json", #"{"key":"值"}"#),
                       text("标题.html", "<b>页面内容</b>"), text("字体.rtf", #"{\rtf1\ansi\b Lumen}"#)]
    let content = await ClipDocuments.extract(samples)
    for part in ["项目流光", "表格行", "fn launch", "值", "页面内容", "Lumen"] {
        precondition(content.contains(part), "Missing \(part) from copied files")
    }
    precondition(!content.contains("<b>"))
    let big = try text("long.txt", String(repeating: "大", count: 50_000))
    let truncated = await ClipDocuments.extract([big])
    precondition(truncated.count == 32_768)
    let tooLarge = try write("oversize.txt", Data(repeating: 65, count: 8 * 1024 * 1024 + 1))
    let symlink = folder.appendingPathComponent("alias.md")
    try files.createSymbolicLink(at: symlink, withDestinationURL: samples[0])
    let ignored = try [folder, symlink, tooLarge, text(".env.local", "sensitive"),
                       text("credentials.json", "sensitive"), text("private.pem", "sensitive"),
                       text("broken.docx", "Invalid archive"), URL(string: "https://example.org/file.txt")!]
    let skipped = await ClipDocuments.extract(ignored)
    let beyondLimit = await ClipDocuments.extract(ignored + samples)
    let stale = await ClipDocuments.extract(samples, copiedAt: .distantPast)
    precondition(skipped.isEmpty && beyondLimit.isEmpty && stale.isEmpty)
    let changed = try text("change.txt", "old")
    let copiedAt = Date()
    try files.setAttributes([.modificationDate: copiedAt.addingTimeInterval(5)], ofItemAtPath: changed.path)
    let changedText = await ClipDocuments.extract([changed], copiedAt: copiedAt)
    precondition(changedText.isEmpty)

    let word = try write("Word.docx", officeSample("word/document.xml",
        #"<w:p xmlns:w="urn:w"><w:t>Word &amp; 流光</w:t><w:t>一闪</w:t></w:p>"#))
    let shared = try write("Shared.xlsx", officeSample("xl/sharedStrings.xml", "<sst><si><t>统计</t></si></sst>"))
    let sheet = try write("Sheet.xlsx", officeSample("xl/worksheets/sheet1.xml",
        #"<row><c t="s"><v>88</v></c><c><v>6479</v></c><c t="inlineStr"><is><t>单元格</t></is></c></row>"#))
    let slide = try write("Slides.pptx", officeSample("ppt/slides/slide1.xml",
        #"<a:p xmlns:a="urn:ppt"><a:t>演示内容</a:t></a:p>"#))
    let odt = try write("Open.odt", officeSample("content.xml", "<p>开放<span>文档</span></p>"))
    let office = await ClipDocuments.extract([word, shared, sheet, slide, odt])
    for part in ["Word & 流光一闪", "统计", "6479", "单元格", "演示内容", "开放文档"] {
        precondition(office.contains(part), "Missing \(part) from copied documents")
    }
    precondition(!office.contains("88"))
    let bad = try write("unsafe.docx", officeSample("word/document.xml",
        #"<!DOCTYPE p [<!ENTITY x "not allowed">]><p><t>&x;</t></p>"#))
    let unsafe = await ClipDocuments.extract([bad])
    precondition(unsafe.isEmpty)
}

// Minimal single-entry ZIP with real raw DEFLATE data, built entirely in memory.
private func officeSample(_ path: String, _ xml: String) -> Data {
    let name = Data(path.utf8), input = Data(xml.utf8)
    var compressed = Data(count: 1024)
    let size = compressed.withUnsafeMutableBytes { dest in
        input.withUnsafeBytes { source in
            compression_encode_buffer(dest.bindMemory(to: UInt8.self).baseAddress!, dest.count,
                source.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_ZLIB)
        }
    }
    precondition(size > 0)
    let crc = input.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(input.count)) }
    var archive = Data()
    func put<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { archive.append(contentsOf: $0) } }
    func header() {
        for field: UInt16 in [20, 0, 8, 0, 0] { put(field) }
        put(UInt32(crc)); put(UInt32(size)); put(UInt32(input.count)); put(UInt16(name.count)); put(UInt16(0))
    }
    put(UInt32(0x04034b50)); header(); archive.append(name); archive.append(compressed.prefix(size))
    let directory = archive.count
    put(UInt32(0x02014b50)); put(UInt16(20)); header(); archive.append(Data(count: 14)); archive.append(name)
    let length = archive.count - directory
    put(UInt32(0x06054b50)); put(UInt32(0)); put(UInt16(1)); put(UInt16(1))
    put(UInt32(length)); put(UInt32(directory)); put(UInt16(0))
    return archive
}
