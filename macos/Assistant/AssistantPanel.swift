import SwiftUI
import Carbon.HIToolbox

@MainActor final class AssistantPanel: NSPanel {
    private let launcher: Launcher
    private let guarder: AssistantGuard
    private var offset = CGPoint.zero
    private var base = CGPoint.zero
    private var engine: AssistantEngine { launcher.assistant }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(launcher: Launcher) {
        self.launcher = launcher
        guarder = AssistantGuard(launcher.assistant)
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isRestorable = false
        animationBehavior = .none
        title = "桌面助手"
        engine.onStateChange = { [weak self] in self?.update($0) }
    }

    func showAssistant() {
        guard !ScreenshotController.shared.isActive, let screen = SearchPanel.pointerScreen,
              launcher.panel?.passwordFlow == nil else { return }
        launcher.panel?.dismiss(restoreFocus: true)
        let area = screen.visibleFrame
        base = CGPoint(x: area.midX, y: area.minY + 72)
        guarder.start()
        let title = guarder.interruptShortcut?.title ?? AssistantConfig.defaultInterruptTitle
        let host = NSHostingView(rootView: AssistantBarView(launcher: launcher, interruptTitle: title))
        host.sizingOptions = []
        contentView = host
        engine.wake()
    }

    private func update(_ state: AssistantState) {
        if state == .idle {
            guarder.stop()
            if isVisible { offset = CGPoint(x: frame.midX - base.x, y: frame.minY - base.y) }
            orderOut(nil)
            contentView = nil
            return
        }
        let size = state.panelSize
        if !isVisible || frame.size != size {
            let center = isVisible ? frame.midX : base.x + offset.x
            let bottom = isVisible ? frame.minY : base.y + offset.y
            var rect = NSRect(x: center - size.width / 2, y: bottom, width: size.width, height: size.height)
            if let area = (isVisible ? screen : SearchPanel.pointerScreen)?.visibleFrame {
                rect.origin.x = max(area.minX, min(rect.minX, area.maxX - size.width))
                rect.origin.y = max(area.minY, min(rect.minY, area.maxY - size.height))
            }
            let animate = isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            setFrame(rect, display: true, animate: animate)
        }
        switch state {
        case .inputText, .awaitingConfirmation: makeKeyAndOrderFront(nil)
        default:
            if isKeyWindow { resignKey() }
            if !isVisible { orderFrontRegardless() }
        }
    }

    func interrupt() {
        guard guarder.interruptShortcut != nil, engine.state != .idle else { return }
        engine.abort(reason: .escape)
    }

    override func close() { engine.abort(reason: .closed) }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            // AssistantGuard sees Esc before AppKit dispatches it to the field editor.
            if event.keyCode == kVK_Escape { return }
            if event.keyCode == kVK_Return, !event.isARepeat,
               event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty,
               case .awaitingConfirmation(let pending) = engine.state { engine.confirm(pending); return }
            if let shortcut = Shortcut(event: event),
               shortcut == guarder.interruptShortcut || shortcut == launcher.binding(for: .assistant) {
                if !event.isARepeat { engine.abort(reason: .closed) }
                return
            }
            if handleEditing(event) { return }
        }
        super.sendEvent(event)
    }
}

extension AssistantState {
    var panelSize: CGSize {
        switch self {
        case .listening(_, let text, _) where !text.isEmpty: CGSize(width: 460, height: 112)
        case .awaitingConfirmation: CGSize(width: 520, height: 252)
        case .streamingAnswer, .showingAnswer: CGSize(width: 520, height: 300)
        case .failed, .pausedByUser: CGSize(width: 520, height: 186)
        default: CGSize(width: 460, height: 54)
        }
    }
}
