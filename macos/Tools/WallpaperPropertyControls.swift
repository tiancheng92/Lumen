import SwiftUI
import UniformTypeIdentifiers

struct WallpaperPropertyControls: View {
    let flow: Wallpapers
    let display: WallpaperDisplay
    let item: String
    let panel: NSWindow
    @State private var expanded = true

    private var saved: [String: WallpaperValue] {
        flow.plan(display).overrides(for: item, fields: display.fields)
    }

    var body: some View {
        let overrides = saved
        let values = Dictionary(uniqueKeysWithValues: display.fields.map { ($0.id, overrides[$0.id] ?? $0.initial) })
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    expanded.toggle()
                } label: {
                    Label("作品设置", systemImage: expanded ? "chevron.down" : "chevron.right")
                        .font(.headline)
                }
                Spacer()
                Button("恢复默认") { flow.changeProperties(display, item: item, values: [:]) }
                    .buttonStyle(LumenButton(.secondary)).disabled(overrides.isEmpty)
            }
            if expanded {
                ForEach(display.fields) { field in
                    if field.visible(in: values) { control(field, value: values[field.id] ?? field.initial) }
                }
            }
        }
    }

    private func update(_ field: WallpaperProperty, _ value: WallpaperValue) {
        guard field.accepts(value) else { return }
        var changes = saved
        changes[field.id] = value
        flow.changeProperties(display, item: item, values: changes,
                              continuous: field.kind == .slider || field.kind == .color || field.kind == .textinput)
    }

    private func choose(_ field: WallpaperProperty) {
        let picker = NSOpenPanel()
        picker.message = field.kind == .usershortcut ? "此场景的脚本可请求打开所选应用或文档。" : field.title
        picker.canChooseDirectories = field.kind == .directory
        picker.canChooseFiles = !picker.canChooseDirectories
        if field.kind == .scenetexture { picker.allowedContentTypes = [.image] }
        if field.kind == .file { picker.allowedContentTypes = [.image, .audio, .movie] }
        if field.kind == .usershortcut { picker.allowedContentTypes = [.applicationBundle, .image, .movie, .audio, .pdf, .plainText] }
        picker.beginSheetModal(for: panel) { result in
            guard result == .OK, let url = picker.url, display.playing == item else { return }
            update(field, .string(url.resolvingSymlinksInPath().path))
        }
    }

    @ViewBuilder private func control(_ field: WallpaperProperty, value: WallpaperValue) -> some View {
        let label = Text(verbatim: field.title)
        switch (field.kind, value) {
        case (.group, _), (.text, _):
            label.font(.caption.weight(.semibold)).foregroundStyle(LumenStyle.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 3)
        case (.bool, .bool(let enabled)):
            Toggle(isOn: Binding(get: { enabled }, set: { update(field, .bool($0)) })) { label }
        case (.slider, .number(let number)):
            VStack(spacing: 3) {
                HStack {
                    label
                    Spacer()
                    Text(number, format: .number.precision(.fractionLength(0...6)))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
                Slider(value: Binding(get: { number }, set: { update(field, .number($0)) }),
                       in: field.bounds, step: field.step) { label }
                    .labelsHidden().accessibilityLabel(label)
            }
        case (.combo, _):
            Picker(selection: Binding(get: { value }, set: { update(field, $0) })) {
                ForEach(field.options, id: \.value) { option in Text(verbatim: option.title).tag(option.value) }
            } label: { label }
        case (.textinput, .string(let text)):
            VStack(alignment: .leading) {
                label
                TextField("", text: Binding(get: { text }, set: { update(field, .string($0)) }))
                    .textFieldStyle(.roundedBorder).accessibilityLabel(label)
            }
        case (_, .string(let path)) where field.isPath:
            VStack(alignment: .leading, spacing: 5) {
                label
                HStack {
                    Button { choose(field) } label: {
                        Label(path.isEmpty ? (field.kind == .directory ? "选择目录…" : "选择文件…") :
                                URL(fileURLWithPath: path).lastPathComponent, systemImage: "folder")
                            .lineLimit(1).truncationMode(.middle)
                    }.buttonStyle(LumenButton(.secondary)).help(path)
                    if value != field.initial {
                        Button { update(field, field.initial) } label: { Image(systemName: "xmark.circle") }
                            .accessibilityLabel("清除选择")
                    }
                }
            }
        case (.color, .string(let text)):
            if let rgb = WallpaperProperty.rgb(text) {
                ColorPicker(selection: Binding(get: {
                    Color(.sRGB, red: rgb[0], green: rgb[1], blue: rgb[2])
                }, set: { color in
                    guard let c = NSColor(color).usingColorSpace(.sRGB) else { return }
                    let parts = [c.redComponent, c.greenComponent, c.blueComponent]
                    update(field, .string(parts.map { String(Double(min(1, max(0, $0)))) }.joined(separator: " ")))
                }), supportsOpacity: false) { label }
            }
        default: EmptyView()
        }
    }
}
