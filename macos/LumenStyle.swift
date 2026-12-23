import SwiftUI

struct PanelAppearance: Equatable {
    static let standard = PanelAppearance(rawValue: "000000:47")!

    private var rgb: UInt32
    var transparency: Int

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 6, parts[0].allSatisfy(\.isHexDigit),
              let rgb = UInt32(parts[0], radix: 16), let amount = Int(parts[1]),
              (0...100).contains(amount) else { return nil }
        self.rgb = rgb
        transparency = amount
    }

    var rawValue: String { String(format: "%06X", rgb) + ":\(transparency)" }

    var color: Color {
        get {
            Color(red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
        }
        set {
            let c = newValue.resolve(in: EnvironmentValues())
            func byte(_ value: Float) -> UInt32 { UInt32((min(1, max(0, value)) * 255).rounded()) }
            rgb = byte(c.red) << 16 | byte(c.green) << 8 | byte(c.blue)
        }
    }

    var overlay: Color { color.opacity(1 - Double(transparency) / 100) }

    var scheme: ColorScheme {
        // Estimate the dark HUD material behind the tint before choosing text contrast.
        let c = overlay.resolve(in: EnvironmentValues())
        func blend(_ v: Float) -> Float { v * c.opacity + 0.23 * (1 - c.opacity) }
        let mixed = Color.Resolved(red: blend(c.red), green: blend(c.green), blue: blend(c.blue))
        let luminance = 0.2126 * mixed.linearRed + 0.7152 * mixed.linearGreen + 0.0722 * mixed.linearBlue
        return luminance > 0.18 ? .light : .dark
    }
}

enum LumenStyle {
    static let openDuration = 0.16
    static let closeDuration = 0.16
    static let panelRadius: CGFloat = 28
    static let panelShape = RoundedRectangle(cornerRadius: panelRadius, style: .continuous)
    static let control = RoundedRectangle(cornerRadius: 9, style: .continuous)
    static let card = RoundedRectangle(cornerRadius: 13, style: .continuous)
    static let background = Color(red: 0.065, green: 0.073, blue: 0.09)
    static let surface = Color(red: 0.105, green: 0.125, blue: 0.163)
    static let violet = Color(red: 0.72, green: 0.66, blue: 1)
    static let mint = Color(red: 0.38, green: 0.83, blue: 0.77)
    static let amber = Color(red: 0.97, green: 0.75, blue: 0.43)
    static let coral = Color(red: 1, green: 0.56, blue: 0.59)
    static let ink = Color(nsColor: .textColor)
    static let secondary = ink.opacity(0.68)
    static let primaryBlue = NSColor(srgbRed: 49/255, green: 103/255, blue: 185/255, alpha: 1)
    static let blue = NSColor(srgbRed: 0.58, green: 0.75, blue: 1, alpha: 1)
    static let primary = Color(nsColor: primaryBlue)
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? blue : primaryBlue
    })
    static let selection = accent.opacity(0.17)
    static let rowSelection = LinearGradient(colors: [accent.opacity(0.22), accent.opacity(0.10)],
                                             startPoint: .leading, endPoint: .trailing)
    static let feedback = Animation.easeOut(duration: 0.11)
}

struct LumenButton: ButtonStyle {
    enum Kind { case primary, secondary, icon }
    let kind: Kind
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    init(_ kind: Kind) { self.kind = kind }

    func makeBody(configuration: Configuration) -> some View {
        let primary = kind == .primary
        let icon = kind == .icon
        let pressed = configuration.isPressed
        let height: CGFloat = size == .large ? 34 : size == .small ? 25 : 30
        let fill = primary ? LumenStyle.primary : Color.primary.opacity(icon ? 0 : 0.075)
        let shape = LumenStyle.control
        return configuration.label
            .fontWeight(primary ? .semibold : .medium)
            .foregroundStyle(primary ? .white : LumenStyle.ink)
            .padding(.horizontal, icon ? 0 : size == .small ? 8 : 12)
            .frame(minWidth: height, minHeight: height)
            .background(fill, in: shape)
            .background(hovered && enabled && !primary ? Color.primary.opacity(0.075) : .clear, in: shape)
            .overlay {
                shape.fill(pressed ? .black.opacity(0.16) : hovered && enabled && primary ? .white.opacity(0.08) : .clear)
                shape.strokeBorder(primary ? Color.white.opacity(0.21) : Color.primary.opacity(icon ? 0 : 0.1), lineWidth: 0.7)
            }
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.48)
            .scaleEffect(pressed && !reduceMotion ? 0.975 : 1)
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: pressed)
            .onHover { hovered = $0 }
    }
}

struct LumenChoice: ViewModifier {
    let selected: Bool
    let group: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .foregroundStyle(selected ? Color.white : LumenStyle.secondary)
            .background {
                if selected {
                    LumenStyle.control.fill(LumenStyle.primary.gradient)
                        .overlay(LumenStyle.control.strokeBorder(.white.opacity(0.17), lineWidth: 0.7))
                        .matchedGeometryEffect(id: "selection", in: group)
                } else if hovered {
                    LumenStyle.control.fill(.primary.opacity(0.06))
                }
            }
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: selected)
            .onHover { hovered = $0 }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension NSView {
    func stopLumenMotion() {
        layer?.removeAnimation(forKey: "lumen.page")
        layer?.removeAnimation(forKey: "lumen.visibility")
        layer?.sublayers?.first { $0.name == "lumen.glint" }?.removeFromSuperlayer()
    }

    func animateLumen(opening: Bool) {
        let current = opening && layer?.animation(forKey: "lumen.visibility") == nil ? nil : layer?.presentation()
        stopLumenMotion()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        wantsLayer = true
        guard let layer else { return }

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = current?.opacity ?? (opening ? 0.38 : 1)
        fade.toValue = opening ? 1 : 0
        fade.duration = opening ? 0.10 : LumenStyle.closeDuration
        fade.fillMode = .forwards
        fade.timingFunction = CAMediaTimingFunction(name: opening ? .easeOut : .easeIn)
        let zoom = CABasicAnimation(keyPath: "transform")
        let scale: CGFloat = opening ? 0.984 : 0.982
        let dx = bounds.width * (0.5 - layer.anchorPoint.x) * (1 - scale)
        let dy = bounds.height * (0.5 - layer.anchorPoint.y) * (1 - scale)
        let small = CATransform3DScale(CATransform3DMakeTranslation(dx, dy, 0), scale, scale, 1)
        zoom.fromValue = current?.transform ?? (opening ? small : CATransform3DIdentity)
        zoom.toValue = opening ? CATransform3DIdentity : small
        let motion = CAAnimationGroup()
        motion.duration = opening ? LumenStyle.openDuration : LumenStyle.closeDuration
        zoom.duration = motion.duration
        zoom.timingFunction = opening ? CAMediaTimingFunction(controlPoints: 0.2, 0.84, 0.32, 1)
            : CAMediaTimingFunction(controlPoints: 0.42, 0, 0.78, 0.48)
        motion.animations = [fade, zoom]
        motion.fillMode = .forwards
        motion.isRemovedOnCompletion = opening
        layer.add(motion, forKey: "lumen.visibility")

        guard !bounds.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let outline = LumenStyle.panelShape.inset(by: 1).path(in: bounds)
        let rim = CAShapeLayer()
        rim.frame = bounds
        rim.path = outline.cgPath
        rim.fillColor = nil
        rim.strokeColor = NSColor.white.cgColor
        rim.lineWidth = 1.6
        rim.contentsScale = window?.backingScaleFactor ?? 2
        rim.shadowOpacity = 0.6
        rim.shadowRadius = 3
        rim.shadowOffset = .zero
        rim.shadowPath = outline.cgPath.copy(strokingWithWidth: rim.lineWidth, lineCap: .round, lineJoin: .round, miterLimit: 1)
        let track = CAReplicatorLayer()
        track.name = "lumen.glint"
        track.frame = bounds
        track.cornerRadius = LumenStyle.panelRadius
        track.cornerCurve = .continuous
        track.masksToBounds = true
        track.mask = rim
        track.zPosition = 1
        let duration = opening ? 0.44 : LumenStyle.closeDuration * 0.85
        track.instanceCount = 5
        track.instanceDelay = duration * 0.016
        track.instanceAlphaOffset = -0.2
        track.instanceRedOffset = -0.18
        track.instanceGreenOffset = -0.12
        layer.addSublayer(track)

        // From the right midpoint, the top midpoint is three quarters clockwise or one quarter back.
        let path = opening ? outline : Path(NSBezierPath(cgPath: outline.cgPath).reversed.cgPath)
        let start: CGFloat = opening ? 0.75 : 0.25
        var lap = path.trimmedPath(from: start, to: 1)
        lap.addPath(path.trimmedPath(from: 0, to: start))

        let light = CAGradientLayer()
        let diameter = (bounds.width + bounds.height) * 0.15
        light.bounds.size = CGSize(width: diameter, height: diameter)
        light.position = lap.currentPoint ?? .zero
        light.type = .radial
        light.startPoint = CGPoint(x: 0.5, y: 0.5)
        light.endPoint = CGPoint(x: 1, y: 1)
        light.colors = [NSColor.white, LumenStyle.blue, LumenStyle.primaryBlue, .clear].map(\.cgColor)
        light.locations = [0, 0.18, 0.45, 0.85]
        track.addSublayer(light)
        let sweep = CAKeyframeAnimation(keyPath: "position")
        sweep.path = lap.cgPath
        sweep.calculationMode = .paced
        sweep.duration = duration
        let fadeTail = CAKeyframeAnimation(keyPath: "opacity")
        fadeTail.values = [0, 0.95, 0.85, 0]
        fadeTail.keyTimes = [0, 0.08, 0.78, 1]
        fadeTail.duration = duration + Double(track.instanceCount) * track.instanceDelay
        track.opacity = 0
        CATransaction.setCompletionBlock { [weak track] in track?.removeFromSuperlayer() }
        light.add(sweep, forKey: "sweep")
        track.add(fadeTail, forKey: "tail")
        CATransaction.commit()
    }
}

private struct PanelGlass: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let glass = NSVisualEffectView()
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.appearance = NSAppearance(named: .darkAqua)
        glass.wantsLayer = true
        glass.layer?.cornerRadius = LumenStyle.panelRadius
        glass.layer?.cornerCurve = .continuous
        glass.layer?.masksToBounds = true
        return glass
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

struct PageMotion: ViewModifier {
    let depth: Int?
    var initial = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start: CGFloat = 0
    @State private var lastDepth = 0
    @State private var trigger = false

    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: CGFloat.zero, trigger: trigger) { [start] view, progress in
                view.offset(x: start * progress).opacity(1 - 0.45 * progress)
            } keyframes: { _ in
                MoveKeyframe(CGFloat(1))
                CubicKeyframe(CGFloat.zero, duration: 0.17, startVelocity: -13, endVelocity: 0)
            }
            .onChange(of: depth, initial: initial) { old, new in
                guard !reduceMotion, let new else { return }
                start = new < (old ?? lastDepth) ? -10 : 10
                lastDepth = new
                trigger.toggle()
            }
    }
}

extension View {
    func lumenPanel(_ appearance: PanelAppearance) -> some View {
        let shape = LumenStyle.panelShape
        let scheme = appearance.scheme
        return background(appearance.overlay)
            .background(PanelGlass())
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .environment(\.colorScheme, scheme)
            .tint(LumenStyle.accent)
    }

    func lumenCard() -> some View {
        background(LumenStyle.surface, in: LumenStyle.card)
            .overlay(LumenStyle.card.strokeBorder(.white.opacity(0.09), lineWidth: 0.8).allowsHitTesting(false))
    }

    func lumenSegment(selected: Bool, in group: Namespace.ID) -> some View {
        padding(.horizontal, 11).frame(height: 28)
            .modifier(LumenChoice(selected: selected, group: group))
    }

    func lumenKey() -> some View {
        font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 4).frame(minWidth: 18).frame(height: 18)
            .background(.foreground.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.foreground.opacity(0.18), lineWidth: 0.6))
            .opacity(0.88)
    }

    func lumenFooter() -> some View {
        padding(.leading, 16).padding(.trailing, 12).frame(height: 50)
            .background(WindowDragArea())
            .background(Color.primary.opacity(0.025))
            .overlay(alignment: .top) { Divider() }
    }
}
