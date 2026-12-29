import SwiftUI

final class WindowHint: NSPanel {
    private static var current: WindowHint?
    private var dismissal: Task<Void, Never>?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func dismiss() {
        current?.dismissal?.cancel()
        current?.orderOut(nil)
        current = nil
    }

    static func placement(_ size: CGSize, in area: CGRect) -> CGRect {
        CGRect(origin: CGPoint(x: (area.midX - size.width / 2).rounded(), y: area.minY + 48), size: size)
    }

    static func show(_ message: String, symbol: String = "macwindow") {
        guard let area = SearchPanel.pointerScreen?.visibleFrame else { return }
        let host = NSHostingView(rootView: HStack(spacing: 9) {
            Image(systemName: symbol).foregroundStyle(LumenStyle.sky).accessibilityHidden(true)
            Text(message).foregroundStyle(.white)
        }
        .font(.system(size: 14, weight: .medium)).fixedSize()
        .padding(.horizontal, 18).padding(.vertical, 11)
        .background(LumenStyle.surface.opacity(0.96), in: Capsule())
        .overlay(Capsule().strokeBorder(LumenStyle.rim, lineWidth: 1)))
        let rect = placement(host.fittingSize, in: area)
        let panel = current ?? WindowHint(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                                          backing: .buffered, defer: false)
        current = panel
        panel.dismissal?.cancel()
        panel.title = "Lumen 窗口提示"
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.animationBehavior = .none
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.contentView = host
        panel.setFrame(rect, display: true)
        panel.orderFrontRegardless()
        NSAccessibility.post(element: panel, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        panel.dismissal = Task {
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                await NSAnimationContext.runAnimationGroup { context in
                    context.duration = LumenStyle.closeDuration
                    host.animator().alphaValue = 0
                }
            }
            if !Task.isCancelled { dismiss() }
        }
    }
}
