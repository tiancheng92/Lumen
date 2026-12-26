import SwiftUI
import Carbon.HIToolbox
import ScreenCaptureKit

struct SwitchRing {
    let diameter: CGFloat
    let count: Int
    var radius: CGFloat { diameter * 0.305 }
    var iconSize: CGFloat { min(radius * 0.30, 1.08 * radius * sin(.pi / CGFloat(max(count, 2)))) }

    static func frame(in area: CGRect, pointer: CGPoint) -> CGRect {
        let side = min(644, min(area.width, area.height) - 24)
        let x = min(max(area.minX + 12, pointer.x - side / 2), area.maxX - 12 - side)
        let y = min(max(area.minY + 12, pointer.y - side / 2), area.maxY - 12 - side)
        return CGRect(x: x, y: y, width: side, height: side)
    }

    func angle(_ index: Int) -> CGFloat { 2 * .pi * CGFloat(index) / CGFloat(max(1, count)) }

    func point(_ angle: CGFloat, distance: CGFloat) -> CGPoint {
        CGPoint(x: diameter / 2 + cos(angle) * distance, y: diameter / 2 + sin(angle) * distance)
    }

    func app(at point: CGPoint) -> Int? {
        let dx = point.x - diameter / 2, dy = point.y - diameter / 2
        let r = hypot(dx, dy)
        guard count > 0, r >= radius * 0.4, r <= radius * 0.93 else { return nil }
        let index = Int((atan2(dy, dx) * CGFloat(count) / (2 * .pi)).rounded())
        return (index + count) % count
    }

    func sector(_ index: Int, total: Int, selected: Int) -> (path: Path, center: CGPoint, width: CGFloat) {
        let step = min(CGFloat.pi / 4, 2 * .pi / CGFloat(total))
        let midpoint = angle(selected) + (CGFloat(index) - CGFloat(total - 1) / 2) * step
        let inner = radius + 7, outer = diameter / 2 - 2
        let start = midpoint - step / 2 + 0.01, end = midpoint + step / 2 - 0.01
        let corner = min(14, (outer - inner) / 5)
        let center = CGPoint(x: diameter / 2, y: diameter / 2)
        var path = Path()
        path.addArc(center: center, radius: outer, startAngle: .radians(start + corner / outer),
                    endAngle: .radians(end - corner / outer), clockwise: false)
        path.addQuadCurve(to: point(end, distance: outer - corner), control: point(end, distance: outer))
        path.addLine(to: point(end, distance: inner + corner))
        path.addQuadCurve(to: point(end - corner / inner, distance: inner), control: point(end, distance: inner))
        path.addArc(center: center, radius: inner, startAngle: .radians(end - corner / inner),
                    endAngle: .radians(start + corner / inner), clockwise: true)
        path.addQuadCurve(to: point(start, distance: inner + corner), control: point(start, distance: inner))
        path.addLine(to: point(start, distance: outer - corner))
        path.addQuadCurve(to: point(start + corner / outer, distance: outer), control: point(start, distance: outer))
        path.closeSubpath()
        let textWidth = min((outer - inner - 14) * (abs(cos(midpoint)) < 0.45 ? 1.15 : 1), inner * step - 12)
        return (path, point(midpoint, distance: (inner + outer) / 2), textWidth)
    }
}

struct PreviewLayout {
    let count: Int
    let rows: Int
    let width: CGFloat
    let thumbnail: CGSize
    let size: CGSize

    init(count: Int, area: CGSize) {
        self.count = count
        let available = max(1, area.width - 56)
        let capacity = max(1, Int(available / 132))
        rows = max(1, (count + capacity - 1) / capacity)
        let columns = max(1, (count + rows - 1) / rows)
        width = min(236, floor(available / CGFloat(columns)))
        thumbnail = CGSize(width: width - 24, height: floor((width - 24) * 0.585))
        let height = thumbnail.height + 52
        let visible = min(rows, max(1, Int((area.height - 56) / height)))
        size = CGSize(width: width * CGFloat(columns) + 24, height: height * CGFloat(visible) + 24)
    }

    func indices(in row: Int) -> Range<Int> {
        let base = count / rows, extra = count % rows
        let start = row * base + min(row, extra)
        return start..<(start + base + (row < extra ? 1 : 0))
    }
}

final class SwitchPanel: NSPanel {
    weak var switcher: AppSwitcher?
    private var ring: SwitchRing?
    private var lastScroll: TimeInterval = 0
    override var canBecomeKey: Bool { true }

    init(switcher: AppSwitcher, area: NSRect, pointer: NSPoint) {
        let count = switcher.apps.count
        let rect: NSRect
        let layout = PreviewLayout(count: count, area: area.size)
        if switcher.style == .ring {
            rect = SwitchRing.frame(in: area, pointer: pointer)
            ring = SwitchRing(diameter: rect.width, count: count)
        } else {
            let size = layout.size
            rect = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
        }
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.switcher = switcher
        title = "Lumen · 切换应用"
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        animationBehavior = .none
        if let ring {
            let view = RingView(switcher: switcher, ring: ring)
            contentView = NSHostingView(rootView: view)
            acceptsMouseMovedEvents = true
            contentView?.addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseMoved, .inVisibleRect],
                                                      owner: self, userInfo: nil))
        } else {
            let view = SwitchView(switcher: switcher, layout: layout).frame(width: rect.width, height: rect.height)
                .lumenPanel(switcher.panel?.launcher.appearance ?? .standard)
            contentView = NSHostingView(rootView: view)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard let switcher, let ring else { return }
        let point = CGPoint(x: event.locationInWindow.x, y: ring.diameter - event.locationInWindow.y)
        if let index = ring.app(at: point) {
            switcher.select(index)
        } else {
            let indices = switcher.itemPage.indices
            for (offset, index) in indices.enumerated() {
                let sector = ring.sector(offset, total: indices.count, selected: switcher.selected)
                if sector.path.contains(point) { switcher.selectItem(index); break }
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard ring != nil, event.momentumPhase.isEmpty, let switcher, switcher.itemPage.total > 1 else { return }
        let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) ? event.scrollingDeltaY : event.scrollingDeltaX
        guard delta != 0, !event.hasPreciseScrollingDeltas || event.timestamp - lastScroll > 0.24 else { return }
        lastScroll = event.timestamp
        switcher.turnPage(delta < 0 ? 1 : -1)
    }

    override func resignKey() {
        super.resignKey()
        switcher?.finish(activate: false)
    }

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case kVK_Escape: switcher?.finish(activate: false)
        case kVK_Return, kVK_ANSI_KeypadEnter: switcher?.finish(activate: true)
        case kVK_Tab: switcher?.step(event.modifierFlags.contains(.shift) ? -1 : 1)
        case kVK_LeftArrow: switcher?.step(-1)
        case kVK_RightArrow: switcher?.step(1)
        case kVK_UpArrow: switcher?.stepItem(-1)
        case kVK_DownArrow: switcher?.stepItem(1)
        case kVK_PageUp: switcher?.turnPage(-1)
        case kVK_PageDown: switcher?.turnPage(1)
        default: super.keyDown(with: event)
        }
    }
}

private struct RingGlass: NSViewRepresentable {
    let radius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.maskImage = NSImage(size: NSSize(width: radius * 2, height: radius * 2), flipped: false) { rect in
            let inset = rect.width * 0.15
            let path = NSBezierPath(ovalIn: rect.insetBy(dx: inset, dy: inset))
            NSColor.black.setStroke()
            path.lineWidth = inset * 2
            path.stroke()
            return true
        }
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct RingView: View {
    let switcher: AppSwitcher
    let ring: SwitchRing
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let rim = LinearGradient(colors: [.white.opacity(0.46), .white.opacity(0.10), .white.opacity(0.28)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing)

    var body: some View {
        let page = switcher.itemPage
        ZStack {
            RingGlass(radius: ring.radius).frame(width: ring.radius * 2, height: ring.radius * 2)
            Circle().stroke(LinearGradient(colors: [.white.opacity(0.12), .black.opacity(0.16)],
                                            startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: ring.radius * 0.6)
                .frame(width: ring.radius * 1.4, height: ring.radius * 1.4)
            ForEach([0.8, 2.0] as [CGFloat], id: \.self) { scale in
                Circle().strokeBorder(rim, lineWidth: 0.85)
                    .frame(width: ring.radius * scale, height: ring.radius * scale)
            }
            ForEach(Array(switcher.apps.enumerated()), id: \.offset) { index, group in
                let app = group.primary
                let selected = index == switcher.selected
                let size = ring.iconSize
                let shape = RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
                Button {
                    switcher.select(index)
                    switcher.finish(activate: true)
                } label: {
                    Image(nsImage: app.icon ?? NSApp.applicationIconImage)
                        .resizable().frame(width: size, height: size)
                        .opacity(app.isHidden ? 0.55 : 1)
                        .padding(size * 0.06)
                        .background(LumenStyle.primary.opacity(selected ? 0.88 : 0), in: shape)
                        .overlay(shape.strokeBorder(Color(nsColor: LumenStyle.blue).opacity(selected ? 0.9 : 0), lineWidth: 1.25))
                        .scaleEffect(selected ? 1.09 : 1)
                        .shadow(color: .black.opacity(selected ? 0.3 : 0.12), radius: selected ? 7 : 2, y: 2)
                        .animation(reduceMotion ? nil : LumenStyle.feedback, value: selected)
                        .contentShape(shape)
                }.buttonStyle(.plain).focusable(false)
                .accessibilityLabel(app.localizedName ?? "应用")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .position(ring.point(ring.angle(index), distance: ring.radius * 0.7))
            }
            if switcher.apps.indices.contains(switcher.selected) {
                center(page)
            }
            ForEach(page.indices, id: \.self) { index in
                if switcher.items.indices.contains(index) {
                    item(switcher.items[index], at: index, page: page)
                }
            }
        }.frame(width: ring.diameter, height: ring.diameter)
    }

    private func center(_ page: SwitchPage) -> some View {
        let name = switcher.apps[switcher.selected].primary.localizedName ?? "应用"
        let title = switcher.itemIndex.map { switcher.items[$0].label } ?? name
        let windows = switcher.items.compactMap(\.source)
        let actions = switcher.items.count - windows.count
        return VStack(spacing: 4) {
            Text(verbatim: title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                .multilineTextAlignment(.center).truncationMode(.middle)
            if page.total > 1 {
                HStack(spacing: 4) {
                    pageButton(-1)
                    Text("\(page.number + 1) / \(page.total)").monospacedDigit()
                    pageButton(1)
                }.font(.system(size: 11, weight: .medium))
            } else if switcher.items.count > 1 && switcher.itemIndex == nil {
                let unit = windows.contains { $0.tab != nil } ? "标签页" : "窗口"
                let detail = [windows.isEmpty ? nil : "\(windows.count) \(unit)", actions == 0 ? nil : "\(actions) 操作"]
                Text(verbatim: detail.compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.74))
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 7)
        .foregroundStyle(.white)
        .background(LumenStyle.surface.opacity(0.88), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(rim, lineWidth: 0.7))
        .frame(maxWidth: ring.radius * 0.68).offset(y: 14)
    }

    private func pageButton(_ delta: Int) -> some View {
        Button { switcher.turnPage(delta) } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .frame(width: 22, height: 22).background(.white.opacity(0.14), in: Circle())
        }.buttonStyle(.plain).focusable(false).accessibilityLabel(delta < 0 ? "上一页" : "下一页")
    }

    private func item(_ entry: SwitchItem, at index: Int, page: SwitchPage) -> some View {
        let sector = ring.sector(index - page.indices.lowerBound, total: page.indices.count, selected: switcher.selected)
        let selected = index == switcher.itemIndex
        let window = entry.source
        let tab = window?.tab
        let minimized = window?.minimized == true
        let document = splitTitle(entry.label)
        let color = selected ? LumenStyle.primary : LumenStyle.surface
        return Button {
            switcher.selectItem(index)
            switcher.finish(activate: true)
        } label: {
            ZStack {
                sector.path.fill(color.opacity(0.95))
                sector.path.fill(LinearGradient(colors: [.white.opacity(0.13), .black.opacity(0.16)],
                                                startPoint: .topLeading, endPoint: .bottomTrailing))
                sector.path.stroke(rim, lineWidth: selected ? 1.6 : 0.75)
                VStack(spacing: 5) {
                    if case let .command(command) = entry {
                        Image(systemName: command.icon).font(.system(size: 17, weight: .medium))
                            .foregroundStyle(selected ? .white : Color(nsColor: LumenStyle.blue))
                    } else if let caption = document.project {
                        Label(caption, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                    } else {
                        HStack(spacing: 4) {
                            if tab?.current == true { Circle().fill(.mint).frame(width: 6, height: 6) }
                            if let number = tab?.windowNumber { Text("窗 \(number) ·") }
                            Image(systemName: minimized ? "minus.rectangle" : tab == nil ? "macwindow" : "square.on.square")
                            Text("\(tab?.number ?? index + 1)").monospacedDigit()
                        }.font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                    }
                    Text(verbatim: document.title).lineLimit(3).truncationMode(.tail)
                        .font(.system(size: 12, weight: .medium)).multilineTextAlignment(.center)
                        .allowsTightening(true).minimumScaleFactor(0.9)
                }
                .foregroundStyle(.white).frame(width: sector.width).position(sector.center)
            }.contentShape(sector.path)
        }.buttonStyle(.plain).focusable(false)
        .accessibilityLabel(entry.label)
        .accessibilityValue(tab?.current == true ? "当前标签页" : minimized ? "已最小化" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func splitTitle(_ title: String) -> (project: String?, title: String) {
        guard switcher.apps.indices.contains(switcher.selected),
              switcher.apps[switcher.selected].primary.bundleIdentifier == "dev.zed.Zed",
              let split = title.range(of: " — ") else { return (nil, title) }
        return (String(title[..<split.lowerBound]), String(title[split.upperBound...]))
    }
}

private struct SwitchView: View {
    let switcher: AppSwitcher
    let layout: PreviewLayout
    @State private var windows: [pid_t: [SCWindow]] = [:]

    var body: some View {
        let selectedRow = (0..<layout.rows).first { layout.indices(in: $0).contains(switcher.selected) }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(0..<layout.rows, id: \.self) { row in
                        HStack(spacing: 0) {
                            ForEach(layout.indices(in: row), id: \.self) { index in
                                if switcher.apps.indices.contains(index) {
                                    card(switcher.apps[index], at: index)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .center).id(row)
                    }
                }
            }
            .onChange(of: selectedRow, initial: true) { _, row in
                if let row { proxy.scrollTo(row) }
            }
        }
        .padding(12)
        .task { windows = await CaptureSource.previewWindows() }
    }

    private func card(_ group: SwitchApp, at index: Int) -> some View {
        let app = group.primary
        let selected = switcher.selected == index
        let captures = group.members.flatMap { windows[$0.processIdentifier] ?? [] }
        let number = selected ? switcher.itemIndex : nil
        let chosen = number.flatMap { switcher.items[$0].source }
        let window = chosen == nil ? captures.first : chosen?.preview(in: captures)
        let count = selected && !switcher.items.isEmpty ? switcher.items.count : captures.count
        return Button {
            if !selected { switcher.select(index) }
            switcher.finish(activate: true)
        } label: {
            AppPreview(app: app, window: window, selected: selected, size: layout.thumbnail,
                       title: chosen?.title ?? app.localizedName ?? "应用",
                       badge: number.map { "\($0 + 1)/\(count)" } ?? (count > 1 ? "\(count)" : nil))
        }
        .buttonStyle(.plain).focusable(false)
        .frame(width: layout.width, height: layout.thumbnail.height + 52)
        .accessibilityLabel(app.localizedName ?? "应用")
        .accessibilityValue(chosen?.title ?? window?.title ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private extension SwitchWindow {
    func preview(in windows: [SCWindow]) -> SCWindow? {
        guard !minimized else { return nil }
        let owned = windows.filter { $0.owningApplication?.processID == pid }
        let named = owned.filter { $0.title == title }
        if named.count == 1 { return named[0] }
        guard let frame else { return nil }
        let matches = (named.isEmpty ? owned : named).filter { $0.frame == frame }
        return matches.count == 1 ? matches[0] : nil
    }
}

private struct AppPreview: View {
    let app: NSRunningApplication
    let window: SCWindow?
    let selected: Bool
    let size: CGSize
    let title: String
    let badge: String?
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: CGImage?
    @State private var hovered = false

    var body: some View {
        let icon: NSImage = app.icon ?? NSApp.applicationIconImage
        let shape = LumenStyle.card
        VStack(spacing: 6) {
            ZStack {
                if let image {
                    Image(decorative: image, scale: 2).resizable().scaledToFit()
                } else {
                    Image(nsImage: icon).resizable().frame(width: 64, height: 64)
                        .opacity(app.isHidden ? 0.55 : 1)
                }
            }
            .frame(width: size.width, height: size.height)
            .background(.black.opacity(0.18), in: LumenStyle.control)
            .clipShape(LumenStyle.control)
            .overlay(LumenStyle.control.strokeBorder(.white.opacity(0.08), lineWidth: 0.6))
            .overlay(alignment: .topTrailing) {
                if let badge {
                    Text(verbatim: badge).font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white).padding(.horizontal, 7).padding(.vertical, 3)
                        .background(LumenStyle.background.opacity(0.82), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
                        .padding(5)
                }
            }
            HStack(spacing: 6) {
                if image != nil { Image(nsImage: icon).resizable().frame(width: 21, height: 21) }
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(LumenStyle.ink)
                if app.isHidden { Image(systemName: "eye.slash").foregroundStyle(LumenStyle.secondary) }
            }.frame(width: size.width, height: 22)
        }
        .padding(8)
        .background(selected ? LumenStyle.selection : Color.primary.opacity(hovered ? 0.085 : 0.045), in: shape)
        .overlay(shape.strokeBorder(selected ? LumenStyle.accent : (hovered ? Color.white.opacity(0.18) : .clear), lineWidth: selected ? 1.8 : 0.8))
        .contentShape(shape)
        .animation(reduceMotion ? nil : LumenStyle.feedback, value: hovered)
        .onHover { hovered = $0 }
        .task(id: window?.windowID) {
            image = nil
            guard let window, !app.isTerminated else { return }
            let preview = await CaptureSource.preview(window, fitting: CGSize(width: size.width * scale, height: size.height * scale))
            if !Task.isCancelled { image = preview }
        }
    }
}
