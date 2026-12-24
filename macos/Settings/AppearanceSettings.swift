import SwiftUI

extension SettingsView {
    var appearanceSettings: some View {
        let current = launcher.appearance
        return VStack(alignment: .leading, spacing: 14) {
            AppearancePreview(appearance: current)
            VStack(spacing: 0) {
                HStack {
                    Text("背景颜色")
                    Spacer()
                    ColorPicker("背景颜色", selection: Binding(get: { launcher.appearance.color }, set: { color in
                        var next = launcher.appearance
                        next.color = color
                        update { try launcher.setAppearance(next) }
                    }), supportsOpacity: false)
                    .labelsHidden().accessibilityLabel("背景颜色")
                }.frame(height: 54)
                Divider()
                HStack(spacing: 10) {
                    Text("透明度")
                    Spacer()
                    Slider(value: Binding(get: { Double(launcher.appearance.transparency) }, set: { value in
                        var next = launcher.appearance
                        next.transparency = Int(value.rounded())
                        update { try launcher.setAppearance(next) }
                    }), in: 0...100)
                    .frame(width: 235).accessibilityLabel("透明度")
                    .accessibilityValue(Text("\(current.transparency)%"))
                    Text("\(current.transparency)%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }.frame(height: 54)
            }
            .font(.system(size: 14, weight: .medium))
            .padding(.horizontal, 16)
            .lumenCard()
            HStack(alignment: .top, spacing: 16) {
                Text("背景颜色和透明度适用于搜索和剪贴板窗口。\n透明度为 100% 时，只保留系统毛玻璃效果。")
                    .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("恢复默认") { update { try launcher.setAppearance(.standard) } }
                    .disabled(current == .standard)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct AppearancePreview: View {
    let appearance: PanelAppearance

    var body: some View {
        ZStack {
            LinearGradient(colors: [LumenStyle.primary,
                                    Color(red: 0.21, green: 0.36, blue: 0.63),
                                    Color(red: 0.35, green: 0.52, blue: 0.78)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [LumenStyle.accent.opacity(0.55), .clear], center: UnitPoint(x: 0.22, y: 1),
                           startRadius: 0, endRadius: 220)
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(nsImage: LumenMark.template(size: 16)).renderingMode(.template)
                        .foregroundStyle(LumenStyle.spectrum)
                    Text("搜索应用、命令、文件或文件夹")
                    Spacer()
                }
                .font(.system(size: 13)).foregroundStyle(Color.primary.opacity(0.65))
                .padding(.horizontal, 14).frame(height: 36)
                .background(LumenStyle.headerLight)
                Divider()
                VStack(spacing: 2) {
                    HStack(spacing: 8) {
                        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 19, height: 19)
                        Text("Lumen")
                        Spacer()
                        Text("应用").foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8).frame(height: 29)
                    .background(LumenStyle.rowSelection, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(alignment: .leading) { Capsule().fill(LumenStyle.spectrum).frame(width: 2, height: 16) }
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill").foregroundStyle(LumenStyle.accent).frame(width: 19)
                        Text("文稿")
                        Spacer()
                        Text("文件夹").foregroundStyle(.secondary)
                    }.padding(.horizontal, 8).frame(height: 29)
                }.font(.system(size: 12)).padding(6)
            }
            .frame(width: 330)
            .foregroundStyle(Color.primary)
            .background { Color(white: 0.18).opacity(0.6).overlay(appearance.overlay) }
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .shadow(color: .black.opacity(0.28), radius: 12, y: 6)
            .environment(\.colorScheme, appearance.scheme)
        }
        .frame(height: 166)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
    }
}
