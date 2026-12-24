import CoreGraphics

actor CaptureStitch {
    struct Update: Sendable {
        enum State: Sendable { case first, unchanged, advanced, unmatched, limit }
        let state: State
        let width: Int
        let height: Int
        let thumbnail: CGImage?
    }

    private var previous = [UInt8]()
    private var strips = [(image: CGImage, preview: CGImage)]()
    private var tail: CGImage?
    private var height = 0
    private var colorSpace = CGColorSpaceCreateDeviceRGB()

    func append(_ image: CGImage) throws -> Update {
        try Task.checkCancellation()
        let w = image.width, h = image.height, columns = min(192, w)
        guard (8...16_384).contains(w), (24...16_384).contains(h), w * h <= 64 * 1024 * 1024 else {
            throw LumenError("长截图选区过大或过小，请重新框选。")
        }
        if let tail, tail.width != w || previous.count != columns * h {
            throw LumenError("截图尺寸发生变化，请重新框选。")
        }
        func update(_ state: Update.State, _ preview: CGImage? = nil) -> Update {
            Update(state: state, width: w, height: height, thumbnail: preview)
        }

        // Only downsample horizontally so the match stays accurate to a single source row.
        var gray = [UInt8](repeating: 0, count: columns * h)
        try gray.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: columns, height: h, bitsPerComponent: 8,
                                          bytesPerRow: columns, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                throw LumenError("无法分析滚动内容。")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: h))
        }

        if let last = tail {
            var top: Int32 = 0, bottom: Int32 = 0
            let delta = Int(lumen_scroll_match(previous, gray, Int32(columns), Int32(h), &top, &bottom))
            guard delta != 0 else { return update(.unchanged) }
            let start = Int(top) + delta, end = h - Int(bottom)
            guard delta > 0, top >= 0, bottom >= 0, start < end else { return update(.unmatched) }
            guard height + delta <= 32_768, w * (height + delta) <= 64 * 1024 * 1024 else { return update(.limit) }
            try Task.checkCancellation()

            // Cut inside matching content, keeping the first header and only the newest footer.
            let skip = h - last.height
            let seam = max(skip, (start + end) / 2)
            let offset = seam - delta
            guard seam <= end, let next = image.cropping(to: CGRect(x: 0, y: offset, width: w, height: h - offset)) else {
                return update(.unmatched)
            }
            if seam > skip {
                // Crops retain their full source. Detach the committed rows and cache their preview.
                guard let rows = last.cropping(to: CGRect(x: 0, y: 0, width: w, height: seam - skip)) else {
                    throw LumenError("无法裁切滚动内容。")
                }
                let strip = try draw(rows, width: w)
                let preview = w > 260 ? try draw(strip, width: 260) : strip
                strips.append((strip, preview))
            }
            tail = next
            height += delta
        } else {
            if let space = image.colorSpace, space.model == .rgb { colorSpace = space }
            tail = image
            height = h
        }
        previous = gray
        return try update(height == h ? .first : .advanced, compose(preview: true))
    }

    func render() throws -> CGImage { try compose(preview: false) }

    private func compose(preview: Bool) throws -> CGImage {
        guard let tail else { throw LumenError("还没有可拼接的截图。") }
        if !preview && strips.isEmpty { return tail }
        let scale = preview ? min(1, 260 / CGFloat(tail.width), 720 / CGFloat(height)) : 1
        let width = max(1, Int((CGFloat(tail.width) * scale).rounded()))
        let rows = max(1, Int((CGFloat(height) * scale).rounded()))
        let context = try bitmap(width: width, height: rows)
        var y = 0
        func place(_ source: CGImage, count: Int) {
            let top = (y * rows + height / 2) / height
            y += count
            let bottom = (y * rows + height / 2) / height
            if bottom > top {
                context.draw(source, in: CGRect(x: 0, y: rows - bottom, width: width, height: bottom - top))
            }
        }
        for part in strips { place(preview ? part.preview : part.image, count: part.image.height) }
        place(tail, count: tail.height)
        guard let image = context.makeImage() else { throw LumenError("无法合成长截图。") }
        return image
    }

    private func draw(_ rows: CGImage, width: Int) throws -> CGImage {
        let h = max(1, (rows.height * width + rows.width / 2) / rows.width)
        let context = try bitmap(width: width, height: h)
        context.draw(rows, in: CGRect(x: 0, y: 0, width: width, height: h))
        guard let image = context.makeImage() else { throw LumenError("无法复制滚动内容。") }
        return image
    }

    private func bitmap(width: Int, height: Int) throws -> CGContext {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw LumenError("无法分配长截图所需内存，请缩小选区。")
        }
        return context
    }
}
