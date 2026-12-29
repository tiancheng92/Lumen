import CoreImage.CIFilterBuiltins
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
    static func qrCode(_ url: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }

    static let openDuration = 0.20
    static let closeDuration = 0.15
    static let pageDuration = 0.20
    static let pageVelocity: CGFloat = -13
    static let pageDistance: CGFloat = 14
    static let pageFade = 0.45
    static let panelRadius: CGFloat = 28
    static let panelShape = RoundedRectangle(cornerRadius: panelRadius, style: .continuous)
    static let control = RoundedRectangle(cornerRadius: 9, style: .continuous)
    static let card = RoundedRectangle(cornerRadius: 16, style: .continuous)
    static let background = Color(red: 0.048, green: 0.058, blue: 0.093)
    static let surface = Color(red: 0.094, green: 0.115, blue: 0.17)
    static let sky = Color(red: 0.35, green: 0.72, blue: 1)
    static let mint = Color(red: 0.32, green: 0.86, blue: 0.81)
    static let amber = Color(red: 0.97, green: 0.75, blue: 0.43)
    static let coral = Color(red: 1, green: 0.56, blue: 0.59)
    static let ink = Color(nsColor: .textColor)
    static let secondary = ink.opacity(0.72)
    static let primaryBlue = NSColor(srgbRed: 49/255, green: 103/255, blue: 185/255, alpha: 1)
    static let blue = NSColor(srgbRed: 0.58, green: 0.75, blue: 1, alpha: 1)
    static let primary = Color(nsColor: primaryBlue)
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? blue : primaryBlue
    })
    static let cardSurface = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(surface) : .white
    })
    static let selection = accent.opacity(0.17)
    static let spectrum = LinearGradient(colors: [mint, Color(nsColor: blue), Color(red: 0.71, green: 0.63, blue: 1)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)
    static var filledControl: some View {
        control.fill(spectrum).overlay(control.fill(Color(red: 0, green: 0.07, blue: 0.58).opacity(0.51)))
    }
    static var headerLight: some View {
        LinearGradient(colors: [accent.opacity(0.11), sky.opacity(0.045), .clear],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    static let rim = LinearGradient(colors: [.white.opacity(0.25), .white.opacity(0.07), .white.opacity(0.12)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing)
    static let rowSelection = LinearGradient(colors: [accent.opacity(0.29), sky.opacity(0.16), accent.opacity(0.09)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing)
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
        let shape = LumenStyle.control
        return configuration.label
            .fontWeight(primary ? .semibold : .medium)
            .foregroundStyle(primary ? Color.white : LumenStyle.ink)
            .padding(.horizontal, icon ? 0 : size == .small ? 8 : 12)
            .frame(minWidth: height, minHeight: height)
            .background {
                if primary {
                    LumenStyle.filledControl
                    if enabled && !reduceMotion {
                        let direction: CGFloat = hovered ? 1 : -1
                        LinearGradient(colors: [.clear, .white.opacity(0.22), .clear],
                                       startPoint: UnitPoint(x: 0.36, y: 0.35), endPoint: UnitPoint(x: 0.64, y: 0.65))
                            .visualEffect { view, proxy in
                                view.offset(x: direction * proxy.size.width)
                            }
                            .clipShape(shape)
                            .animation(hovered ? .easeOut(duration: 0.38) : nil, value: hovered)
                    }
                }
                else if !icon { shape.fill(Color.primary.opacity(0.075)) }
            }
            .background(hovered && enabled && !primary ? Color.primary.opacity(0.075) : .clear, in: shape)
            .overlay {
                shape.fill(pressed ? .black.opacity(0.16) : hovered && enabled && primary ? .white.opacity(0.08) : .clear)
                if primary { shape.strokeBorder(LumenStyle.rim, lineWidth: 1) }
                else if !icon { shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.7) }
            }
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.48)
            .scaleEffect(pressed && !reduceMotion ? 0.975 : 1)
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: pressed)
            .onHover { hovered = $0 }
    }
}

struct LumenSegments<Selection: Equatable, Content: View>: View {
    let selection: Selection
    let spacing: CGFloat
    @ViewBuilder let content: (Namespace.ID) -> Content
    @Namespace private var group
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: spacing) { content(group) }
            .background {
                // Keep the moving highlight behind every label it crosses.
                LumenStyle.filledControl
                    .overlay(LumenStyle.control.strokeBorder(LumenStyle.rim, lineWidth: 1))
                    .shadow(color: LumenStyle.primary.opacity(0.38), radius: 4, y: 1)
                    .matchedGeometryEffect(id: "selection", in: group, isSource: false)
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0), value: selection)
    }
}

private struct LumenChoice: ViewModifier {
    let selected: Bool
    let group: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .foregroundStyle(selected ? Color.white : LumenStyle.secondary)
            .background {
                if selected {
                    Color.clear.matchedGeometryEffect(id: "selection", in: group)
                } else if hovered {
                    LumenStyle.control.fill(.primary.opacity(0.06))
                }
            }
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
            .onHover { hovered = $0 }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private extension CAAnimation {
    func matchRefreshRate(of screen: NSScreen?) {
        guard let hz = screen?.maximumFramesPerSecond, hz > 60 else { return }
        preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: Float(hz), preferred: Float(hz))
    }
}

extension NSView {
    func stopLumenMotion() {
        (window as? SearchPanel)?.animatedPage?.removeAnimation(forKey: "lumen.page")
        (window as? SearchPanel)?.animatedPage?.removeAnimation(forKey: "lumen.tab")
        layer?.removeAnimation(forKey: "lumen.visibility")
        glint?.removeFromSuperlayer()
    }

    private var glint: CALayer? { layer?.sublayers?.first { $0.name == "lumen.glint" } }

    func fitLumenGlint() {
        guard let layer, let glint, glint.bounds.size != bounds.size else { return }
        let tail = glint.animation(forKey: "tail")
        glint.removeFromSuperlayer()
        guard let tail, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // Keep the sweep on its original clock when switching between the panel and the wide card strip.
        addGlint(to: layer, opening: tail.duration > LumenStyle.closeDuration, start: tail.beginTime)
    }

    func animateLumen(opening: Bool, completion: (@MainActor @Sendable () -> Void)? = nil) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            stopLumenMotion()
            completion?()
            return
        }
        wantsLayer = true
        guard let layer else { completion?(); return }
        let current = layer.animation(forKey: "lumen.visibility") == nil ? nil : layer.presentation()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = current?.opacity ?? (opening ? 0.24 : 1)
        fade.toValue = opening ? 1 : 0
        fade.duration = opening ? 0.11 : LumenStyle.closeDuration
        fade.fillMode = .forwards
        fade.timingFunction = CAMediaTimingFunction(name: opening ? .easeOut : .easeIn)
        let zoom = CABasicAnimation(keyPath: "transform")
        let scale: CGFloat = opening ? 0.97 : 0.978
        let dx = bounds.width * (0.5 - layer.anchorPoint.x) * (1 - scale)
        let dy = bounds.height * (0.5 - layer.anchorPoint.y) * (1 - scale) + (opening ? 7 : 5)
        let small = CATransform3DScale(CATransform3DMakeTranslation(dx, dy, 0), scale, scale, 1)
        zoom.fromValue = current?.transform ?? (opening ? small : CATransform3DIdentity)
        zoom.toValue = opening ? CATransform3DIdentity : small
        let motion = CAAnimationGroup()
        motion.duration = opening ? LumenStyle.openDuration : LumenStyle.closeDuration
        zoom.duration = motion.duration
        zoom.timingFunction = opening ? CAMediaTimingFunction(controlPoints: 0.18, 0.79, 0.26, 1)
            : CAMediaTimingFunction(controlPoints: 0.36, 0, 0.75, 0.42)
        motion.animations = [fade, zoom]
        motion.fillMode = .forwards
        motion.isRemovedOnCompletion = opening
        motion.matchRefreshRate(of: window?.screen)
        CATransaction.begin()
        if let completion { CATransaction.setCompletionBlock { DispatchQueue.main.async(execute: completion) } }
        layer.add(motion, forKey: "lumen.visibility")
        CATransaction.commit()

        // An interrupted sweep stays on its current path instead of flashing back to the start.
        guard !bounds.isEmpty, glint == nil else { return }
        addGlint(to: layer, opening: opening, start: layer.convertTime(CACurrentMediaTime(), from: nil))
    }

    private func addGlint(to layer: CALayer, opening: Bool, start: CFTimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let outline = LumenStyle.panelShape.inset(by: 1).path(in: bounds)
        let rim = CAShapeLayer()
        rim.frame = bounds
        rim.path = outline.cgPath
        rim.fillColor = nil
        rim.strokeColor = NSColor.white.cgColor
        rim.lineWidth = 1.8
        rim.contentsScale = window?.backingScaleFactor ?? 2
        rim.shadowOpacity = 1
        rim.shadowRadius = 4
        rim.shadowOffset = .zero
        rim.shadowPath = outline.cgPath.copy(strokingWithWidth: 5, lineCap: .round, lineJoin: .round, miterLimit: 1)
        let track = CALayer()
        track.name = "lumen.glint"
        track.frame = bounds
        track.cornerRadius = LumenStyle.panelRadius
        track.cornerCurve = .continuous
        track.masksToBounds = true
        track.zPosition = 1
        layer.addSublayer(track)

        let blue = NSColor(srgbRed: 0.18, green: 0.52, blue: 1, alpha: 1)
        let cyan = NSColor(srgbRed: 0.08, green: 0.93, blue: 1, alpha: 1)
        let edge = CAGradientLayer()
        edge.frame = bounds
        edge.mask = rim
        edge.colors = [blue, LumenStyle.blue, cyan].map { $0.withAlphaComponent(0.32).cgColor }
        edge.startPoint = CGPoint(x: 0, y: 0.5)
        edge.endPoint = CGPoint(x: 1, y: 0.5)
        track.addSublayer(edge)

        // The rounded rectangle starts at mid-right. Mirror the right half to meet exactly at mid-bottom.
        var half = outline.trimmedPath(from: 0.75, to: 1)
        half.addPath(outline.trimmedPath(from: 0, to: 0.25))
        let duration = opening ? 0.52 : LumenStyle.closeDuration
        for (side, color) in [(-1.0, blue), (1.0, cyan)] {
            let path = half.applying(CGAffineTransform(a: side, b: 0, c: 0, d: opening ? 1 : -1,
                tx: side < 0 ? bounds.width : 0, ty: opening ? 0 : bounds.height))
            let sweep = CAKeyframeAnimation(keyPath: "position")
            sweep.beginTime = start
            sweep.path = path.cgPath
            sweep.fillMode = .backwards
            sweep.calculationMode = .paced
            sweep.timingFunction = opening ? CAMediaTimingFunction(controlPoints: 0.26, 0.1, 0.43, 1)
                : CAMediaTimingFunction(controlPoints: 0.32, 0.32, 0.68, 0.82)
            sweep.duration = duration
            sweep.matchRefreshRate(of: window?.screen)
            let trail = CAReplicatorLayer()
            trail.frame = bounds
            trail.instanceCount = 4
            trail.instanceDelay = duration * 0.035
            trail.instanceAlphaOffset = -0.25
            trail.instanceRedOffset = -0.20
            trail.instanceGreenOffset = -0.12
            edge.addSublayer(trail)
            for halo in [false, true] {
                let spot = CAGradientLayer()
                let size: CGFloat = halo ? 240 : 196
                spot.bounds.size = CGSize(width: size, height: size)
                spot.position = path.currentPoint ?? .zero
                spot.type = .radial
                spot.startPoint = CGPoint(x: 0.5, y: 0.5)
                spot.endPoint = CGPoint(x: 1, y: 1)
                if halo {
                    spot.colors = [0.19, 0.05, 0].map { color.withAlphaComponent($0).cgColor }
                    spot.locations = [0, 0.36, 1]
                    track.insertSublayer(spot, below: edge)
                } else {
                    spot.colors = [NSColor.white, color, LumenStyle.primaryBlue, .clear].map(\.cgColor)
                    spot.locations = [0, 0.32, 0.68, 1]
                    trail.addSublayer(spot)
                }
                spot.add(sweep, forKey: "sweep")
            }
        }
        if opening {
            let highlight = CAGradientLayer()
            highlight.contentsScale = rim.contentsScale
            highlight.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0.8)
            highlight.startPoint = CGPoint(x: 0, y: 0.5)
            highlight.endPoint = CGPoint(x: 1, y: 0.5)
            highlight.colors = [NSColor.clear, cyan, LumenStyle.blue, blue, .clear].map(\.cgColor)
            highlight.opacity = 0
            track.addSublayer(highlight)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.beginTime = start
            fade.fromValue = 0.24
            fade.toValue = 0
            fade.duration = duration
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            highlight.add(fade, forKey: "fade")
        }
        let tail = CAKeyframeAnimation(keyPath: "opacity")
        tail.beginTime = start
        tail.values = [0, 1, 0.94, 0]
        tail.keyTimes = [0, 0.10, 0.73, 1]
        tail.duration = opening ? duration * 1.12 : duration
        tail.matchRefreshRate(of: window?.screen)
        track.opacity = 0
        CATransaction.setCompletionBlock { [weak track] in track?.removeFromSuperlayer() }
        track.add(tail, forKey: "tail")
        CATransaction.commit()
    }
}

struct PanelGlass: NSViewRepresentable {
    var radius: CGFloat = LumenStyle.panelRadius

    func makeNSView(context: Context) -> NSVisualEffectView {
        let glass = NSVisualEffectView()
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.appearance = NSAppearance(named: .darkAqua)
        glass.wantsLayer = true
        glass.layer?.cornerRadius = radius
        glass.layer?.cornerCurve = .continuous
        glass.layer?.masksToBounds = true
        return glass
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        if view.layer?.cornerRadius != radius { view.layer?.cornerRadius = radius }
    }
}

struct LumenBackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(LumenButton(.icon))
        .accessibilityLabel("返回")
        .help("返回  Esc")
    }
}

struct LumenSearchHeader: View {
    let prompt: String
    @Binding var query: String
    let back: () -> Void
    let searchDisabled: Bool
    let refreshDisabled: Bool
    let refresh: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 12) {
            LumenBackButton(action: back)
            TextField(prompt, text: $query)
                .font(.system(size: 19)).textFieldStyle(.plain).focused($focused)
                .disabled(searchDisabled)
            Button(action: refresh) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.clockwise")
                    Text("刷新")
                    Text("⌘").lumenKey()
                    Text("R").lumenKey()
                }
            }
            .buttonStyle(LumenButton(.secondary))
            .fixedSize()
            .disabled(refreshDisabled)
        }
        .lumenPageHeader()
        .onChange(of: searchDisabled, initial: true) { _, disabled in focused = !disabled }
    }
}

enum LumenBannerKind {
    case error, warning, info, success

    var icon: String {
        switch self {
        case .error: "exclamationmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .error: LumenStyle.coral
        case .warning: LumenStyle.amber
        case .info: LumenStyle.accent
        case .success: LumenStyle.mint
        }
    }
}

struct LumenStatusBanner: View {
    let message: String
    var kind: LumenBannerKind = .warning

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: kind.icon)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(kind.tint)
            Text(verbatim: message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LumenStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11).padding(.vertical, 7)
        .background(kind.tint.opacity(0.11), in: LumenStyle.control)
        .overlay(LumenStyle.control.strokeBorder(kind.tint.opacity(0.26), lineWidth: 0.7))
    }
}

struct LumenEmptyState<Action: View>: View {
    let symbol: String
    var tint: Color = LumenStyle.secondary
    let title: String
    var subtitle: String? = nil
    var loading: Bool = false
    @ViewBuilder var action: () -> Action

    init(symbol: String, tint: Color = LumenStyle.secondary, title: String, subtitle: String? = nil,
         loading: Bool = false, @ViewBuilder action: @escaping () -> Action = { EmptyView() }) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.subtitle = subtitle
        self.loading = loading
        self.action = action
    }

    var body: some View {
        VStack(spacing: 10) {
            if loading {
                ProgressView().controlSize(.small)
            } else {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.14))
                        .frame(width: 50, height: 50)
                        .overlay(Circle().strokeBorder(tint.opacity(0.24), lineWidth: 0.8))
                    Image(systemName: symbol)
                        .font(.system(size: 21, weight: .medium))
                        .foregroundStyle(tint)
                }
                .accessibilityHidden(true)
            }
            Text(verbatim: title)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(loading ? LumenStyle.secondary : LumenStyle.ink)
                .multilineTextAlignment(.center)
            if let subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(LumenStyle.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            action()
        }
        .padding(.horizontal, 24)
    }
}

private struct LumenRowStyle: ViewModifier {
    let selected: Bool
    let accentBar: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .background {
                LumenStyle.control.fill(LumenStyle.rowSelection)
                    .opacity(selected ? 1 : hovered ? 0.36 : 0)
                    .overlay(alignment: .leading) {
                        if accentBar && selected {
                            Capsule().fill(LumenStyle.spectrum).frame(width: 3, height: 20)
                                .shadow(color: LumenStyle.accent.opacity(0.55), radius: 3)
                                .transition(.scale(scale: 0.4).combined(with: .opacity))
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: selected)
                    .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

private struct LumenFieldStyle: ViewModifier {
    let focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background(Color.primary.opacity(focused ? 0.08 : 0.05), in: LumenStyle.control)
            .overlay(
                LumenStyle.control.strokeBorder(
                    focused ? LumenStyle.accent.opacity(0.65) : Color.primary.opacity(0.13),
                    lineWidth: 0.85
                )
                .allowsHitTesting(false)
            )
            .animation(reduceMotion ? nil : LumenStyle.feedback, value: focused)
    }
}

struct PageMotion: ViewModifier {
    let depth: Int?
    weak var panel: SearchPanel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var direction: CGFloat = 1
    @State private var lastDepth = 0
    @State private var trigger = false

    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: CGFloat.zero, trigger: trigger) { view, progress in
                view.offset(x: LumenStyle.pageDistance * progress).opacity(1 - LumenStyle.pageFade * abs(progress))
            } keyframes: { current in
                // A second navigation during a slide starts at the visible offset.
                let start = abs(current) < 0.01 ? direction : current
                MoveKeyframe(start)
                CubicKeyframe(CGFloat.zero, duration: LumenStyle.pageDuration, startVelocity: LumenStyle.pageVelocity * start, endVelocity: 0)
            }
            .onChange(of: depth, initial: true) { old, new in
                guard !reduceMotion, let new, old != new || panel == nil || panel?.switchingPage == true else { return }
                direction = new == 0 || new < lastDepth ? -1 : 1
                lastDepth = new
                trigger.toggle()
            }
    }
}

extension View {
    func lumenPanel(_ appearance: PanelAppearance) -> some View {
        let shape = LumenStyle.panelShape
        let scheme = appearance.scheme
        return background(alignment: .top) { LumenStyle.headerLight.frame(height: 62) }
            .background(appearance.overlay)
            .background(PanelGlass())
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.13), lineWidth: 0.6).allowsHitTesting(false))
            .environment(\.colorScheme, scheme)
            .tint(LumenStyle.accent)
    }

    func lumenCard() -> some View {
        background(LinearGradient(colors: [LumenStyle.cardSurface, LumenStyle.cardSurface.opacity(0.66)],
                                  startPoint: .topLeading, endPoint: .bottomTrailing), in: LumenStyle.card)
            .overlay(LumenStyle.card.strokeBorder(LumenStyle.rim.opacity(0.63), lineWidth: 0.8).allowsHitTesting(false))
    }

    func lumenSegment(selected: Bool, in group: Namespace.ID) -> some View {
        padding(.horizontal, 11).frame(height: 28)
            .modifier(LumenChoice(selected: selected, group: group))
    }

    func lumenKey() -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 4).frame(minWidth: 18).frame(height: 18)
            .background(.foreground.opacity(0.09), in: shape)
            .overlay(shape.strokeBorder(.foreground.opacity(0.18), lineWidth: 0.6))
            .opacity(0.88)
    }

    func lumenPageHeader() -> some View {
        padding(.horizontal, 16).frame(height: 61).background(WindowDragArea())
    }

    func lumenRow(selected: Bool, accentBar: Bool = false) -> some View {
        modifier(LumenRowStyle(selected: selected, accentBar: accentBar))
    }

    func lumenField(focused: Bool = false) -> some View {
        modifier(LumenFieldStyle(focused: focused))
    }

    func lumenFooter() -> some View {
        padding(.leading, 16).padding(.trailing, 12).frame(height: 50)
            .background(WindowDragArea())
            .background(LinearGradient(colors: [Color.primary.opacity(0.035), LumenStyle.accent.opacity(0.06)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(alignment: .top) { LumenStyle.spectrum.opacity(0.22).frame(height: 0.6) }
    }
}

// Animate large lists as a single layer so SwiftUI needn't update every row on every frame.
private struct PageBody<Content: View>: NSViewRepresentable {
    let content: Content
    let edge: HorizontalEdge
    let tab: Int?

    struct Page: View {
        let source: PageBody
        let scheme: ColorScheme
        var body: some View {
            source.content.environment(\.colorScheme, scheme).tint(LumenStyle.accent)
        }
    }

    final class Host: NSHostingView<Page> {
        // Returning to search reattaches its cached view without calling makeNSView again.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            slide()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            slide()
        }

        override func viewDidHide() {
            super.viewDidHide()
            layer?.removeAnimation(forKey: "lumen.page")
            layer?.removeAnimation(forKey: "lumen.tab")
        }

        func slide(from tabEdge: HorizontalEdge? = nil) {
            let interrupted = tabEdge != nil && layer?.animation(forKey: "lumen.tab") != nil ? layer?.presentation() : nil
            layer?.removeAnimation(forKey: "lumen.page")
            layer?.removeAnimation(forKey: "lumen.tab")
            guard let window, !isHiddenOrHasHiddenAncestor, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let panel = window as? SearchPanel
            if tabEdge != nil {
                guard window.isVisible, panel?.searchVisible != false else { return }
            } else if panel?.switchingPage == false { return }
            panel?.animatedPage = layer
            let fraction = tabEdge == nil ? panel?.slideFraction ?? 1 : 1
            let edge = tabEdge ?? rootView.source.edge
            let move = CABasicAnimation(keyPath: "transform.translation.x")
            move.fromValue = interrupted?.transform.m41 ?? (edge == .leading ? -1 : 1) * LumenStyle.pageDistance * fraction
            move.toValue = 0
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = interrupted.map { CGFloat($0.opacity) } ?? 1 - LumenStyle.pageFade * fraction
            fade.toValue = 1
            let group = CAAnimationGroup()
            group.duration = LumenStyle.pageDuration
            move.duration = group.duration
            fade.duration = group.duration
            // Core Animation samples ahead of SwiftUI on the first refresh.
            group.timeOffset = -2 * (window.screen?.minimumRefreshInterval ?? 0) / 3
            group.fillMode = .backwards
            // Map the keyframe's initial velocity to a cubic Bézier with linear time.
            let slope = Float(-LumenStyle.pageVelocity * LumenStyle.pageDuration)
            group.timingFunction = CAMediaTimingFunction(controlPoints: 1.0 / 3, slope / 3, 2.0 / 3, 1)
            group.matchRefreshRate(of: window.screen)
            group.animations = [move, fade]
            layer?.add(group, forKey: tabEdge == nil ? "lumen.page" : "lumen.tab")
        }
    }

    func makeNSView(context: Context) -> Host {
        let host = Host(rootView: Page(source: self, scheme: context.environment.colorScheme))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.wantsLayer = true
        return host
    }

    func updateNSView(_ host: Host, context: Context) {
        let previous = host.rootView.source.tab
        host.rootView = Page(source: self, scheme: context.environment.colorScheme)
        if let previous, let tab, previous != tab {
            host.slide(from: tab > previous ? .trailing : .leading)
        }
    }
}

extension View {
    func pageSlide(from edge: HorizontalEdge, tab: Int? = nil) -> some View {
        PageBody(content: self, edge: edge, tab: tab)
    }
}
