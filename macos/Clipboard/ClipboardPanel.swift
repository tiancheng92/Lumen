import AppKit
import ApplicationServices
import Carbon.HIToolbox

extension SearchPanel {
    private var history: ClipboardHistory { launcher.clipboard }
    var canPaste: Bool { previousApp != nil && AXIsProcessTrusted() }

    func use(_ clip: ClipSummary, copyOnly: Bool = false, plain: Bool = false) {
        guard !history.searching else { return }
        guard history.copy(clip, plain: plain) else {
            history.error = "无法复制这条记录"
            return
        }
        let app = previousApp
        let version = NSPasteboard.general.changeCount
        launcher.hide(restoreFocus: true)
        guard !copyOnly, let app, AXIsProcessTrusted() else { return }
        Task {
            // Never send a paste to an app which gained focus in the meantime.
            for _ in 0..<15 where !app.isActive { try? await Task.sleep(for: .milliseconds(20)) }
            guard !isPresented, app.isActive, !app.isTerminated, NSPasteboard.general.changeCount == version else { return }
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: down)
                event?.flags = .maskCommand
                event?.postToPid(app.processIdentifier)
            }
        }
    }

    func updateClipboard(_ work: () throws -> Void) {
        do { history.error = nil; try work() }
        catch { history.error = error.localizedDescription }
    }

    func redact(_ clip: ClipSummary, copy: Bool) {
        guard history.sessionActive, !history.searching, !clip.text.isEmpty else { return }
        let version = history.pasteboardVersion
        history.redactionTask?.cancel()
        history.redactionTask = Task {
            do {
                let source = clip.truncated
                    ? try await history.store.clipReader().previewText(clip.id)
                    : clip.text
                try Task.checkCancellation()
                if !copy {
                    try PrivacyRedactor.validateSize(source.utf8.count)
                    present(PrivacyRedactView(panel: self, input: source))
                    return
                }
                let redacted = try await PrivacyRedactor.process(source)
                try Task.checkCancellation()
                guard version == history.pasteboardVersion else {
                    throw LumenError("剪贴板已更新，未覆盖新内容。")
                }
                try history.copyRedacted(redacted.output)
                history.error = nil
                launcher.hide(restoreFocus: true)
            } catch {
                if !Task.isCancelled { history.error = error.localizedDescription }
            }
        }
    }

    func openCutout(_ clip: ClipSummary) {
        guard !history.searching, clip.kind == .image else { return }
        Task {
            do {
                guard let data = try await history.store.clipReader().original(clip.id).imageData else {
                    history.error = "无法读取原图数据"
                    return
                }
                let image = try SubjectCutout.loadCGImage(from: data)
                present(SubjectCutoutView(panel: self, initialImage: image, initialLabel: clip.title))
            } catch {
                history.error = error.localizedDescription
            }
        }
    }

    func handleClipboardKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags == .command else { return false }
        if event.keyCode == kVK_ANSI_Comma { launcher.showSettings(.clipboard); return true }
        if let value = event.charactersIgnoringModifiers, let n = Int(value),
           (1...9).contains(n), let item = history.result(at: n - 1) {
            use(item)
            return true
        }
        guard let clip = history.selected else { return false }
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter: use(clip, copyOnly: true)
        case kVK_ANSI_Period: updateClipboard { try history.pin(clip) }
        case kVK_Delete: updateClipboard { try history.delete(clip) }
        default: return false
        }
        return true
    }

    func handleClipboardKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch Int(event.keyCode) {
        case kVK_Escape where flags.isEmpty:
            if !event.isARepeat { back() }
        case kVK_UpArrow, kVK_DownArrow:
            guard flags.isEmpty else { return false }
            history.move(event.keyCode == kVK_UpArrow ? -1 : 1)
        case kVK_LeftArrow, kVK_RightArrow:
            guard flags.isEmpty, history.style == .cards, history.query.isEmpty else { return false }
            history.move(event.keyCode == kVK_LeftArrow ? -1 : 1)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            guard flags.isEmpty || flags == .shift || flags == .command else { return false }
            if let clip = history.selected {
                use(clip, copyOnly: flags == .command, plain: flags == .shift && !clip.text.isEmpty)
            }
        default: return false
        }
        return true
    }
}

extension ClipboardView: PanelPage {
    var pageTitle: String { "剪贴板历史" }
    var canRemember: Bool { false }

    func leave() -> Bool {
        history.redactionTask?.cancel()
        history.redactionTask = nil
        return true
    }

    func show(restoring: NSView?, opening: Bool) {
        history.openPanel()
        panel.displayHistory(opening: opening, reusing: restoring)
    }

    func handle(_ event: NSEvent, equivalent: Bool) -> Bool {
        equivalent ? panel.handleClipboardKeyEquivalent(event) : panel.handleClipboardKeyDown(event)
    }
}
