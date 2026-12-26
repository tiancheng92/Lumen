import AppKit
import SwiftUI

@MainActor @Observable
private final class LyricsOverlayState {
    var hovered = false
    var maxTextWidth = CloudMusicLyricsOverlay.maxCardContentWidth
}

@MainActor
final class CloudMusicLyricsOverlay {
    private unowned let player: CloudMusicPlayer
    private let state = LyricsOverlayState()
    private var panel: LyricsPanel?
    private var renderedSize: CGSize?
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?
    private var dragging = false
    private var dragOriginOffset: CGPoint?

    static let outerPadding: CGFloat = 14
    static let horizontalPadding: CGFloat = 18
    static let verticalPadding: CGFloat = 11
    static let accentBarAllowance: CGFloat = 13
    static let maxCardContentWidth: CGFloat = 560

    init(player: CloudMusicPlayer) {
        self.player = player
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition() }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    static func primaryText(for player: CloudMusicPlayer) -> String {
        if let line = player.currentLyric?.text, !line.isEmpty { return line }
        guard let song = player.current else { return "" }
        return [song.title, song.artist].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func secondaryText(for player: CloudMusicPlayer) -> String? {
        guard player.lyricsTranslationEnabled,
              let translation = player.currentLyric?.translation,
              !translation.isEmpty else { return nil }
        return translation
    }

    private static func textWidth(in area: CGRect) -> CGFloat {
        min(maxCardContentWidth, max(220, area.width - 132))
    }

    static func measuredSize(primary: String, secondary: String?, hovered: Bool, in area: CGRect) -> CGSize {
        let maxTextWidth = textWidth(in: area)
        let primaryFont = NSFont.systemFont(ofSize: 16, weight: .semibold)
        let secondaryFont = NSFont.systemFont(ofSize: 12.5, weight: .regular)

        let primaryMeasure = measureText(primary, font: primaryFont, maxWidth: maxTextWidth)
        let secondaryMeasure = measureText(secondary ?? "", font: secondaryFont, maxWidth: maxTextWidth)

        let controlsWidth: CGFloat = hovered ? 124 : 0
        let rawTextWidth = max(primaryMeasure.width, secondaryMeasure.width)
        let textWidth = min(maxTextWidth, ceil(rawTextWidth) + 24)
        let contentWidth = max(controlsWidth, max(84, textWidth))

        let primaryHeight = primary.isEmpty ? 0 : ceil(primaryMeasure.height) + 8
        let secondaryHeight = secondaryMeasure.height > 0 ? ceil(secondaryMeasure.height) + 8 : 0
        let controlsHeight: CGFloat = hovered ? 26 : 0
        let visibleBlocks = (primary.isEmpty ? 0 : 1) + (secondaryMeasure.height > 0 ? 1 : 0) + (hovered ? 1 : 0)
        let stackSpacing = CGFloat(max(0, visibleBlocks - 1)) * 4

        let content = CGSize(width: contentWidth + accentBarAllowance,
                             height: primaryHeight + secondaryHeight + controlsHeight + stackSpacing)
        return panelSize(for: content, in: area)
    }

    static func panelSize(for content: CGSize, in area: CGRect) -> CGSize {
        CGSize(
            width: min(max(200, area.width - 32), ceil(content.width) + 2 * (horizontalPadding + outerPadding)),
            height: min(max(80, area.height - 48), ceil(content.height) + 2 * (verticalPadding + outerPadding))
        )
    }

    private static func measureText(_ text: String, font: NSFont, maxWidth: CGFloat) -> CGSize {
        guard !text.isEmpty else { return .zero }
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let natural = (text as NSString).boundingRect(
            with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
            options: options,
            attributes: attributes
        ).size
        // When close to the wrap boundary, also measure slightly narrower so SwiftUI kerning
        // differences cannot push a line onto an extra row without vertical headroom.
        guard ceil(natural.width) + 24 > maxWidth else { return natural }
        let conservative = (text as NSString).boundingRect(
            with: CGSize(width: max(120, maxWidth - 16), height: .greatestFiniteMagnitude),
            options: options,
            attributes: attributes
        ).size
        return CGSize(width: max(natural.width, conservative.width),
                      height: max(natural.height, conservative.height))
    }

    static func placement(_ size: CGSize, in area: CGRect, customNormalized: CGPoint?) -> CGRect {
        let margin: CGFloat = 10
        let width = min(ceil(size.width), max(160, area.width - margin * 2))
        let height = min(ceil(size.height), max(48, area.height - margin * 2))
        if let normalized = customNormalized {
            let maxX = max(area.minX, area.maxX - width)
            let maxY = max(area.minY, area.maxY - height)
            let x = area.minX + min(1, max(0, normalized.x)) * (maxX - area.minX)
            let y = area.minY + min(1, max(0, normalized.y)) * (maxY - area.minY)
            return CGRect(x: floor(x), y: floor(y), width: width, height: height)
        }
        // Default: anchored cleanly to the bottom-right corner of the screen's visible frame.
        let x = max(area.minX + margin, area.maxX - margin - width)
        let y = area.minY + margin
        return CGRect(x: floor(x), y: floor(y), width: width, height: height)
    }

    static func normalizedPosition(for frame: CGRect, in area: CGRect) -> CGPoint {
        let spanX = max(1, area.width - frame.width)
        let spanY = max(1, area.height - frame.height)
        let rx = min(1, max(0, (frame.minX - area.minX) / spanX))
        let ry = min(1, max(0, (frame.minY - area.minY) / spanY))
        return CGPoint(x: rx, y: ry)
    }

    private var shouldShow: Bool {
        player.lyricsEnabled && player.current != nil && (player.playing || state.hovered || dragging)
    }

    func sync() {
        guard shouldShow else {
            state.hovered = false
            panel?.orderOut(nil)
            return
        }
        let target = ensurePanel()
        updateLayout(on: target)
        if !target.isVisible { target.orderFrontRegardless() }
    }

    func hide() {
        state.hovered = false
        dragging = false
        dragOriginOffset = nil
        panel?.orderOut(nil)
    }

    private func reposition() {
        guard let panel, panel.isVisible, !dragging else { return }
        updateLayout(on: panel)
    }

    private func updateLayout(on panel: LyricsPanel) {
        let area = activeScreenArea()
        state.maxTextWidth = Self.textWidth(in: area)
        let size = renderedSize.map { Self.panelSize(for: $0, in: area) } ?? Self.measuredSize(
            primary: Self.primaryText(for: player),
            secondary: Self.secondaryText(for: player),
            hovered: state.hovered,
            in: area
        )
        panel.applySize(size, in: area, customNormalized: player.lyricsPosition, dragging: dragging)
    }

    private func activeScreenArea() -> CGRect {
        let screen = (panel?.isVisible == true ? panel?.screen : nil)
            ?? NSScreen.main
            ?? SearchPanel.pointerScreen
            ?? NSScreen.screens.first
        return screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func ensurePanel() -> LyricsPanel {
        if let panel { return panel }
        let created = LyricsPanel(
            player: player,
            state: state,
            onHoverChanged: { [weak self] isHovered in
                guard let self else { return }
                self.state.hovered = isHovered
                self.sync()
            },
            onRenderedSize: { [weak self] size in
                guard size.width.isFinite, size.height.isFinite, size.width > 1, size.height > 1 else { return }
                Task { @MainActor [weak self] in
                    self?.renderedSize = size
                    self?.reposition()
                }
            },
            onDragChanged: { [weak self] in
                guard let self, let panel = self.panel else { return }
                let mouse = NSEvent.mouseLocation
                if self.dragOriginOffset == nil {
                    self.dragging = true
                    self.dragOriginOffset = CGPoint(x: mouse.x - panel.frame.minX, y: mouse.y - panel.frame.minY)
                }
                guard let offset = self.dragOriginOffset else { return }
                let area = self.activeScreenArea()
                let x = min(max(area.minX, mouse.x - offset.x), max(area.minX, area.maxX - panel.frame.width))
                let y = min(max(area.minY, mouse.y - offset.y), max(area.minY, area.maxY - panel.frame.height))
                panel.setFrameOrigin(CGPoint(x: floor(x), y: floor(y)))
            },
            onDragEnded: { [weak self] in
                guard let self, let panel = self.panel, self.dragOriginOffset != nil else { return }
                self.dragOriginOffset = nil
                self.dragging = false
                let area = self.activeScreenArea()
                self.player.setLyricsPosition(Self.normalizedPosition(for: panel.frame, in: area))
            }
        )
        panel = created
        return created
    }
}

@MainActor
private final class LyricsPanel: NSPanel {
    private var targetFrame: CGRect = .zero

    init(player: CloudMusicPlayer,
         state: LyricsOverlayState,
         onHoverChanged: @escaping (Bool) -> Void,
         onRenderedSize: @escaping (CGSize) -> Void,
         onDragChanged: @escaping () -> Void,
         onDragEnded: @escaping () -> Void) {
        let root = LyricsOverlayView(
            music: player,
            state: state,
            onHoverChanged: onHoverChanged,
            onRenderedSize: onRenderedSize,
            onDragChanged: onDragChanged,
            onDragEnded: onDragEnded
        )
        let hostingView = NSHostingView(rootView: root)
        super.init(contentRect: CGRect(x: 0, y: 0, width: 320, height: 76),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Lumen 桌面字幕"
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        animationBehavior = .none
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        hostingView.sizingOptions = []
        hostingView.autoresizingMask = [.width, .height]
        contentView = hostingView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    func applySize(_ size: CGSize, in area: CGRect, customNormalized: CGPoint?, dragging: Bool) {
        let target: CGRect
        if dragging {
            target = CGRect(x: frame.minX, y: frame.minY, width: ceil(size.width), height: ceil(size.height))
        } else {
            target = CloudMusicLyricsOverlay.placement(size, in: area, customNormalized: customNormalized)
        }
        guard target != targetFrame || dragging || !isVisible else { return }
        let animate = isVisible && !dragging && target.size != targetFrame.size
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        targetFrame = target
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().setFrame(target, display: true)
            }
        } else if frame != target {
            setFrame(target, display: true)
        }
    }
}

private struct LyricsControlIconButton: View {
    let symbol: String
    var fontSize: CGFloat = 10
    var disabled: Bool = false
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(.white.opacity(disabled ? 0.35 : (hovered ? 1.0 : 0.84)))
                .frame(width: 22, height: 20)
                .background(hovered && !disabled ? Color.white.opacity(0.16) : .clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovered = $0 }
        .help(help)
    }
}

private struct LyricsOverlayView: View {
    let music: CloudMusicPlayer
    let state: LyricsOverlayState
    let onHoverChanged: (Bool) -> Void
    let onRenderedSize: (CGSize) -> Void
    let onDragChanged: () -> Void
    let onDragEnded: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trailingAligned: Bool {
        guard let pos = music.lyricsPosition else { return true }
        return pos.x >= 0.5
    }

    private var accentBar: some View {
        Capsule()
            .fill(
                LinearGradient(
                    colors: [
                        Color(red: 1.0, green: 0.45, blue: 0.49),
                        Color(red: 0.88, green: 0.20, blue: 0.28)
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            )
            .frame(width: 2.5)
            .padding(.vertical, 2)
            .opacity(music.playing ? 0.92 : 0.45)
    }

    var body: some View {
        let primaryText = CloudMusicLyricsOverlay.primaryText(for: music)
        let secondaryText = CloudMusicLyricsOverlay.secondaryText(for: music)
        let alignment: Alignment = trailingAligned ? .bottomTrailing : .bottomLeading
        let animate = !reduceMotion && music.currentLyric != nil
        VStack(alignment: trailingAligned ? .trailing : .leading, spacing: 4) {
            if state.hovered {
                HStack(spacing: 3) {
                    LyricsControlIconButton(
                        symbol: music.playing ? "pause.fill" : "play.fill",
                        help: music.playing ? "暂停" : "播放",
                        action: music.toggle
                    )
                    LyricsControlIconButton(
                        symbol: "forward.end.fill",
                        disabled: !music.canSkip,
                        help: "下一首",
                        action: { music.skip(1) }
                    )
                    if music.hasCustomLyricsPosition {
                        LyricsControlIconButton(
                            symbol: "arrow.down.right.circle",
                            fontSize: 11,
                            help: "恢复右下角默认位置",
                            action: music.resetLyricsPosition
                        )
                    }
                    LyricsControlIconButton(
                        symbol: "xmark",
                        help: "关闭桌面字幕",
                        action: { music.setLyricsEnabled(false) }
                    )
                }
                .padding(.horizontal, 4).padding(.vertical, 2)
                .background(.white.opacity(0.11), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.6))
            }

            let lines = VStack(alignment: trailingAligned ? .trailing : .leading, spacing: 3) {
                if !primaryText.isEmpty {
                    Text(verbatim: primaryText)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.48), radius: 2, y: 1)
                        .multilineTextAlignment(trailingAligned ? .trailing : .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let secondaryText {
                    Text(verbatim: secondaryText)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(.white.opacity(0.76))
                        .shadow(color: .black.opacity(0.35), radius: 1.5, y: 1)
                        .multilineTextAlignment(trailingAligned ? .trailing : .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // Measure only the new lines and let the outgoing text slide within the resizing card.
            lines.hidden().overlay(alignment: alignment) {
                ZStack(alignment: alignment) {
                    lines.frame(width: state.maxTextWidth, alignment: alignment)
                        .id(primaryText)
                        .transition(.push(from: .bottom))
                }
                .animation(animate ? .smooth(duration: 0.24) : nil, value: primaryText)
                .id(music.current?.id)
                .clipped()
            }
            .padding(trailingAligned ? .trailing : .leading, CloudMusicLyricsOverlay.accentBarAllowance)
            .overlay(alignment: trailingAligned ? .trailing : .leading) {
                accentBar
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            onRenderedSize(size)
        }
        .frame(width: state.maxTextWidth + CloudMusicLyricsOverlay.accentBarAllowance, alignment: alignment)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: alignment)
        .clipped()
        .padding(.horizontal, CloudMusicLyricsOverlay.horizontalPadding)
        .padding(.vertical, CloudMusicLyricsOverlay.verticalPadding)
        .background {
            let shape = LumenStyle.card
            shape
                .fill(.ultraThinMaterial)
                .overlay(
                    shape.fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.08, green: 0.085, blue: 0.11).opacity(state.hovered ? 0.84 : 0.72),
                                Color(red: 0.04, green: 0.045, blue: 0.065).opacity(state.hovered ? 0.86 : 0.76)
                            ],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    )
                )
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                .white.opacity(state.hovered ? 0.30 : 0.20),
                                .white.opacity(state.hovered ? 0.12 : 0.07),
                                Color(red: 1.0, green: 0.45, blue: 0.49).opacity(state.hovered ? 0.22 : 0.12)
                            ],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                )
                .shadow(color: .black.opacity(0.34), radius: 12, y: 5)
        }
        .gesture(
            DragGesture(minimumDistance: 4)
                .onChanged { _ in onDragChanged() }
                .onEnded { _ in onDragEnded() }
        )
        .onHover { inside in
            onHoverChanged(inside)
        }
        .padding(CloudMusicLyricsOverlay.outerPadding)
    }
}
