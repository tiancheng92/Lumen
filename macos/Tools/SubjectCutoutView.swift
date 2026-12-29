import SwiftUI
import UniformTypeIdentifiers

struct SubjectCutoutView: View {
    enum DisplayMode: String, CaseIterable {
        case cutout = "抠图"
        case original = "原图"
    }

    unowned let panel: SearchPanel
    var initialImage: CGImage?
    var initialURL: URL?
    var initialLabel: String = ""

    @State private var sourceLabel = ""
    @State private var sourceImage: CGImage?
    @State private var output: CutoutOutput?
    @State private var displayMode: DisplayMode = .cutout
    @State private var trimTransparent = true
    @State private var loading = false
    @State private var error = ""
    @State private var copied = false
    @State private var dropTargeted = false
    @State private var work: Task<Void, Never>?
    @State private var initialized = false

    private var activeImage: CGImage? {
        guard let output else { return sourceImage }
        if displayMode == .original { return output.original }
        return trimTransparent ? output.trimmed : output.full
    }

    private var exportImage: CGImage? {
        guard let output else { return nil }
        return trimTransparent ? output.trimmed : output.full
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                LumenBackButton(action: panel.back)
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Color(red: 0.45, green: 0.34, blue: 0.82).gradient,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
                Text("一键抠图").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("剪贴板") { loadFromClipboard() }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                Button("选择图片…") { pickFile() }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                if output != nil {
                    LumenSegments(selection: displayMode, spacing: 2) { group in
                        ForEach(DisplayMode.allCases, id: \.self) { mode in
                            Button { displayMode = mode } label: {
                                Text(mode.rawValue).font(.system(size: 12, weight: .medium))
                                    .lumenSegment(selected: displayMode == mode, in: group)
                            }.focusable(false)
                        }
                    }
                    .padding(2)
                    .background(Color.primary.opacity(0.06), in: LumenStyle.control)
                    .overlay(LumenStyle.control.strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.6).allowsHitTesting(false))
                }
            }
            .buttonStyle(.plain)
            .lumenPageHeader()
            Divider()
            stage
            HStack(spacing: 10) {
                if !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(LumenStyle.amber).lineLimit(1).help(error)
                } else if copied {
                    Label("透明 PNG 已复制到剪贴板", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(LumenStyle.mint)
                } else if let output, let img = exportImage {
                    Text("\(img.width) × \(img.height) px · 识别到 \(output.instanceCount) 个主体")
                        .monospacedDigit().foregroundStyle(LumenStyle.secondary)
                } else {
                    Label("macOS Vision 纯本机推理，图片不上传", systemImage: "lock.shield")
                        .foregroundStyle(LumenStyle.secondary)
                }
                Spacer(minLength: 4)
                if let img = exportImage {
                    Button { pinImage(img) } label: {
                        Label("贴到桌面", systemImage: "pin")
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                    Button { SubjectCutout.saveAs(img, baseName: sourceLabel, in: panel) } label: {
                        HStack(spacing: 4) {
                            Text("保存 PNG")
                            Text("⌘").lumenKey()
                            Text("S").lumenKey()
                        }
                    }
                    .buttonStyle(LumenButton(.secondary)).controlSize(.small)
                    .keyboardShortcut("s", modifiers: .command)
                    Button { copyImage(img) } label: {
                        HStack(spacing: 5) {
                            Text(copied ? "已复制" : "复制透明 PNG")
                            Text("⌘").lumenKey()
                            Text("↵").lumenKey()
                        }
                    }
                    .buttonStyle(LumenButton(.primary))
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .lumenFooter()
        }
        .font(.system(size: 13))
        .modifier(PageMotion(depth: 1, panel: panel))
        .onAppear {
            if !initialized {
                initialized = true
                if let initialImage {
                    process(initialImage, label: initialLabel.isEmpty ? "图片" : initialLabel)
                } else if let initialURL {
                    load(url: initialURL)
                } else {
                    loadFromClipboard(quiet: true)
                }
            } else if output == nil && !loading && error.isEmpty, let sourceImage {
                process(sourceImage, label: sourceLabel.isEmpty ? "图片" : sourceLabel)
            }
        }
        .onChange(of: trimTransparent) { _, _ in copied = false }
        .onDisappear {
            work?.cancel()
            work = nil
            loading = false
        }
    }

    private var stage: some View {
        VStack(spacing: 10) {
            ZStack {
                if let image = activeImage {
                    CheckerboardView()
                        .clipShape(LumenStyle.card)
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .padding(14)
                        .shadow(color: .black.opacity(displayMode == .cutout && output != nil ? 0.45 : 0.15),
                                radius: displayMode == .cutout && output != nil ? 12 : 4, y: 4)
                } else if !loading {
                    LumenEmptyState(
                        symbol: "wand.and.stars",
                        tint: LumenStyle.accent,
                        title: "拖入图片、从剪贴板读取或选择本地图片",
                        subtitle: "使用 macOS Vision 原生神经网络在本地分离前景主体，输出透明背景 PNG。"
                    ) {
                        HStack(spacing: 10) {
                            Button("从剪贴板读取") { loadFromClipboard() }
                                .buttonStyle(LumenButton(.primary))
                            Button("选择图片…") { pickFile() }
                                .buttonStyle(LumenButton(.secondary))
                        }
                        .padding(.top, 4)
                    }
                }
                if loading {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.regular)
                        Text("正在通过本地 Vision 提取前景主体…")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(LumenStyle.ink)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 14)
                    .background(LumenStyle.surface.opacity(0.9), in: LumenStyle.card)
                    .overlay(LumenStyle.card.strokeBorder(LumenStyle.rim, lineWidth: 0.8))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LumenStyle.cardSurface.opacity(0.45), in: LumenStyle.card)
            .overlay(LumenStyle.card.strokeBorder(
                dropTargeted ? AnyShapeStyle(LumenStyle.accent) : AnyShapeStyle(LumenStyle.rim.opacity(0.65)),
                lineWidth: dropTargeted ? 1.5 : 0.8
            ))
            .dropDestination(for: URL.self) { items, _ in
                guard let url = items.first(where: SubjectCutout.supportsFile) else { return false }
                load(url: url)
                return true
            } isTargeted: { dropTargeted = $0 }

            if output != nil {
                HStack(spacing: 12) {
                    if !sourceLabel.isEmpty {
                        Label(sourceLabel, systemImage: "photo")
                            .font(.system(size: 12))
                            .foregroundStyle(LumenStyle.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Toggle("裁去透明边距", isOn: $trimTransparent)
                        .toggleStyle(.switch).tint(LumenStyle.primary).controlSize(.small)
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    private func load(url: URL) {
        copied = false
        do {
            let image = try SubjectCutout.loadCGImage(from: url)
            process(image, label: url.lastPathComponent)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadFromClipboard(quiet: Bool = false) {
        copied = false
        if let loaded = SubjectCutout.loadFromPasteboard() {
            process(loaded.image, label: loaded.label)
        } else if !quiet {
            error = "剪贴板中没有可用的图片或图片文件"
        }
    }

    private func pickFile() {
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = [.image]
        dialog.allowsMultipleSelection = false
        dialog.canChooseDirectories = false
        dialog.beginSheetModal(for: panel) { response in
            guard response == .OK, let url = dialog.url else { return }
            load(url: url)
        }
    }

    private func process(_ image: CGImage, label: String) {
        work?.cancel()
        sourceImage = image
        sourceLabel = label
        output = nil
        error = ""
        copied = false
        displayMode = .cutout
        loading = true
        work = Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try SubjectCutout.removeBackground(from: image)
                }.value
                guard !Task.isCancelled else { return }
                output = result
                loading = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                loading = false
            }
        }
    }

    private func copyImage(_ image: CGImage) {
        copied = SubjectCutout.copy(image)
        if !copied { error = "无法将透明图片写入剪贴板" }
    }

    private func pinImage(_ image: CGImage) {
        let targetScreen = SearchPanel.pointerScreen ?? NSScreen.main
        let screen = targetScreen?.visibleFrame ?? panel.frame
        let scale = targetScreen?.backingScaleFactor ?? 2
        let rawW = CGFloat(image.width) / scale
        let rawH = CGFloat(image.height) / scale
        let maxW = screen.width * 0.65
        let maxH = screen.height * 0.65
        let ratio = min(1, min(maxW / max(1, rawW), maxH / max(1, rawH)))
        let size = CGSize(width: max(64, (rawW * ratio).rounded()), height: max(64, (rawH * ratio).rounded()))
        let rect = CGRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                          width: size.width, height: size.height)
        panel.dismiss(immediately: true)
        ScreenshotController.shared.showPin(image, frame: rect, isCutout: true)
    }
}

private struct CheckerboardView: View {
    var body: some View {
        Canvas { ctx, size in
            let cell: CGFloat = 10
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.13)))
            let cols = Int(ceil(size.width / cell))
            let rows = Int(ceil(size.height / cell))
            var light = Path()
            for r in 0..<rows {
                for c in 0..<cols where (r + c).isMultiple(of: 2) {
                    light.addRect(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell, width: cell, height: cell))
                }
            }
            ctx.fill(light, with: .color(Color(white: 0.18)))
        }
        .accessibilityHidden(true)
    }
}

extension SubjectCutoutView: PanelPage {
    var pageTitle: String { "一键抠图" }

    func show(restoring: NSView?, opening: Bool) {
        panel.displayTool(self, restoring: restoring)
    }

    func lostFocus() {
        if panel.attachedSheet == nil { panel.dismiss() }
    }
}
