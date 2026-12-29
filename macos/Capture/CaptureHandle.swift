import AppKit

enum CaptureHandle: CaseIterable {
    case nw, ne, sw, se, left, right, top, bottom

    @MainActor var cursor: NSCursor {
        switch self {
        case .top, .bottom: .resizeUpDown
        case .left, .right: .resizeLeftRight
        default: .crosshair
        }
    }

    func point(in r: CGRect) -> CGPoint {
        switch self {
        case .nw: CGPoint(x: r.minX, y: r.maxY)
        case .ne: CGPoint(x: r.maxX, y: r.maxY)
        case .sw: CGPoint(x: r.minX, y: r.minY)
        case .se: CGPoint(x: r.maxX, y: r.minY)
        case .left: CGPoint(x: r.minX, y: r.midY)
        case .right: CGPoint(x: r.maxX, y: r.midY)
        case .top: CGPoint(x: r.midX, y: r.maxY)
        case .bottom: CGPoint(x: r.midX, y: r.minY)
        }
    }

    static func hit(_ point: CGPoint, in r: CGRect) -> Self? {
        guard r.insetBy(dx: -6, dy: -6).contains(point) else { return nil }
        let x = min(5, r.width / 4), y = min(5, r.height / 4)
        let left = point.x <= r.minX + x, right = point.x >= r.maxX - x
        if point.y >= r.maxY - y { return left ? .nw : right ? .ne : .top }
        if point.y <= r.minY + y { return left ? .sw : right ? .se : .bottom }
        return left ? .left : right ? .right : nil
    }

    func resize(_ r: CGRect, dx: CGFloat, dy: CGFloat, in limits: CGRect) -> CGRect {
        var x = r.minX, y = r.minY, right = r.maxX, top = r.maxY
        let w = min(r.width, 2), h = min(r.height, 2)
        switch self {
        case .nw, .sw, .left: x = min(right - w, max(limits.minX, x + dx))
        case .ne, .se, .right: right = max(x + w, min(limits.maxX, right + dx))
        default: break
        }
        switch self {
        case .nw, .ne, .top: top = max(y + h, min(limits.maxY, top + dy))
        case .sw, .se, .bottom: y = min(top - h, max(limits.minY, y + dy))
        default: break
        }
        return CGRect(x: x, y: y, width: right - x, height: top - y)
    }

    static func move(_ r: CGRect, dx: CGFloat, dy: CGFloat, in limits: CGRect) -> CGRect {
        r.offsetBy(dx: min(limits.maxX - r.maxX, max(limits.minX - r.minX, dx)),
                   dy: min(limits.maxY - r.maxY, max(limits.minY - r.minY, dy)))
    }
}
