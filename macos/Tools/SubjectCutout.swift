import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Vision

struct CutoutOutput: @unchecked Sendable {
    let original: CGImage
    let full: CGImage
    let trimmed: CGImage
    let instanceCount: Int
}

enum SubjectCutout {
    static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff", "tif", "bmp"
    ]

    private static let maxDimension = 4096

    static func supportsFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return supportedExtensions.contains(url.pathExtension.lowercased())
    }

    static func loadCGImage(from url: URL) throws -> CGImage {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw LumenError("无法读取所选图片文件")
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw LumenError("不支持的图片格式或文件已损坏")
        }
        return try decodeImage(from: source)
    }

    static func loadCGImage(from data: Data) throws -> CGImage {
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw LumenError("无法解析图片数据")
        }
        return try decodeImage(from: source)
    }

    static func loadFromPasteboard(_ board: NSPasteboard = .general) -> (image: CGImage, label: String)? {
        // Check file URLs first: Finder places both public.file-url and a low-res file icon TIFF on the pasteboard.
        if board.types?.contains(.fileURL) == true {
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
               let first = urls.first(where: supportsFile),
               let image = try? loadCGImage(from: first) {
                return (image, first.lastPathComponent)
            }
            return nil
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .png,
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.heic.identifier),
            NSPasteboard.PasteboardType(UTType.webP.identifier),
            .tiff
        ]
        for type in imageTypes {
            if let data = board.data(forType: type), let image = try? loadCGImage(from: data) {
                return (image, "剪贴板图片")
            }
        }
        if let nsImage = NSImage(pasteboard: board),
           let tiff = nsImage.tiffRepresentation,
           let image = try? loadCGImage(from: tiff) {
            return (image, "剪贴板图片")
        }
        return nil
    }

    private static func decodeImage(from source: CGImageSource) throws -> CGImage {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let pixelW = (properties?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let pixelH = (properties?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let maxSide = max(pixelW, pixelH)
        let targetMax = maxSide > 0 ? min(maxDimension, maxSide) : maxDimension
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMax
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw LumenError("无法解码图片内容")
        }
        return image
    }

    static func removeBackground(from image: CGImage) throws -> CutoutOutput {
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        let request = VNGenerateForegroundInstanceMaskRequest()
        do {
            try handler.perform([request])
        } catch {
            LumenLog.ocr.error("Vision subject cutout failed, code \((error as NSError).code)")
            throw LumenError("主体识别失败，请尝试换一张前景更清晰的图片")
        }
        guard let observation = request.results?.first, !observation.allInstances.isEmpty else {
            throw LumenError("未识别到可分离的前景主体")
        }
        let pixelBuffer: CVPixelBuffer
        do {
            pixelBuffer = try observation.generateMaskedImage(
                ofInstances: observation.allInstances,
                from: handler,
                croppedToInstancesExtent: false
            )
        } catch {
            LumenLog.ocr.error("Vision mask render failed, code \((error as NSError).code)")
            throw LumenError("生成透明遮罩失败，请重试")
        }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = CIContext(options: [.workingColorSpace: colorSpace])
        guard let full = context.createCGImage(ciImage, from: ciImage.extent) else {
            throw LumenError("无法渲染透明背景图片")
        }
        let trimmed = trimTransparentEdges(full, padding: 4) ?? full
        return CutoutOutput(original: image, full: full, trimmed: trimmed, instanceCount: observation.allInstances.count)
    }

    static func trimTransparentEdges(_ image: CGImage, alphaThreshold: UInt8 = 6, padding: Int = 4) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: &buffer, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: info) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1
        for y in 0..<height {
            let rowOffset = y * bytesPerRow
            for x in 0..<width {
                let alpha = buffer[rowOffset + x * 4 + 3]
                if alpha > alphaThreshold {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let pad = max(0, padding)
        let cropX = max(0, minX - pad)
        let cropY = max(0, minY - pad)
        let cropMaxX = min(width - 1, maxX + pad)
        let cropMaxY = min(height - 1, maxY + pad)
        let cropRect = CGRect(x: cropX, y: cropY, width: cropMaxX - cropX + 1, height: cropMaxY - cropY + 1)
        if cropRect.width == CGFloat(width) && cropRect.height == CGFloat(height) { return image }
        return image.cropping(to: cropRect)
    }

    static func pngData(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw LumenError("无法创建 PNG 编码器")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw LumenError("透明 PNG 编码失败")
        }
        return data as Data
    }

    @MainActor
    static func copy(_ image: CGImage, to board: NSPasteboard = .general) -> Bool {
        guard let data = try? pngData(image) else { return false }
        board.clearContents()
        return board.setData(data, forType: .png)
    }

    @MainActor
    static func saveAs(_ image: CGImage, baseName: String = "抠图", in window: NSWindow? = nil) {
        let dialog = NSSavePanel()
        dialog.directoryURL = .downloadsDirectory
        dialog.allowedContentTypes = [.png]
        dialog.canCreateDirectories = true
        let clean = baseName.isEmpty ? "抠图" : (baseName as NSString).deletingPathExtension
        dialog.nameFieldStringValue = "\(clean)-cutout.png"
        let write: (URL) -> Void = { url in
            do { try pngData(image).write(to: url, options: .atomic) }
            catch { NSAlert(error: error).runModal() }
        }
        if let window {
            dialog.beginSheetModal(for: window) { response in
                if response == .OK, let url = dialog.url { write(url) }
            }
        } else if dialog.runModal() == .OK, let url = dialog.url {
            write(url)
        }
    }
}
