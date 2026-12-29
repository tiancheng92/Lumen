import SwiftUI

final class SearchPanel: NSPanel {
    private final class Surface: NSView {
        override var isFlipped: Bool { true }
    }

    static let size = NSSize(width: 750, height: 475)

    let launcher: Launcher
    private let searchView: NSHostingView<PanelView>
    private var preparedHistory: NSHostingView<ClipboardView>?
    private var pageCleanup: Task<Void, Never>?
    // The search surface stays resident. Only subpages need a separate lifecycle.
    private var page: (any PanelPage)?
    var passwordFlow: PasswordFlow? { (page as? PasswordView)?.flow }
    private(set) var previousApp: NSRunningApplication?
    private var searchFrame: NSRect?
    private weak var pageView: NSView?
    private var dismissal: UUID?
    private var savedPage: (page: (any PanelPage)?, view: NSView, closed: ContinuousClock.Instant)?
    private var resetTask: Task<Void, Never>?
    private weak var lastInput: NSView?
    private var lastSelection = NSRange()
    private var lastSearchKey: (TimeInterval, UInt16)?
    private var editingActions = false
    private(set) var switchingPage = false
    private(set) var slideFraction: CGFloat = 1
    weak var animatedPage: CALayer?
    var translationReturn: ((_ copy: Bool) -> Void)?
    var canGoBackToSearch: Bool { searchFrame != nil }
    var isPresented: Bool { isVisible && dismissal == nil }
    var searchVisible: Bool { isPresented && pageView === searchView }
    var focusReturnTarget: NSRunningApplication? {
        // Reopening can activate Lumen before the search appears. Never infer a paste target.
        searchVisible && NSApp.mainWindow == nil ? launcher.windowTarget : previousApp
    }
    override var canBecomeKey: Bool { dismissal == nil }

    init(_ launcher: Launcher) {
        self.launcher = launcher
        searchView = NSHostingView(rootView: PanelView(launcher: launcher))
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        launcher.panel = self
        launcher.appSwitcher.panel = self
        // Keep the animated surface attached while individual pages come and go.
        contentView = Surface(frame: NSRect(origin: .zero, size: Self.size))
        contentView?.wantsLayer = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard let self, preparedHistory == nil, launcher.clipboard.sessionActive, launcher.clipboard.enabled,
                  !launcher.clipboard.browsing, !isVisible || (searchVisible && !switchingPage && launcher.text.isEmpty) else { return }
            // Reuse the resident IDs for layout without reading any clipboard contents.
            let historyView = NSHostingView(rootView: ClipboardView(history: launcher.clipboard, panel: self))
            historyView.sizingOptions = []
            historyView.frame = NSRect(origin: .zero, size: defaultFrame(launcher.clipboard.style).size)
            historyView.alphaValue = 0
            contentView?.addSubview(historyView, positioned: .below, relativeTo: nil)
            historyView.layoutSubtreeIfNeeded()
            historyView.display()
            CATransaction.flush()
            // Keep the layout attached without exposing a second input or skipping the first slide.
            historyView.isHidden = true
            historyView.alphaValue = 1
            preparedHistory = historyView
        }
    }

    func toggleSearch() {
        if isPresented, page is ClipboardView { showLauncher() }
        else if isPresented { dismiss(restoreFocus: true) }
        else { showLauncher() }
    }

    func showLauncher() {
        if isPresented {
            guard page is ClipboardView else { makeKeyAndOrderFront(nil); return }
        }
        guard leavePage() else { return }
        if let savedPage, launcher.resetDelay >= 0,
           savedPage.closed + .seconds(launcher.resetDelay) <= .now { clearPage() }
        showPage(savedPage?.page, restoring: savedPage?.view)
    }

    private func rememberPage() {
        guard let pageView, launcher.resetDelay != 0 else { return }
        if page?.canRemember == false { return }
        if page == nil, launcher.scope == .all, launcher.text.isEmpty,
           launcher.inlineCommand == nil, launcher.selected == 0 { return }
        savedPage = (page, pageView, .now)
        scheduleReset()
    }

    func scheduleReset() {
        resetTask?.cancel()
        guard let savedPage, launcher.resetDelay >= 0 else { return }
        let deadline = savedPage.closed + .seconds(launcher.resetDelay)
        guard deadline > .now else { clearPage(); return }
        resetTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            if !Task.isCancelled { self?.clearPage() }
        }
    }

    private func clearPage() {
        resetTask?.cancel()
        resetTask = nil
        savedPage = nil
        launcher.resetSuspendedSearch()
    }

    func toggleClipboard() {
        if isPresented, page is ClipboardView { dismiss(restoreFocus: true) }
        else if dismissal != nil, page is ClipboardView { showPage(page, restoring: pageView) }
        else { present(ClipboardView(history: launcher.clipboard, panel: self)) }
    }

    func showUninstall(_ path: String?) {
        let flow = UninstallFlow(roots: launcher.appRoots)
        guard leavePage() else { return }
        flow.start(path)
        showPage(UninstallView(flow: flow, panel: self))
    }

    func showWidgets() {
        if page is WidgetManager, isPresented { makeKeyAndOrderFront(nil); return }
        present(WidgetManager(panel: self))
    }

    func back() {
        if let page { page.back() }
        else { dismiss(restoreFocus: true) }
    }

    private func leavePage(dismissing: Bool = false) -> Bool {
        // On a quick reversal, travel only as far as the outgoing page has actually moved.
        slideFraction = 1
        if !dismissing, isPresented, let layer = animatedPage, layer.animation(forKey: "lumen.page") != nil,
           let shown = layer.presentation() {
            slideFraction = max(0, 1 - abs(shown.transform.m41) / LumenStyle.pageDistance)
        }
        if let page { return page.leave() }
        launcher.suspendSearch()
        if !dismissing { launcher.clearSearchOverlays() }
        return true
    }

    func present(_ next: (any PanelPage)?) {
        guard leavePage() else { return }
        showPage(next)
    }

    private func showPage(_ next: (any PanelPage)?, restoring: NSView? = nil) {
        if launcher.assistant.state != .idle { launcher.assistant.abort(reason: .closed) }
        let opening = !isPresented
        let continuingHistory = restoring is NSHostingView<ClipboardView>
        let previousFrame = frame
        if opening {
            if dismissal != nil && savedPage == nil { clearPage() }
            dismissal = nil
            if continuingHistory {
                // Reverse the live fade before activation and filtering can outlast it.
                contentView?.animateLumen(opening: true)
                CATransaction.flush()
            }
            previousApp = NSApp.isActive ? nil : NSWorkspace.shared.frontmostApplication
        } else if page == nil {
            searchFrame = frame
        }
        // Capture the clipboard source before requesting focus, then lay out during activation.
        if next is ClipboardView {
            if !opening { rememberPage() }
            launcher.clipboard.poll()
        } else {
            switchingPage = !opening
            resetTask?.cancel()
            if opening && restoring == nil && savedPage != nil { clearPage() }
            savedPage = nil
            if restoring != nil && searchFrame == nil { searchFrame = defaultFrame() }
        }
        if !NSApp.isActive { NSApp.activate() }
        let orderedBeforeLayout = opening && (next == nil ? pageView !== searchView : next is ClipboardView && !continuingHistory)
        if orderedBeforeLayout { makeKeyAndOrderFront(nil) }
        if !continuingHistory { makeFirstResponder(nil) }
        lastSearchKey = nil
        page = next
        if let next {
            title = "Lumen · " + next.pageTitle
            next.show(restoring: restoring, opening: opening)
        } else {
            title = "Lumen · 流光一闪"
            launcher.resumeSearch(preserving: canGoBackToSearch)
            display(searchView, in: searchFrame ?? defaultFrame())
            launcher.focusField(selectAll: launcher.inlineCommand == nil)
            searchFrame = nil
        }
        if opening {
            ignoresMouseEvents = false
            if !continuingHistory { contentView?.animateLumen(opening: true) }
        }
        if !orderedBeforeLayout && (opening || !isKeyWindow) { makeKeyAndOrderFront(nil) }
        if next is ClipboardView { restoreInputFocus() }
        if next == nil { launcher.searchPaused = false }
        // Commit a relocated panel before AppKit dequeues another hotkey.
        if previousFrame != frame && (!opening || launcher.clipboard.browsing) { CATransaction.flush() }
    }

    static var pointerScreen: NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    private func defaultFrame(_ style: ClipboardStyle? = nil) -> NSRect {
        guard let area = Self.pointerScreen?.visibleFrame else { return frame }
        let size = switch style {
        case .cards: NSSize(width: area.width - 24, height: min(340, area.height - 20))
        case .list: NSSize(width: min(820, area.width - 24), height: min(516, area.height - 20))
        case nil: Self.size
        }
        let y = style == .cards ? area.minY + 10 : area.minY + (area.height - size.height) * 0.6
        return NSRect(origin: NSPoint(x: area.midX - size.width/2, y: y), size: size)
    }

    func displayHistory(opening: Bool = false, reusing current: NSView? = nil) {
        switchingPage = !opening
        let rect = launcher.clipboard.style == .cards ? defaultFrame(.cards) : searchFrame ?? defaultFrame(.list)
        display(NSHostingView(rootView: ClipboardView(history: launcher.clipboard, panel: self)),
                in: rect, reusing: current ?? preparedHistory)
        preparedHistory = nil
    }

    func displayTool(_ tool: some PanelPage, restoring: NSView?, in rect: NSRect? = nil) {
        display(NSHostingView(rootView: tool.lumenPanel(launcher.appearance)),
                in: rect ?? searchFrame ?? defaultFrame(), reusing: restoring)
    }

    private func display<V: View>(_ make: @autoclosure () -> NSHostingView<V>, in rect: NSRect, reusing view: NSView? = nil) {
        let host = (view as? NSHostingView<V>) ?? make()
        // The window and its page must move together. Only the content has a slide animation.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            let previous = pageView === host ? nil : pageView
            if pageView !== host, let contentView {
                host.sizingOptions = []
                host.autoresizingMask = []
                host.frame = NSRect(origin: .zero, size: rect.size)
                if host.superview == nil { contentView.addSubview(host) }
                else { host.isHidden = false }
                // Keep the old page visible while SwiftUI lays out the incoming one.
                host.layoutSubtreeIfNeeded()
                previous?.autoresizingMask = []
                pageView = host
            }
            if frame != rect {
                setFrame(rect, display: isVisible)
                contentView?.fitLumenGlint()
            }
            host.autoresizingMask = [.width, .height]
            host.layoutSubtreeIfNeeded()
            guard let previous else { return }
            if previous === searchView, host is NSHostingView<ClipboardView> {
                searchView.isHidden = true
            } else {
                previous.removeFromSuperview()
                guard let old = previous as? NSHostingView<ClipboardView>, !(host is NSHostingView<ClipboardView>) else { return }
                launcher.clipboard.closePanel()
                preparedHistory = old
            }
            // A reversal during the slide can reuse the view and running widget subscriptions.
            pageCleanup?.cancel()
            pageCleanup = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(LumenStyle.pageDuration)) } catch { return }
                guard let self else { return }
                if searchView.isHidden { launcher.searchPaused = true }
                preparedHistory = nil
                pageCleanup = nil
            }
        }
    }

    func dismiss(restoreFocus: Bool = false, immediately: Bool = false) {
        if immediately, dismissal != nil {
            finishDismissal()
            return
        }
        guard isPresented, leavePage(dismissing: true) else { return }
        rememberPage()
        let target = focusReturnTarget
        previousApp = nil
        searchFrame = nil
        ignoresMouseEvents = true
        if !immediately, let contentView, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let id = UUID()
            dismissal = id
            contentView.animateLumen(opening: false) { [weak self] in
                guard let self, dismissal == id else { return }
                finishDismissal()
            }
        } else {
            finishDismissal()
        }
        if restoreFocus, NSApp.isActive, let target, !target.isTerminated { target.activate() }
    }

    private func finishDismissal() {
        orderOut(nil)
        if pageCleanup != nil {
            pageCleanup?.cancel()
            pageCleanup = nil
            preparedHistory = nil
        }
        launcher.searchPaused = true
        if searchView.isHidden {
            searchView.removeFromSuperview()
            searchView.isHidden = false
        }
        contentView?.stopLumenMotion()
        if pageView === searchView {
            // Keep the layout and accessibility tree, but end editing and stop live updates.
            makeFirstResponder(nil)
            // Keep previews and calculations in place until the fade has finished.
            launcher.clearSearchOverlays()
        } else {
            pageView?.removeFromSuperview()
            pageView = nil
        }
        if savedPage == nil { clearPage() }
        if page is ClipboardView { launcher.clipboard.closePanel() }
        page = nil
        dismissal = nil
    }

    private var actionsVisible: Bool { page?.actionsVisible ?? launcher.actions.isPresented }

    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let editor = firstResponder as? NSTextView
        if let editor, editor.isEditable {
            // AppKit reuses the field editor. Save the owner before it detaches.
            lastInput = editor.isFieldEditor ? editor.delegate as? NSTextField : editor
            lastSelection = editor.selectedRange()
        }
        let endingSearch = responder == nil && editingSearch
        let accepted = super.makeFirstResponder(responder)
        if endingSearch || editingSearch { cancelSearchAutoFill() }
        if (firstResponder as? NSTextView)?.isEditable == true {
            editingActions = actionsVisible
        } else if accepted, editor?.isEditable == true {
            Task { [weak self] in self?.restoreInputFocus() }
        }
        return accepted
    }

    override func becomeKey() {
        super.becomeKey()
        restoreInputFocus()
        if editingSearch { cancelSearchAutoFill() }
    }

    private var editingSearch: Bool {
        guard let editor = launcher.field?.currentEditor() else { return false }
        return firstResponder === editor
    }

    func cancelSearchAutoFill() {
        // AppKit schedules a separate verification code check on input context changes, even for search fields.
        let shared = NSSelectorFromString("sharedInstance")
        let check = NSSelectorFromString("_showOrHideAutoFillForCurrentTextInputContextIfAppropriate")
        guard let type = NSClassFromString("NSAutoFillHeuristicController") as? NSObject.Type,
              type.instancesRespond(to: check), type.responds(to: shared),
              let controller = type.perform(shared)?.takeUnretainedValue() else { return }
        NSObject.cancelPreviousPerformRequests(withTarget: controller, selector: check, object: controller)
    }

    func restoreInputFocus(for event: NSEvent? = nil) {
        if let editor = firstResponder as? NSTextView {
            if editor.hasMarkedText() { return }
            if editor.isEditable {
                if editingActions == actionsVisible { return }
            } else {
                // Let the user select and copy preview text until they type or paste.
                guard let event, event.specialKey == nil, !event.modifierFlags.contains(.control),
                      !event.modifierFlags.contains(.command) || event.charactersIgnoringModifiers == "v" else { return }
            }
        }
        guard isKeyWindow, isPresented, attachedSheet == nil, NSApp.modalWindow == nil,
              let contentView else { return }
        // A key can arrive before SwiftUI applies the new page's FocusState.
        contentView.layoutSubtreeIfNeeded()
        let main = searchVisible && !launcher.actions.isPresented
        guard let input = main ? launcher.field : Self.editableInput(in: contentView, excluding: launcher.field),
              input.window === self, !input.isHiddenOrHasHiddenAncestor,
              makeFirstResponder(input) else { return }
        if input === lastInput, let editor = firstResponder as? NSTextView,
           NSMaxRange(lastSelection) <= editor.string.utf16.count {
            editor.setSelectedRange(lastSelection)
        }
    }

    static func editableInput(in view: NSView, excluding covered: NSView?) -> NSView? {
        guard !view.isHidden, view !== covered else { return nil }
        if let field = view as? NSTextField, field.isEditable, field.isEnabled { return field }
        if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor { return text }
        for child in view.subviews {
            if let input = editableInput(in: child, excluding: covered) { return input }
        }
        return nil
    }

    override func resignKey() {
        super.resignKey()
        if editingSearch { cancelSearchAutoFill() }
        if ScreenshotController.shared.previousWindow !== self { dismissOnFocusLoss() }
    }

    func dismissOnFocusLoss() {
        guard isVisible else { return }
        if let page { page.lostFocus() }
        else { dismiss() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard dismissal == nil else { return false }
        if event.type == .keyDown { restoreInputFocus(for: event) }
        if (firstResponder as? NSTextView)?.hasMarkedText() == true { return super.performKeyEquivalent(with: event) }
        if let page {
            return page.handle(event, equivalent: true) || handleEditing(event) || super.performKeyEquivalent(with: event)
        }
        if launcher.inlineCommand != nil && !launcher.actions.isPresented {
            if event.modifierFlags.contains(.command), event.keyCode == 36 || event.keyCode == 76 {
                if !event.isARepeat, launcher.inlineCommand?.hit == .ipLookup {
                    launcher.ipLookup.copySummary()
                }
                return true
            }
            return handleEditing(event) || super.performKeyEquivalent(with: event)
        }
        if launcher.handleActionKey(event) { return true }
        let commandFlags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if commandFlags == .command,
           event.charactersIgnoringModifiers?.lowercased() == "k" {
            if !event.isARepeat, launcher.hits.indices.contains(launcher.selected) {
                launcher.showActions(for: launcher.hits[launcher.selected])
            }
            return true
        }
        if commandFlags == .command,
           event.charactersIgnoringModifiers == "," {
            launcher.showSettings(nil)
            return true
        }
        if event.modifierFlags.contains(.command), event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat { launcher.open(reveal: true) }
            return true
        }
        return handleEditing(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        // Ignore only a second delivery of the same press, never two fast presses.
        if event.type == .keyDown, page == nil, !event.isARepeat, event.timestamp > 0,
           event.modifierFlags.isDisjoint(with: [.control, .command, .option]), event.specialKey == nil {
            let press = (event.timestamp, event.keyCode)
            if let lastSearchKey, lastSearchKey == press { return }
            lastSearchKey = press
        }
        if event.type == .keyDown { restoreInputFocus(for: event) }
        if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            if let shortcut = Shortcut(event: event) {
                if launcher.handleScreenShortcut(shortcut, repeating: event.isARepeat) { return }
                if launcher.handleCommandShortcut(shortcut, repeating: event.isARepeat) { return }
                if shortcut == launcher.binding(for: .assistant) {
                    if !event.isARepeat { launcher.toggleAssistant() }
                    return
                }
                if shortcut == launcher.binding(for: .clipboard) {
                    if !event.isARepeat { toggleClipboard() }
                    return
                }
                if shortcut == launcher.binding(for: .search) {
                    if !event.isARepeat { toggleSearch() }
                    return
                }
            }
            guard dismissal == nil else { return }
            if let page {
                if !page.handle(event, equivalent: false) { super.sendEvent(event) }
                return
            }
            if let draft = launcher.inlineCommand, !launcher.actions.isPresented {
                switch event.keyCode {
                case 53,
                     51 where draft.input.isEmpty:
                    if !event.isARepeat { launcher.cancelInline() }
                case 36, 76:
                    if !event.isARepeat && !event.modifierFlags.contains(.command) { launcher.submitInline() }
                default: super.sendEvent(event)
                }
                return
            }
            if launcher.handleActionKey(event) { return }
            if launcher.actions.isPresented { super.sendEvent(event); return }
            if launcher.handleFilePreview(event, editor: launcher.field?.currentEditor() as? NSTextView) { return }
            switch event.keyCode {
            case 53: if !event.isARepeat { launcher.hide(restoreFocus: true) }
            case 125: launcher.move(1)
            case 126: launcher.move(-1)
            case 36, 76: if !event.isARepeat { launcher.open(reveal: event.modifierFlags.contains(.command)) }
            case 48:
                if event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty, let hit = launcher.inlineCandidate {
                    launcher.beginInline(hit, command: launcher.text)
                    return
                }
                launcher.selectScope(launcher.scope.next(backwards: event.modifierFlags.contains(.shift)))
            default: super.sendEvent(event)
            }
        } else {
            super.sendEvent(event)
        }
    }
}
