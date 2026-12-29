import SwiftUI
import VisionKit

@MainActor @Observable
final class PinText: ImageAnalysisOverlayViewDelegate {
    enum Mode { case translation(Store), ocr, document }
    private weak var pin: CapturePin?
    private let mode: Mode
    private(set) var overlay: ImageAnalysisOverlayView?
    private(set) var hasSelection = false
    private let original: CGImage
    private(set) var translated: TranslationSelection?
    private let bar = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 366, height: 42),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private var work: Task<Void, Never>?
    private var hiding: Task<Void, Never>?
    private(set) var status = ""
    private(set) var translationModel = ""
    private(set) var text = ""
    private(set) var error: String?
    private(set) var showingOriginal = false
    private(set) var copied = false
    var isOCR: Bool { if case .ocr = mode { return true }; return false }
    var ready: Bool { isOCR ? !text.isEmpty : translated != nil }
    var isDocument: Bool { if case .document = mode { return true }; return false }
    var toggleTitle: String { showingOriginal ? (isDocument ? "显示清晰文字" : "显示译图") : "显示原图" }

    init(pin: CapturePin, mode: Mode) {
        self.pin = pin
        self.mode = mode
        original = pin.image
        bar.title = isDocument ? "Lumen 文档矫正 · 操作" : isOCR ? "Lumen OCR · 操作" : "Lumen 画框翻译 · 操作"
        bar.isOpaque = false
        bar.backgroundColor = .clear
        bar.hidesOnDeactivate = false
        bar.isReleasedWhenClosed = false
        bar.hasShadow = true
        bar.level = pin.level
        bar.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = NSHostingView(rootView: PinTextBar(model: self))
        host.sizingOptions = []
        bar.contentView = host
        pin.contentView?.addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                                        owner: pin, userInfo: nil))
        place()
        pin.addChildWindow(bar, ordered: .above)
        start()
    }

    func place() {
        overlay?.setContentsRectNeedsUpdate()
        guard let pin, let area = pin.screen?.visibleFrame else { return }
        let size = bar.frame.size
        let below = pin.frame.minY - size.height - 6
        let y = below >= area.minY ? below : pin.frame.maxY + 6
        bar.setFrameOrigin(CGPoint(x: max(area.minX, min(area.maxX - size.width, pin.frame.midX - size.width / 2)),
                                   y: max(area.minY, min(area.maxY - size.height, y))))
    }

    func start() {
        guard work == nil else { return }
        error = nil
        status = "正在识别文字…"
        pin?.contentView?.setAccessibilityLabel(status)
        work = Task {
            defer { work = nil }
            do {
                if isDocument {
                    let result = try await CaptureDocumentText.render(original)
                    try Task.checkCancellation()
                    guard !result.cells.isEmpty, !result.text.isEmpty else {
                        throw LumenError("没有识别到文字，已保留矫正原图")
                    }
                    show(result, language: "清晰文字")
                    return
                }
                guard case .translation(let store) = mode else {
                    try await recognize()
                    return
                }
                let translator = try CaptureTranslation(store: store)
                translationModel = translator.model
                let language = TranslationLanguages.name(translator.target)
                let blocks = try await CaptureTranslation.recognize(original)
                try Task.checkCancellation()
                status = "正在翻译为\(language)…"
                let result = try await translator.translate(blocks, in: original)
                try Task.checkCancellation()
                show(result, language: language)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                pin?.contentView?.setAccessibilityLabel(error.localizedDescription)
            }
        }
    }

    func show(_ result: CaptureTranslation.Rendered, language: String) {
        guard let pin, let image = pin.contentView else { return }
        pin.image = result.image
        text = result.text
        status = language
        let view = TranslationSelection(result, frame: image.bounds)
        view.onChange = { [weak self] selected in
            self?.hasSelection = selected
            self?.copied = false
        }
        image.addSubview(view)
        translated = view
        image.setAccessibilityLabel(isDocument ? "文档矫正，可直接选取文字" : "画框翻译，\(language)，可直接选取译文")
        image.setAccessibilityValue(text)
        hover(false)
    }

    private func recognize() async throws {
        guard ImageAnalyzer.isSupported else { throw LumenError("这台 Mac 不支持实况文本") }
        let input = try await ClipRecognition.screenInput(original)
        let result = try await ImageAnalyzer().analyze(input, orientation: .up, configuration: .init(.text))
        try Task.checkCancellation()
        guard result.hasResults(for: .text), !result.transcript.isEmpty else {
            throw LumenError("没有识别到文字，请重新框选更清晰的区域")
        }
        guard let image = pin?.contentView as? NSImageView else { return }
        let view = ImageAnalysisOverlayView(frame: image.bounds)
        view.autoresizingMask = [.width, .height]
        image.addSubview(view)
        view.trackingImageView = image
        view.delegate = self
        view.preferredInteractionTypes = .textSelection
        view.isSupplementaryInterfaceHidden = true
        view.analysis = result
        overlay = view
        text = result.transcript
        image.setAccessibilityLabel("OCR 贴图，可直接选取文字")
        image.setAccessibilityValue(text)
        hover(false)
    }

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        hasSelection = overlayView.hasActiveTextSelection
        copied = false
    }

    func handleTextKey(_ event: NSEvent) -> Bool {
        guard ready, !showingOriginal, event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return false }
        switch event.keyCode {
        case 0:
            if let overlay {
                let value = overlay.text
                overlay.selectedRanges = [value.startIndex..<value.endIndex]
            } else {
                translated?.selection = NSRange(location: 0, length: text.utf16.count)
            }
        case 8:
            if !event.isARepeat { copyText() }
        default: return false
        }
        return true
    }

    func hover(_ inside: Bool) {
        hiding?.cancel()
        setBarAlpha(1)
        guard ready, !inside else { return }
        hiding = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            guard let self, let pin, !pin.frame.contains(NSEvent.mouseLocation),
                  !bar.frame.contains(NSEvent.mouseLocation) else { return }
            self.setBarAlpha(0)
        }
    }

    private func setBarAlpha(_ target: CGFloat) {
        guard abs(bar.alphaValue - target) > 0.01 else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            bar.alphaValue = target
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                bar.animator().alphaValue = target
            }
        }
    }

    fileprivate func updateBarSize(_ measured: CGSize) {
        guard measured.width.isFinite, measured.height.isFinite, measured.width > 1, measured.height > 1 else { return }
        let width = min(460, max(280, ceil(measured.width)))
        let height = min(72, max(42, ceil(measured.height)))
        let next = CGSize(width: width, height: height)
        guard abs(bar.frame.width - next.width) > 1 || abs(bar.frame.height - next.height) > 1 else { return }
        bar.setContentSize(next)
        place()
    }

    @objc func toggle() {
        guard let translated else { return }
        showingOriginal.toggle()
        translated.selection = NSRange()
        translated.isHidden = showingOriginal
        copied = false
        pin?.image = showingOriginal ? original : translated.result.image
        pin?.contentView?.setAccessibilityLabel(showingOriginal ? "原图" : isDocument ? "文档矫正，可直接选取文字" : "画框翻译，\(status)")
        pin?.contentView?.setAccessibilityValue(showingOriginal ? nil : text)
        hover(false)
    }

    @objc func copyText() { copy(to: .general) }
    @objc func copyAll() { copy(to: .general, all: true) }

    func copy(to board: NSPasteboard, all: Bool = false) {
        var value = text
        if !all, let overlay, overlay.hasActiveTextSelection {
            value = overlay.selectedText
        } else if !all, let translated, translated.selection.length > 0 {
            value = (text as NSString).substring(with: translated.selection)
        }
        guard !value.isEmpty else { return }
        board.clearContents()
        copied = board.setString(value, forType: .string)
        if !copied { NSSound.beep() }
    }

    func close() { pin?.close() }

    func stop() {
        work?.cancel()
        hiding?.cancel()
        overlay?.removeFromSuperview()
        overlay = nil
        translated?.removeFromSuperview()
        translated = nil
        pin?.removeChildWindow(bar)
        bar.contentView = nil
        bar.close()
    }
}

private struct PinTextBar: View {
    let model: PinText
    @State private var reading = false

    var body: some View {
        HStack(spacing: 8) {
            if let error = model.error {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LumenStyle.amber)
                Text(error).font(.system(size: 12.5)).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(error)
                Spacer(minLength: 4)
                if !model.isOCR && !model.isDocument { icon("gearshape", "翻译设置", ScreenshotController.shared.translationSettings) }
                icon("arrow.clockwise", "重试", model.start)
            } else if model.ready && model.isDocument {
                Image(systemName: "doc.viewfinder").foregroundStyle(LumenStyle.accent)
                Text(model.showingOriginal ? "原图" : model.hasSelection ? "⌘C 复制所选" : "拖选文字").lineLimit(1)
                Spacer(minLength: 4)
                Button(model.toggleTitle, action: model.toggle)
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small).help("切换原图和清晰文字  空格")
                Button(model.copied ? "已复制" : model.hasSelection ? "复制所选" : "复制全部", action: model.copyText)
                    .buttonStyle(LumenButton(.primary)).controlSize(.small)
            } else if model.ready && model.isOCR {
                Image(systemName: "text.viewfinder").foregroundStyle(LumenStyle.accent)
                Text(model.hasSelection ? "⌘C 复制所选文字" : "拖选文字 · ⌥ 拖动贴图").lineLimit(1)
                Spacer(minLength: 4)
                Button(model.copied ? "已复制" : model.hasSelection ? "复制所选" : "复制全部", action: model.copyText)
                    .buttonStyle(LumenButton(.primary)).controlSize(.small)
            } else if model.ready {
                Image(systemName: "character.bubble.fill").foregroundStyle(LumenStyle.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.showingOriginal ? "原图" : model.hasSelection ? "⌘C 复制所选" : model.status)
                        .fontWeight(.medium).lineLimit(1)
                    Text(verbatim: model.translationModel).font(.caption2).foregroundStyle(LumenStyle.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }.help(model.translationModel)
                Spacer(minLength: 4)
                Button(model.toggleTitle, action: model.toggle)
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small).help("切换原图和译图  空格")
                Button(model.copied ? "已复制" : model.hasSelection ? "复制所选" : "复制译文", action: model.copyText)
                    .buttonStyle(LumenButton(.primary)).controlSize(.small)
                icon("text.alignleft", "查看完整译文") { reading.toggle() }
                    .popover(isPresented: $reading) {
                        ScrollView {
                            Text(verbatim: model.text).font(.system(size: 14.5)).lineSpacing(4)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                        }
                        .frame(width: 360, height: 220)
                        .background(LumenStyle.background)
                    }
            } else {
                ProgressView().controlSize(.small)
                Text(model.translationModel.isEmpty ? model.status : model.status + " · " + model.translationModel)
                    .foregroundStyle(LumenStyle.secondary).lineLimit(1).truncationMode(.middle).help(model.translationModel)
                Spacer(minLength: 4)
            }
            Divider().frame(height: 16).opacity(0.6)
            icon("xmark", "关闭贴图", model.close)
        }
        .font(.system(size: 13)).foregroundStyle(.white).buttonStyle(.plain)
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 6)
        .frame(minHeight: 42)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            Task { @MainActor in model.updateBarSize(size) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            PanelGlass(radius: 16)
            LinearGradient(colors: [LumenStyle.surface.opacity(0.76), LumenStyle.background.opacity(0.84)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .clipShape(LumenStyle.card)
        }
        .overlay(LumenStyle.card.strokeBorder(LumenStyle.rim.opacity(0.72), lineWidth: 0.8).allowsHitTesting(false))
        .environment(\.colorScheme, .dark)
        .onHover { model.hover($0 || reading) }
        .onChange(of: reading) { _, open in model.hover(open) }
    }

    private func icon(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12.5, weight: .medium)).frame(width: 26, height: 26)
        }
        .buttonStyle(LumenButton(.icon))
        .controlSize(.small)
        .accessibilityLabel(label).help(label)
    }
}
