import AppKit
import UniformTypeIdentifiers

enum CaptureMode { case screenshot, translation, ocr, document }

@MainActor
final class ScreenshotController: NSObject {
    static let shared = ScreenshotController()
    weak var store: Store?
    var translationSettings: () -> Void = {}
    private var loading: Task<Void, Never>?
    private var panels = [CapturePanel]()
    private var scroll: CaptureScroll?
    private var pins = [NSPanel]()
    private var previous: NSRunningApplication?
    private(set) weak var previousWindow: NSWindow?
    weak var editor: CaptureCanvas?
    var isActive: Bool { loading != nil || !panels.isEmpty }

    func start(_ mode: CaptureMode = .screenshot) {
        guard !isActive else { cancel(); return }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            let alert = NSAlert()
            alert.messageText = "需要屏幕录制权限"
            alert.informativeText = "请在系统设置中允许 Lumen 录制屏幕。截图只在你发起时读取画面。若系统提示重新打开，请重新启动 Lumen 后再截图。"
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        loading = Task {
            defer { if !Task.isCancelled { loading = nil } }
            do {
                let sources = try await CaptureSource.load()
                try Task.checkCancellation()
                guard !sources.isEmpty else { throw LumenError("没有可截图的显示器。") }
                previous = NSWorkspace.shared.frontmostApplication
                previousWindow = NSApp.keyWindow
                panels = sources.map { CapturePanel(source: $0, mode: mode) }
                NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
                    name: NSApplication.didChangeScreenParametersNotification, object: nil)
                NotificationCenter.default.addObserver(self, selector: #selector(deactivated),
                    name: NSApplication.didResignActiveNotification, object: nil)
                NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenChanged),
                    name: NSWorkspace.screensDidSleepNotification, object: nil)
                present()
            } catch {
                if !Task.isCancelled { NSAlert(error: error).runModal() }
            }
        }
    }

    private func present() {
        for panel in panels { panel.orderFrontRegardless() }
        let underMouse = panels.first { $0.frame.contains(NSEvent.mouseLocation) }
        (editor?.window ?? underMouse ?? panels.first)?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func screenChanged() { cancel() }
    @objc private func deactivated() {
        // A visible frozen screen must never cover the app the user switched to.
        if scroll != nil || panels.contains(where: \.isVisible) { cancel() }
    }

    func cancel() {
        loading?.cancel()
        loading = nil
        scroll?.stop()
        scroll = nil
        // Removing all observers also unregisters the close callbacks for pinned images.
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.screensDidSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        editor = nil
        for panel in panels {
            panel.orderOut(nil)
            panel.contentView = nil
        }
        panels.removeAll()
        if !NSApp.isActive {
            (previousWindow as? SearchPanel)?.dismissOnFocusLoss()
        } else if let previous, previous != .current {
            previous.activate()
        } else if let previousWindow, previousWindow.isVisible {
            previousWindow.makeKey()
        }
        previousWindow = nil
        previous = nil
    }

    func select(_ canvas: CaptureCanvas?) {
        editor = canvas
        for panel in panels {
            guard let view = panel.contentView as? CaptureCanvas else { continue }
            view.updateHover()
        }
    }

    func editDocument(_ image: CGImage, on canvas: CaptureCanvas) {
        guard editor === canvas, let window = canvas.window else { return }
        for panel in panels where panel !== window { panel.orderOut(nil) }
        let view = CaptureDocumentEditor(image: image, frame: canvas.bounds, usable: canvas.usable)
        view.reselect = { [weak canvas, weak view, weak window] in
            view?.removeFromSuperview()
            canvas?.resetSelection()
            window?.makeFirstResponder(canvas)
            self.present()
        }
        canvas.addSubview(view)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        view.detect()
    }

    func beginScroll(source: CaptureSource, rect: CGRect, windowIndex: Int?) {
        guard scroll == nil, editor != nil else { return }
        let panel = CaptureScroll(source: source, rect: rect, windowIndex: windowIndex)
        scroll = panel
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        panels.forEach { $0.orderOut(nil) }
        panel.begin()
    }

    func endScroll(_ image: CGImage?, error: String? = nil) {
        guard let current = scroll else { return }
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        current.stop()
        scroll = nil
        if let image { editor?.displayLongImage(image) }
        if let error { editor?.notice(error) }
        present()
    }

    enum Output { case copy, save, pin, translate, ocr, document }

    func finish(_ action: Output, image: CGImage, frame: CGRect) {
        switch action {
        case .pin, .translate, .ocr, .document:
            let pin = CapturePin(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
            pin.image = image
            pin.level = .floating
            pin.isOpaque = false
            pin.backgroundColor = .clear
            pin.hasShadow = true
            pin.hidesOnDeactivate = false
            pin.isReleasedWhenClosed = false
            pin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            pin.delegate = self
            pins.append(pin)
            pin.orderFrontRegardless()
            if action == .translate, let store { pin.enableText(.translation(store)) }
            if action == .ocr || action == .document {
                pin.enableText(action == .document ? .document : .ocr)
                // Restoring the previous app here would take Space and ⌘C away from the new pin.
                if action == .document, previous != .current {
                    pin.previousApplication = previous
                    previous = nil
                }
                cancel()
                pin.makeKeyAndOrderFront(nil)
                return
            }
        case .copy:
            guard Self.copy(image) else {
                editor?.notice("无法复制图片，请重试或另存为 PNG")
                return
            }
        case .save:
            panels.forEach { $0.orderOut(nil) }
            guard Self.save(image) else { present(); return }
        }
        cancel()
    }

    static func copy(_ image: CGImage, to board: NSPasteboard = .general) -> Bool {
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return false }
        board.clearContents()
        return board.setData(png, forType: .png)
    }

    @discardableResult static func save(_ image: CGImage) -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        panel.nameFieldStringValue = "截图 " + format.string(from: Date()) + ".png"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do {
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw LumenError("截图无法编码为 PNG。")
            }
            try png.write(to: url, options: .atomic)
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }
}

extension ScreenshotController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        pins.removeAll { $0 === notification.object as? NSPanel }
    }
}

private final class CapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }

    init(source: CaptureSource, mode: CaptureMode) {
        super.init(contentRect: source.screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        title = switch mode {
        case .screenshot: "Lumen 截图"
        case .translation: "Lumen 画框翻译"
        case .ocr: "Lumen 框选 OCR"
        case .document: "Lumen 文档矫正"
        }
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        hasShadow = false
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let canvas = CaptureCanvas(source: source, mode: mode)
        contentView = canvas
        makeFirstResponder(canvas)
        canvas.updateHover()
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class CapturePin: NSPanel {
    private(set) var pinText: PinText?
    fileprivate var previousApplication: NSRunningApplication?
    var image: CGImage! {
        didSet {
            let bitmap = NSImage(cgImage: image, size: frame.size)
            if let view = contentView as? NSImageView {
                view.image = bitmap
                return
            }
            let view = NSImageView(image: bitmap)
            view.imageScaling = .scaleProportionallyUpOrDown
            view.toolTip = "拖动贴图 · 滚动缩放 · 右键操作 · 双击关闭"
            view.setAccessibilityLabel("截图贴图")
            contentView = view
        }
    }
    override var canBecomeKey: Bool { true }

    func enableText(_ mode: PinText.Mode) {
        switch mode {
        case .document:
            title = "Lumen 文档矫正 · 贴图"
            contentView?.toolTip = "拖选文字 · ⌘C 复制 · ⌥ 拖动贴图 · 空格对照原图 · Esc 关闭"
        case .translation:
            title = "Lumen 画框翻译 · 贴图"
            contentView?.toolTip = "拖选译文 · ⌘C 复制 · ⌥ 拖动贴图 · 空格对照原图 · Esc 关闭"
        case .ocr:
            title = "Lumen OCR · 贴图"
            contentView?.toolTip = "拖选文字 · ⌘C 复制 · 按住 ⌥ 拖动贴图 · Esc 关闭"
        }
        pinText = PinText(pin: self, mode: mode)
    }

    override func close() {
        let restore = isKeyWindow && NSApp.isActive ? previousApplication : nil
        previousApplication = nil
        pinText?.stop()
        pinText = nil
        super.close()
        restore?.activate()
    }

    override func mouseEntered(with event: NSEvent) { pinText?.hover(true) }
    override func mouseExited(with event: NSEvent) { pinText?.hover(false) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        pinText?.handleTextKey(event) == true || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let selecting = !event.modifierFlags.contains(.option)
            if selecting && pinText?.translated?.beginSelection(event) == true {
                makeKey()
            } else if selecting && pinText?.isOCR == true {
                makeKey()
                super.sendEvent(event)
            } else if event.clickCount == 2 { close() }
            else {
                makeKey()
                performDrag(with: event)
                pinText?.place()
            }
        case .leftMouseDragged, .leftMouseUp:
            if pinText?.translated?.continueSelection(event) != true { super.sendEvent(event) }
        case .scrollWheel, .magnify:
            let factor = event.type == .magnify ? event.magnification : event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.08)
            let scale = min(3, max(0.3, 1 + factor))
            let next = frame.width * scale
            guard next >= min(32, frame.width), next <= (screen?.frame.width ?? 4096),
                  frame.height * scale <= (screen?.frame.height ?? 4096) else { return }
            setFrame(frame.insetBy(dx: (frame.width - next) / 2, dy: frame.height * (1 - scale) / 2), display: true)
            pinText?.place()
        case .rightMouseDown:
            let menu = NSMenu()
            if let pinText, pinText.ready {
                if pinText.hasSelection {
                    menu.addItem(withTitle: "复制所选文字", action: #selector(PinText.copyText), keyEquivalent: "").target = pinText
                }
                if !pinText.isOCR {
                    menu.addItem(withTitle: pinText.toggleTitle, action: #selector(PinText.toggle), keyEquivalent: "").target = pinText
                }
                menu.addItem(withTitle: pinText.isOCR || pinText.isDocument ? "复制全部文字" : "复制全部译文",
                             action: #selector(PinText.copyAll), keyEquivalent: "").target = pinText
                menu.addItem(.separator())
            }
            let copyTitle = pinText == nil ? "复制" : "复制图片"
            for (title, selector) in [(copyTitle, #selector(copyPin)), ("保存为 PNG…", #selector(savePin)), ("关闭贴图", #selector(close))] {
                menu.addItem(withTitle: title, action: selector, keyEquivalent: "").target = self
            }
            NSMenu.popUpContextMenu(menu, with: event, for: contentView!)
        case .keyDown where event.keyCode == 53: close()
        case .keyDown where pinText?.handleTextKey(event) == true: break
        case .keyDown where event.keyCode == 49 && pinText?.isOCR == false:
            if !event.isARepeat { pinText?.toggle() }
        default: super.sendEvent(event)
        }
    }

    @objc private func copyPin() { if !ScreenshotController.copy(image) { NSSound.beep() } }
    @objc private func savePin() { ScreenshotController.save(image) }
}
