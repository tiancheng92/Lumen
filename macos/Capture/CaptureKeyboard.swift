import AppKit
import Carbon.HIToolbox

struct KeyboardState {
    private(set) var held = Set<Int>()

    mutating func update(_ type: CGEventType, key: Int, flags: NSEvent.ModifierFlags) {
        if type == .keyDown { held.insert(key) }
        if type == .keyUp { held.remove(key) }
        for (flag, left, right) in [(NSEvent.ModifierFlags.control, kVK_Control, kVK_RightControl),
                                    (.option, kVK_Option, kVK_RightOption), (.shift, kVK_Shift, kVK_RightShift),
                                    (.command, kVK_Command, kVK_RightCommand)] {
            if !flags.contains(flag) {
                held.remove(left)
                held.remove(right)
            } else if type == .flagsChanged && (key == left || key == right) {
                if held.contains(left) && held.contains(right) { held.remove(key) }
                else { held.insert(key) }
            } else if !held.contains(left) && !held.contains(right) {
                held.insert(left)
            }
        }
        // Arrow keys also carry the Fn flag without a physical Fn press.
        if type == .flagsChanged && key == kVK_Function && flags.contains(.function) { held.insert(key) }
        if !flags.contains(.function) { held.remove(kVK_Function) }
    }
}

struct KeycapRun {
    static let hold = 1.5
    static let fadeIn = 0.16
    static let fadeOut = 0.22

    struct Entry {
        let codes: Set<Int>
        var count = 1
        var appeared: TimeInterval
        var released: TimeInterval?
    }

    private(set) var entries: [Entry] = []
    private var remaining = Set<Int>()

    mutating func press(_ codes: Set<Int>, at now: TimeInterval, animated: Bool = true) {
        advance(to: now, animated: animated)
        remaining.removeAll()
        var appeared = now
        // A modifier followed by a key builds one chord. Keep any earlier repetitions intact.
        if let last = entries.last, last.released == nil, last.codes != codes {
            if last.count == 1 {
                appeared = entries.removeLast().appeared
            } else {
                entries[entries.count - 1].count -= 1
                entries[entries.count - 1].released = now
            }
        }
        if var last = entries.last, last.codes == codes {
            // A repeated key can arrive in the middle of its fade. Reverse it at the same opacity.
            if let released = last.released, now > released + Self.hold {
                let progress = (now - released - Self.hold) / Self.fadeOut
                last.appeared = now - Self.fadeIn * (1 - progress)
            }
            last.count += 1
            last.released = nil
            entries[entries.count - 1] = last
        } else {
            entries.append(Entry(codes: codes, appeared: appeared))
        }
    }

    mutating func release(_ held: Set<Int>, at now: TimeInterval) {
        guard !entries.isEmpty else { return }
        entries[entries.count - 1].released = now
        remaining = held
    }

    mutating func advance(to now: TimeInterval, animated: Bool = true) {
        let lifetime = Self.hold + (animated ? Self.fadeOut : 0)
        entries.removeAll { entry in
            guard let released = entry.released else { return false }
            return now >= released + lifetime
        }
        if entries.isEmpty && !remaining.isEmpty {
            entries.append(Entry(codes: remaining, appeared: now))
            remaining.removeAll()
        }
    }

    func nextChange(after now: TimeInterval, animated: Bool) -> TimeInterval? {
        guard let released = entries.first?.released else { return nil }
        let end = released + Self.hold
        guard animated, now >= end else { return end }
        // A later chord can start fading before the first has disappeared.
        let next = entries.lazy.compactMap(\.released).map { $0 + Self.hold }.first { $0 > now }
        return min(end + Self.fadeOut, next ?? .infinity)
    }
}

struct KeycapImage: Sendable {
    static let gap: CGFloat = 8
    static let height: CGFloat = 48

    let image: CGImage
    let appeared: TimeInterval
    let released: TimeInterval?
    var width: CGFloat { Self.height * CGFloat(image.width) / CGFloat(image.height) }

    func opacity(at time: TimeInterval) -> CGFloat {
        if let released, time >= released + KeycapRun.hold {
            let t = min(1, (time - released - KeycapRun.hold) / KeycapRun.fadeOut)
            return 1 - t * t
        }
        let t = min(1, max(0, (time - appeared) / KeycapRun.fadeIn))
        return 1 - (1 - t) * (1 - t)
    }

    func isAnimating(at time: TimeInterval) -> Bool {
        if time < appeared + KeycapRun.fadeIn { return true }
        guard let released else { return false }
        let start = released + KeycapRun.hold
        return time >= start && time < start + KeycapRun.fadeOut
    }
}

final class KeycapView: NSView {
    struct Legend {
        let name: String
        let symbol: String
        let width: CGFloat

        init(_ name: String, _ symbol: String = "", width: CGFloat = 42) {
            self.name = name
            self.symbol = symbol
            self.width = width
        }
    }

    static func legends(_ codes: Set<Int>) -> [Legend] {
        let modifiers = [kVK_Function, kVK_Control, kVK_RightControl, kVK_Option, kVK_RightOption, kVK_Shift,
                         kVK_RightShift, kVK_Command, kVK_RightCommand]
        let sorted = codes.sorted {
            (modifiers.firstIndex(of: $0) ?? 10, $0) < (modifiers.firstIndex(of: $1) ?? 10, $1)
        }
        return sorted.map { key in
            switch key {
            case kVK_Function: Legend("Fn")
            case kVK_Control, kVK_RightControl: Legend("Control", "⌃", width: 57)
            case kVK_Option, kVK_RightOption: Legend("Option", "⌥", width: 55)
            case kVK_Shift, kVK_RightShift: Legend("Shift", "⇧", width: 62)
            case kVK_Command, kVK_RightCommand: Legend("Command", "⌘", width: 74)
            case kVK_Space: Legend("空格 Space", "␣", width: 104)
            case kVK_Return, kVK_ANSI_KeypadEnter: Legend("回车 Return", "↩", width: 78)
            case kVK_Delete: Legend("删除 Delete", "⌫", width: 78)
            case kVK_ForwardDelete: Legend("向前删除", "⌦", width: 66)
            case kVK_Tab: Legend("Tab", "⇥", width: 51)
            case kVK_Escape: Legend("Esc", "⎋", width: 51)
            case kVK_CapsLock: Legend("Caps Lock", "⇪", width: 74)
            case kVK_LeftArrow: Legend("左", "←")
            case kVK_RightArrow: Legend("右", "→")
            case kVK_UpArrow: Legend("上", "↑")
            case kVK_DownArrow: Legend("下", "↓")
            default: Legend(Shortcut.keyName(key))
            }
        }
    }

    private(set) var caps = [Legend]()
    private var multiplier: NSAttributedString?
    private var codes = Set<Int>()
    private var count = 0
    private var bitmap: CGImage?

    func configure(_ codes: Set<Int>, count: Int) -> CGSize {
        if self.codes == codes && self.count == count { return bounds.size }
        self.codes = codes
        self.count = count
        bitmap = nil
        caps = Self.legends(codes)
        multiplier = count > 1 ? NSAttributedString(string: "×\(count)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 16, weight: .semibold),
            .foregroundColor: NSColor.white
        ]) : nil
        let extra = multiplier.map { ceil($0.size().width) + 18 } ?? 0
        needsDisplay = true
        let size = CGSize(width: caps.reduce(2) { $0 + $1.width + 4 } + extra, height: KeycapImage.height)
        setFrameSize(size)
        return size
    }

    func snapshot() -> CGImage? {
        if let bitmap { return bitmap }
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        bitmap = rep.cgImage
        return bitmap
    }

    func animate(_ entry: KeycapRun.Entry, at now: TimeInterval, animated: Bool) {
        guard let layer else { return }
        let fadeStart = (entry.released ?? .infinity) + KeycapRun.hold
        let showing = now < fadeStart
        guard animated && (!showing || now < entry.appeared + KeycapRun.fadeIn) else {
            layer.removeAnimation(forKey: "fade")
            return
        }
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = showing ? 0 : 1
        opacity.toValue = showing ? 1 : 0
        let factor: CGFloat = 0.96
        let dx = bounds.width * (0.5 - layer.anchorPoint.x) * (1 - factor)
        let dy = bounds.height * (0.5 - layer.anchorPoint.y) * (1 - factor)
        let small = CATransform3DScale(CATransform3DMakeTranslation(dx, dy, 0), factor, factor, 1)
        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = showing ? small : CATransform3DIdentity
        scale.toValue = showing ? CATransform3DIdentity : small
        let transition = CAAnimationGroup()
        transition.animations = [opacity, scale]
        transition.beginTime = layer.convertTime(showing ? entry.appeared : fadeStart, from: nil)
        transition.duration = showing ? KeycapRun.fadeIn : KeycapRun.fadeOut
        transition.timingFunction = CAMediaTimingFunction(name: showing ? .easeOut : .easeIn)
        transition.fillMode = .forwards
        transition.isRemovedOnCompletion = showing
        layer.add(transition, forKey: "fade")
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.intersection(bounds).fill(using: .copy)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let cs = CGColorSpaceCreateDeviceRGB()
        var x: CGFloat = 3
        for key in caps {
            let r = CGRect(x: x, y: 6, width: key.width, height: 39)
            let isModifier = !key.symbol.isEmpty && key.symbol != "␣" && key.name.count > 1
            let baseRect = r.insetBy(dx: -1, dy: -2).offsetBy(dx: 0, dy: -1)
            let basePath = CaptureChrome.continuousPath(in: baseRect, radius: 9)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 4,
                          color: NSColor.black.withAlphaComponent(0.42).cgColor)
            ctx.addPath(basePath)
            ctx.setFillColor(CaptureChrome.background.withAlphaComponent(0.98).cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            let facePath = CaptureChrome.continuousPath(in: r, radius: 8)
            ctx.saveGState()
            ctx.addPath(facePath)
            ctx.clip()
            let topColor = isModifier
                ? NSColor(srgbRed: 0.12, green: 0.16, blue: 0.25, alpha: 0.99).cgColor
                : NSColor(srgbRed: 0.135, green: 0.16, blue: 0.23, alpha: 0.99).cgColor
            let bottomColor = CaptureChrome.surface.withAlphaComponent(0.99).cgColor
            if let grad = CGGradient(colorsSpace: cs, colors: [topColor, bottomColor] as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(grad,
                                       start: CGPoint(x: r.minX, y: r.maxY),
                                       end: CGPoint(x: r.minX, y: r.minY), options: [])
            }
            // Subtle top catchlight simulating a sculpted keycap top edge.
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.16).cgColor)
            ctx.fill(CGRect(x: r.minX, y: r.maxY - 1, width: r.width, height: 1))
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(CaptureChrome.continuousPath(in: r.insetBy(dx: 0.4, dy: 0.4), radius: 7.6))
            ctx.setStrokeColor((isModifier ? LumenStyle.blue : NSColor.white)
                .withAlphaComponent(isModifier ? 0.30 : 0.18).cgColor)
            ctx.setLineWidth(0.8)
            ctx.strokePath()
            ctx.restoreGState()

            if key.symbol.isEmpty {
                label(key.name, size: key.name.count > 3 ? 11 : 20, alpha: 0.96, at: r.midX, r.midY)
            } else {
                let centered = key.name.count == 1 || key.symbol == "␣"
                let symbolX = centered ? r.midX : r.maxX - 16
                label(key.symbol, size: 17.5, alpha: 0.98, at: symbolX, r.midY + 7.5)
                label(key.name, size: 10.5, alpha: 0.72, at: r.midX, r.midY - 9)
            }
            x += key.width + 4
        }
        if let multiplier {
            let size = multiplier.size()
            let badge = CGRect(x: x + 2, y: 11, width: ceil(size.width) + 16, height: 28)
            let path = CaptureChrome.continuousPath(in: badge, radius: 10)
            ctx.saveGState()
            ctx.addPath(path)
            ctx.setFillColor(LumenStyle.primaryBlue.withAlphaComponent(0.92).cgColor)
            ctx.fillPath()
            ctx.addPath(CaptureChrome.continuousPath(in: badge.insetBy(dx: 0.4, dy: 0.4), radius: 9.6))
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
            ctx.setLineWidth(0.8)
            ctx.strokePath()
            ctx.restoreGState()
            multiplier.draw(at: CGPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2))
        }
    }

    private func label(_ text: String, size: CGFloat, alpha: CGFloat = 1, at x: CGFloat, _ y: CGFloat) {
        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(alpha)
        ])
        let s = label.size()
        label.draw(at: CGPoint(x: x - s.width / 2, y: y - s.height / 2))
    }
}
