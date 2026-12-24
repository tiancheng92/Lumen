import Darwin
import Quartz
import SwiftUI
import UniformTypeIdentifiers

extension Hit {
    var supportsFilePreview: Bool { kind == .file || kind == .folder }
}

extension Launcher {
    // SearchPanel dispatches here only after the input method and command menus.
    func handleFilePreview(_ event: NSEvent, editor: NSTextView?) -> Bool {
        guard editor?.hasMarkedText() != true else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 49, previewedFile != nil || filePreviewCandidate != nil {
            if flags.isEmpty {
                if !event.isARepeat { previewedFile = previewedFile == nil ? filePreviewCandidate : nil }
                return true
            }
            if flags == .shift, let editor {
                previewedFile = nil
                editor.insertText(" ", replacementRange: editor.selectedRange())
                return true
            }
        }
        guard previewedFile != nil else { return false }
        if flags.isEmpty, event.keyCode == 125 || event.keyCode == 126 {
            stepFilePreview(event.keyCode == 125 ? 1 : -1)
            return true
        }
        // Escape stays in search. Other keys keep their normal behavior.
        previewedFile = nil
        return flags.isEmpty && event.keyCode == 53
    }

    func stepFilePreview(_ delta: Int) {
        guard previewedFile != nil, hits.indices.contains(selected) else { return }
        var index = selected
        repeat {
            index = (index + hits.count + delta) % hits.count
            if hits[index].supportsFilePreview {
                selected = index
                previewedFile = hits[index]
                return
            }
        } while index != selected
    }
}

enum FilePreviewContent: Sendable, Equatable {
    case code(String, String)
    case quickLook
    case unavailable

    static func load(_ url: URL) -> Self {
        // Check before handing the URL to Quick Look, which may itself fetch cloud content.
        var info = stat()
        var volume = statfs()
        guard !Task.isCancelled, url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              !url.path.utf8.contains(0), lstat(url.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
              info.st_mode & S_IFMT == S_IFDIR || info.st_mode & S_IFMT == S_IFREG,
              statfs(url.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return .unavailable }
        if info.st_mode & S_IFMT == S_IFDIR { return .quickLook }
        var limit = CodeHighlight.byteLimit
        guard info.st_size > 0, info.st_size <= limit else { return .quickLook }
        let filename = url.lastPathComponent
        if !url.pathExtension.isEmpty, let type = UTType(filenameExtension: url.pathExtension),
           !type.isDynamic, !type.conforms(to: .text), CodeHighlight.language(for: "", filename: filename) == nil {
            return .quickLook
        }
        guard !Task.isCancelled, let data = ClipDocuments.read(url, copiedAt: .now, budget: &limit),
              !Task.isCancelled else { return .unavailable }
        guard !data.contains(where: { $0 < 32 && $0 != 9 && $0 != 10 && $0 != 13 }),
              var text = String(data: data, encoding: .utf8) else { return .quickLook }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        guard !text.isEmpty, let language = CodeHighlight.language(for: text, filename: filename) else { return .quickLook }
        return .code(text, language)
    }
}

struct FilePreview: View {
    let url: URL
    @State private var loaded: (url: URL, content: FilePreviewContent)?

    var body: some View {
        ZStack {
            if let loaded, loaded.url == url {
                switch loaded.content {
                case .code(let text, let language):
                    CodePreview(text: text, language: language).id(url)
                case .quickLook:
                    SystemFilePreview(url: url)
                case .unavailable:
                    Text("此项目暂时无法在本机预览").foregroundStyle(.secondary)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            loaded = nil
            let task = Task.detached(priority: .userInitiated) { [url] in FilePreviewContent.load(url) }
            let content = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            if !Task.isCancelled { loaded = (url, content) }
        }
    }
}

// Embedding Quick Look keeps the search field's editor, selection and input method active.
private struct SystemFilePreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSView {
        guard let preview = QLPreviewView(frame: .zero, style: .normal) else {
            return NSTextField(labelWithString: "系统快速查看暂不可用")
        }
        preview.shouldCloseWithWindow = false
        preview.autostarts = false
        return preview
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let preview = view as? QLPreviewView, preview.previewItem?.previewItemURL != url else { return }
        preview.previewItem = url as NSURL
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        (view as? QLPreviewView)?.close()
    }
}

struct FilePreviewFooter: View {
    let launcher: Launcher
    let hit: Hit

    var body: some View {
        HStack(spacing: 10) {
            Label(hit.title, systemImage: hit.kind == .folder ? "folder" : "doc")
                .lineLimit(1).truncationMode(.middle).help(hit.path)
            Spacer(minLength: 0)
            Button { launcher.stepFilePreview(-1) } label: {
                Image(systemName: "arrow.up")
            }.buttonStyle(LumenButton(.icon)).help("上一个项目 ↑").accessibilityLabel("上一个项目")
            Button { launcher.stepFilePreview(1) } label: {
                Image(systemName: "arrow.down")
            }.buttonStyle(LumenButton(.icon)).help("下一个项目 ↓").accessibilityLabel("下一个项目")
            Button { launcher.previewedFile = nil } label: {
                HStack(spacing: 5) {
                    Text("关闭预览")
                    Text("空格").lumenKey()
                }
            }.buttonStyle(LumenButton(.secondary)).help("按空格或 Esc 关闭预览")
        }
        .font(.system(size: 13)).focusable(false)
    }
}
