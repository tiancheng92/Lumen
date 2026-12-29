import CoreGraphics

struct AssistantCoordinateTransform: Sendable {
    let quartzRect: CGRect
    let imageSize: CGSize
    let primaryHeight: CGFloat

    init(quartzRect: CGRect, pixels: CGSize, primaryHeight: CGFloat) {
        self.quartzRect = quartzRect
        let scale = min(1, 2048 / max(1, pixels.width, pixels.height))
        imageSize = CGSize(width: (pixels.width * scale).rounded(), height: (pixels.height * scale).rounded())
        self.primaryHeight = primaryHeight
    }

    func quartz(_ normalized: CGPoint) -> CGPoint {
        CGPoint(x: quartzRect.minX + min(1000, max(0, normalized.x)) * quartzRect.width / 1000,
                y: quartzRect.minY + min(1000, max(0, normalized.y)) * quartzRect.height / 1000)
    }

    func normalized(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - quartzRect.minX) * 1000 / quartzRect.width,
                y: (point.y - quartzRect.minY) * 1000 / quartzRect.height)
    }

    func pixel(_ point: CGPoint) -> CGPoint {
        let p = normalized(point)
        return CGPoint(x: p.x * imageSize.width / 1000, y: p.y * imageSize.height / 1000)
    }

    func appKit(_ point: CGPoint, origin: CGPoint = .zero) -> CGPoint {
        CGPoint(x: point.x - origin.x, y: primaryHeight - point.y - origin.y)
    }

    func quartzFromAppKit(_ point: CGPoint, origin: CGPoint = .zero) -> CGPoint {
        CGPoint(x: point.x + origin.x, y: primaryHeight - point.y - origin.y)
    }

    func checkedPoint(_ normalized: CGPoint) throws -> CGPoint {
        guard (0...1000).contains(normalized.x), (0...1000).contains(normalized.y), !quartzRect.isEmpty
        else { throw LumenError("定位点超出截图范围，已取消操作。") }
        let point = quartz(normalized)
        // A normalized 1000 is the final pixel, never the adjacent display.
        return CGPoint(x: min(point.x, quartzRect.maxX - min(1, quartzRect.width)),
                       y: min(point.y, quartzRect.maxY - min(1, quartzRect.height)))
    }

    static func unchanged(_ before: CGRect, _ after: CGRect) -> Bool {
        abs(before.minX - after.minX) <= 4 && abs(before.minY - after.minY) <= 4 &&
            abs(before.maxX - after.maxX) <= 4 && abs(before.maxY - after.maxY) <= 4
    }
}
