import SwiftUI

@MainActor @Observable final class AssistantOverlay {
    enum Style: String, Decodable { case ring, box, arrow }
    struct Mark: Identifiable {
        let id = UUID()
        let point: CGPoint
        let size: CGSize
        let style: Style
        let label: String
    }
    private(set) var marks = [Mark]()
    private(set) var cursor: CGPoint?
    private(set) var ripple = false
    @ObservationIgnored private var panels = [NSPanel]()
    @ObservationIgnored private var fade: Task<Void, Never>?

    private func display() {
        guard panels.isEmpty else { return }
        for screen in NSScreen.screens {
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false, screen: screen)
            panel.setFrame(screen.frame, display: false)
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
            panel.isOpaque = false
            panel.hasShadow = false
            panel.backgroundColor = .clear
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.isRestorable = false
            let host = NSHostingView(rootView: AssistantOverlayView(overlay: self, screen: screen.frame))
            host.sizingOptions = []
            panel.contentView = host
            panel.orderFrontRegardless()
            panels.append(panel)
        }
    }

    func annotate(_ mark: Mark) {
        display()
        marks.append(mark)
    }

    func preview(_ point: CGPoint) async throws {
        fade?.cancel()
        ripple = false
        if cursor == nil { cursor = NSEvent.mouseLocation }
        display()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { cursor = point; return }
        await Task.yield()
        try Task.checkCancellation()
        guard SessionActivity.current.active else { throw CancellationError() }
        withAnimation(.easeInOut(duration: 0.09)) { cursor = point }
        try await Task.sleep(for: .milliseconds(90))
    }

    func clicked() {
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            withAnimation(.easeOut(duration: 0.3)) { ripple = true }
        }
        fade = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            if !Task.isCancelled { self?.clear() }
        }
    }

    func clear() {
        fade?.cancel()
        fade = nil
        marks.removeAll()
        cursor = nil
        ripple = false
        for panel in panels { panel.orderOut(nil); panel.contentView = nil }
        panels.removeAll()
    }
}

private struct AssistantOverlayView: View {
    let overlay: AssistantOverlay
    let screen: CGRect

    private func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - screen.minX, y: screen.maxY - point.y)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(overlay.marks) { mark in
                let center = local(mark.point)
                let size = mark.size
                let above = center.y > size.height / 2 + 72
                let sign: CGFloat = above ? -1 : 1
                if mark.style != .arrow {
                    RoundedRectangle(cornerRadius: mark.style == .ring ? max(size.width, size.height) : 10)
                        .strokeBorder(LumenStyle.spectrum, lineWidth: 4)
                        .background(LumenStyle.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        .frame(width: size.width, height: size.height).position(center)
                }
                if screen.contains(mark.point) {
                    let edge = mark.style == .arrow ? 0 : size.height / 2
                    Image(systemName: above ? "arrow.down" : "arrow.up")
                        .font(.system(size: 24, weight: .heavy)).foregroundStyle(LumenStyle.spectrum)
                        .position(x: center.x, y: center.y + sign * (edge + 15))
                    Text(verbatim: mark.label)
                        .font(.system(size: 14, weight: .semibold)).lineLimit(2)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(.regularMaterial, in: LumenStyle.card)
                        .overlay(LumenStyle.card.strokeBorder(LumenStyle.spectrum, lineWidth: 1.5))
                        .frame(width: 236)
                        .position(x: min(screen.width - 122, max(122, center.x)),
                                  y: max(30, min(screen.height - 30, center.y + sign * (edge + 53))))
                }
            }
            if let cursor = overlay.cursor {
                ZStack {
                    Circle().strokeBorder(LumenStyle.spectrum, lineWidth: 3)
                        .scaleEffect(overlay.ripple ? 2.2 : 1).opacity(overlay.ripple ? 0 : 1)
                    Circle().fill(LumenStyle.mint).frame(width: 6, height: 6)
                }.frame(width: 30, height: 30).position(local(cursor))
            }
        }
        .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
        .allowsHitTesting(false)
    }
}
