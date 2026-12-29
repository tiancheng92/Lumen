import SwiftUI

struct WallpaperRenderControls: View {
    let flow: Wallpapers
    let display: WallpaperDisplay
    let item: WallpaperItem
    let panel: NSWindow
    private var options: WallpaperRenderOptions { flow.plan(display).options(item.id, item.kind) }

    private var defaults: WallpaperRenderOptions {
        var value = WallpaperRenderOptions.defaults(item.kind)
        value.media = options.media
        return value
    }

    private func binding<T>(_ key: WritableKeyPath<WallpaperRenderOptions, T>, continuous: Bool = false) -> Binding<T> {
        Binding(get: { options[keyPath: key] }, set: { value in
            flow.edit(display, continuous: continuous) { plan in
                plan.rendering[item.id, default: .defaults(item.kind)][keyPath: key] = value
            }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("渲染设置").font(.headline)
                Spacer()
                Button("恢复默认") { flow.edit(display) { $0.rendering[item.id] = defaults } }
                    .buttonStyle(LumenButton(.secondary)).disabled(options == defaults)
            }
            if item.kind != .video {
                Picker("帧率上限", selection: binding(\.fps)) {
                    ForEach([15, 24, 30, 45, 60, 90, 120], id: \.self) { Text("\($0) FPS").tag($0) }
                }
                Toggle("分级降帧", isOn: binding(\.adaptive)).disabled(!flow.plan(display).smartPause)
                    .help("开启智能暂停后，遮挡达到 50% 和 75% 时分别限制为 20 和 10 FPS。")
            }
            slider("播放速度", \.speed, 0.25...2)
            slider("播放器音量", \.volume, 0...1)
                .disabled(item.kind == .scene && !flow.plan(display).audibleScenes.contains(item.id))
            if item.kind == .scene {
                Picker(flow.settings.sharesDisplays ? "本屏渲染分辨率" : "渲染分辨率", selection: binding(\.scale)) {
                    ForEach([0.5, 0.67, 0.75, 0.85, 1], id: \.self) { Text($0, format: .percent).tag($0) }
                }
                Toggle("MetalFX 超分辨率", isOn: binding(\.metalFX))
                    .disabled(options.scale == 1).help("降低渲染分辨率后启用。")
                Picker("MSAA 抗锯齿", selection: binding(\.msaa)) {
                    Text("关闭").tag(1)
                    ForEach([2, 4, 8], id: \.self) { Text("\($0)×").tag($0) }
                }
            }
            if item.kind == .video { Toggle("HDR 高动态范围", isOn: binding(\.hdr)) }
            if item.kind != .web {
                Toggle("预载到内存", isOn: binding(\.preload))
                    .help("切换时重新加载作品。视频大小上限为物理内存的八分之一。")
                Divider()
                Picker("画面填充", selection: binding(\.fill)) {
                    Text("等比铺满").tag("cover")
                    Text("完整显示").tag("contain")
                    Text("拉伸").tag("stretch")
                }
                slider("水平位置", \.offsetX, -1...1)
                slider("垂直位置", \.offsetY, -1...1)
            }
            Divider()
            slider("亮度", \.brightness)
            slider("对比度", \.contrast)
            slider("饱和度", \.saturation)
            if item.kind == .web {
                Divider()
                HStack {
                    Text("资源覆盖目录").font(.headline)
                    Spacer()
                    Button("添加…", action: chooseOverlay).buttonStyle(LumenButton(.secondary))
                        .disabled(options.overlays.count >= 8)
                }
                Text("靠前的目录优先。仅添加可信目录，作品可以读取其中的网页脚本和媒体。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(options.overlays, id: \.self) { path in
                    HStack {
                        Text(URL(fileURLWithPath: path).lastPathComponent).lineLimit(1).help(path)
                        Spacer()
                        Button { binding(\.overlays).wrappedValue = options.overlays.filter { $0 != path } }
                            label: { Image(systemName: "minus.circle") }.accessibilityLabel("移除目录")
                    }
                }
            }
        }
    }

    private func slider(_ label: String, _ key: WritableKeyPath<WallpaperRenderOptions, Double>,
                        _ range: ClosedRange<Double> = 0...2) -> some View {
        HStack(spacing: 8) {
            Text(label).frame(width: 65, alignment: .leading)
            Slider(value: binding(key, continuous: true), in: range, step: 0.05).accessibilityLabel(label)
            Text(options[keyPath: key], format: .percent.precision(.fractionLength(0)))
                .monospacedDigit().foregroundStyle(.secondary).frame(width: 43, alignment: .trailing)
        }
    }

    private func chooseOverlay() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.message = "该网页将优先读取所选目录中的脚本和媒体。请选择仅包含壁纸资源的可信目录。"
        picker.beginSheetModal(for: panel) { result in
            guard result == .OK, let path = picker.url?.resolvingSymlinksInPath().path, path != "/",
                  display.playing == item.id else { return }
            binding(\.overlays).wrappedValue = [path] + options.overlays.filter { $0 != path }
        }
    }
}

struct WallpaperPresetControls: View {
    let flow: Wallpapers
    let display: WallpaperDisplay
    let item: WallpaperItem
    let panel: NSWindow

    var body: some View {
        let plan = flow.plan(display)
        let presets = plan.presets[item.id] ?? [:]
        HStack {
            Menu("参数预设") {
                ForEach(presets.keys.sorted(), id: \.self) { name in
                    if let preset = presets[name] {
                        Button(name) {
                            flow.edit(display) {
                                $0.properties[item.id] = preset.properties
                                var options = preset.options
                                options.media = $0.options(item.id, item.kind).media
                                $0.rendering[item.id] = options
                            }
                        }
                    }
                }
                if !presets.isEmpty {
                    Divider()
                    Menu("删除预设") {
                        ForEach(presets.keys.sorted(), id: \.self) { name in
                            Button(name) { flow.edit(display) { $0.presets[item.id]?[name] = nil } }
                        }
                    }
                }
            }.disabled(presets.isEmpty)
            Button("存为预设…") {
                let alert = NSAlert()
                alert.messageText = "保存参数预设"
                alert.informativeText = "保存当前画质、音量和作品参数。不会改变声音、频谱和媒体授权。"
                let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
                field.placeholderString = "预设名称"
                alert.accessoryView = field
                alert.window.initialFirstResponder = field
                alert.addButton(withTitle: "保存")
                alert.addButton(withTitle: "取消")
                alert.beginSheetModal(for: panel) { response in
                    guard response == .alertFirstButtonReturn, display.playing == item.id else { return }
                    let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, name.count <= 50, presets[name] == nil else {
                        flow.message = "请输入 1 至 50 字的名称，不能与现有预设重名。"
                        return
                    }
                    flow.edit(display) { state in
                        let options = state.options(item.id, item.kind)
                        let values = state.overrides(for: item.id, fields: display.fields)
                        state.presets[item.id, default: [:]][name] = WallpaperPreset(properties: values, options: options)
                    }
                }
            }.buttonStyle(LumenButton(.secondary))
        }
    }
}
