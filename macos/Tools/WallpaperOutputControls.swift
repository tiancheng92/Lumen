import SwiftUI
import UniformTypeIdentifiers

struct WallpaperOutputControls: View {
    let flow: Wallpapers
    let display: WallpaperDisplay
    let item: WallpaperItem?
    let panel: NSWindow
    private var output: WallpaperOutput { flow.output }

    private func setting<Value>(_ key: WritableKeyPath<WallpaperExportSettings, Value>) -> Binding<Value> {
        Binding(get: { output.settings[keyPath: key] }, set: {
            var settings = output.settings
            settings[keyPath: key] = $0
            output.update(settings)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let fraction = output.progress {
                ProgressView(value: fraction)
                HStack {
                    Text(fraction, format: .percent).monospacedDigit()
                    Spacer()
                    Button("取消任务", action: output.cancel)
                }
            }
            if !output.status.isEmpty { Text(output.status).fixedSize(horizontal: false, vertical: true) }
            if output.recovery { Button("重试恢复桌面") { output.session(locked: false) } }
            if output.locked { Button("关闭动态锁屏", action: output.disableLock) }
            if let item, display.playing == item.id {
                if let scene = display.player as? WallpaperScene {
                    HStack {
                        Button("拍摄快照") { output.snapshot(scene) }
                        Button("快照目录") {
                            if let folder = try? WallpaperOutput.snapshots() { NSWorkspace.shared.open(folder) }
                        }
                        Menu {
                            Button("清空脚本存储…") { reset(scene) }
                            Button("重新加载场景") { flow.retry(display) }
                        } label: { Image(systemName: "ellipsis.circle") }
                            .menuIndicator(.hidden).fixedSize().accessibilityLabel("场景操作")
                    }.disabled(display.loading || output.progress != nil)
                    Divider()
                }
                if #available(macOS 14.2, *) {
                    exportControls(item).disabled(display.loading || output.progress != nil)
                } else { Text("视频烘焙与屏保需要 macOS 14.2 或更高版本。") }
            } else { Text("应用一张壁纸后可导出视频和生成屏保。").foregroundStyle(.secondary) }
            Button("打开系统屏保设置") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension")!)
            }
        }.buttonStyle(LumenButton(.secondary))
    }

    @ViewBuilder private func exportControls(_ item: WallpaperItem) -> some View {
        let queue = flow.plan(display).rotation.compactMap { id in flow.settings.library.first { $0.id == id } }
        Text("烘焙为无声 MP4").font(.headline)
        Picker("时长", selection: setting(\.seconds)) {
            ForEach([1, 5, 10, 15, 30, 60, 120, 300, 600], id: \.self) { Text("\($0) 秒").tag($0) }
        }
        Toggle("跟随显示器比例", isOn: setting(\.followDisplay))
        Picker("分辨率", selection: setting(\.width)) {
            ForEach(WallpaperExportSettings.widths, id: \.self) { edge in
                let size = output.settings.dimensions(for: display.frame.size, longEdge: edge)
                Text("\(size.width) × \(size.height)").tag(edge)
            }
        }
        Picker("帧率", selection: setting(\.fps)) {
            ForEach([24, 30, 60], id: \.self) { Text("\($0) FPS").tag($0) }
        }
        HStack {
            Button("导出当前…") { chooseFile(item) }
            Button("导出轮播队列…") { chooseDirectory(queue) }.disabled(queue.isEmpty)
        }
        Text("网页和极光时钟导出需录屏权限。仅录制离屏的壁纸画面。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Divider()
        Text("系统屏保与锁屏").font(.headline)
        Text("用以上设置生成循环视频。画面与桌面独立，不会采集系统音频。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Button("生成并安装屏保…") { confirm(item, lock: false) }
        if item.kind == .video || item.kind == .scene {
            Button(output.locked ? "更新动态锁屏…" : "启用实验性动态锁屏…") { confirm(item, lock: true) }
        }
    }

    private func reset(_ scene: WallpaperScene) {
        let alert = NSAlert()
        alert.messageText = "清空此场景的脚本存储？"
        alert.informativeText = "将丢弃此显示器上该场景的脚本进度。作品设置和预设会保留。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "清空")
        alert.beginSheetModal(for: panel) { if $0 == .alertSecondButtonReturn { scene.resetScriptStorage() } }
    }

    private func chooseFile(_ item: WallpaperItem) {
        let picker = NSSavePanel()
        picker.allowedContentTypes = [.mpeg4Movie]
        picker.nameFieldStringValue = item.title.replacingOccurrences(of: "/", with: "-") + ".mp4"
        picker.beginSheetModal(for: panel) { response in
            guard response == .OK, let url = picker.url else { return }
            output.export([item], to: .file(url), flow: flow, display: display)
        }
    }

    private func chooseDirectory(_ queue: [WallpaperItem]) {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        picker.prompt = "导出 \(queue.count) 项"
        picker.beginSheetModal(for: panel) { response in
            guard response == .OK, let folder = picker.url else { return }
            output.export(queue, to: .batch(folder), flow: flow, display: display)
        }
    }

    private func confirm(_ item: WallpaperItem, lock: Bool) {
        let alert = NSAlert()
        alert.messageText = lock ? "启用实验性动态锁屏？" : "将当前作品制作为 Lumen 屏保？"
        alert.informativeText = lock
            ? "会替换 Lumen 的锁屏视频，安装锁屏屏保。Lumen 运行期间，锁屏会临时更改所有桌面的系统墙纸配置并重新启动墙纸服务，解锁时恢复。依赖未公开格式，系统更新或异常退出可能导致恢复失败。不会更改密码要求。输入「我同意」继续。"
            : "会更新 Lumen 的屏保组件和循环视频。完成后可在系统设置里选择 Lumen。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        if lock { alert.accessoryView = field; alert.window.initialFirstResponder = field }
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: lock ? "启用" : "生成并安装")
        alert.beginSheetModal(for: panel) { response in
            guard response == .alertSecondButtonReturn, !lock || field.stringValue == "我同意" else { return }
            output.export([item], to: .saver(lock: lock), flow: flow, display: display)
        }
    }
}
