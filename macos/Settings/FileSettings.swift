import SwiftUI

struct FileSettings: View {
    let launcher: Launcher
    unowned let window: SettingsWindow
    @Binding var error: String?
    @State private var diskAccess = FullDiskAccess.unknown

    var body: some View {
        folderList(excluding: false)
        folderList(excluding: true)
        diskAccessSettings
    }

    private var diskAccessSettings: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                settingsCaption("完全磁盘访问权限", "用于搜索受保护的文件和检查应用卸载残留")
                Spacer()
                Label(diskAccess.rawValue, systemImage: diskAccess == .available ? "checkmark.circle.fill" : "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(diskAccess == .available ? Color.green : .orange)
                    .help("根据受保护文件的访问结果判断，以系统设置为准。更改后可能需要重启 Lumen。")
                Button("打开系统设置…") {
                    error = nil
                    Task {
                        do { try await FullDiskAccess.openSettings() }
                        catch { self.error = "请在「系统设置 → 隐私与安全 → 完全磁盘访问权限」中管理 Lumen。" }
                    }
                }
                .help("如停在「隐私与安全」，请选择「完全磁盘访问权限」。")
                .accessibilityHint("打开完全磁盘访问权限页面")
            }
            .frame(minHeight: 62)
            .onAppear { diskAccess = FullDiskAccess.check() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)) { _ in
                diskAccess = FullDiskAccess.check()
            }
        }
        .padding(.horizontal, 16).lumenCard()
    }

    private func folderList(excluding: Bool) -> some View {
        let title = excluding ? "排除目录" : "索引范围"
        let paths = excluding ? launcher.folders.excluded : launcher.folders.roots
        return VStack(spacing: 0) {
            HStack {
                settingsCaption(title, excluding ? "排除优先于索引范围。不会删除文件夹或其中的内容。" : "搜索所选文件夹及其子目录。移除所有文件夹可停用文件索引。")
                Spacer()
                Button { chooseFolders(excluding: excluding) } label: {
                    Image(systemName: "plus").font(.system(size: 14, weight: .medium))
                        .frame(width: 27, height: 27)
                }.buttonStyle(LumenButton(.icon)).accessibilityLabel("添加" + title).help("添加" + title)
            }.frame(height: 66)
            if paths.isEmpty && !excluding {
                Divider()
                Text("尚未添加文件夹，应用搜索仍可使用")
                    .font(.system(size: 13)).foregroundStyle(LumenStyle.secondary)
                    .frame(maxWidth: .infinity, minHeight: 45, alignment: .leading)
            }
            ForEach(paths, id: \.self) { path in
                Divider()
                HStack(spacing: 9) {
                    Image(systemName: excluding ? "folder.badge.minus" : "folder")
                        .foregroundStyle(excluding ? Color.orange : LumenStyle.secondary)
                    Text(path).lineLimit(1).truncationMode(.middle).help(path)
                    Spacer()
                    Button { save(paths.filter { $0 != path }, excluding: excluding) } label: {
                        Image(systemName: "minus.circle").frame(width: 27, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(LumenStyle.secondary)
                    .accessibilityLabel("从\(title)移除 \(path)").help("从\(title)移除")
                }.frame(height: 42)
            }
            if excluding {
                Divider()
                ExclusionPatterns(launcher: launcher)
            }
        }.padding(.horizontal, 16).lumenCard()
    }

    private func chooseFolders(excluding: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = excluding ? "排除" : "添加"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK else { return }
            var paths = excluding ? launcher.folders.excluded : launcher.folders.roots
            for url in panel.urls {
                let path = url.resolvingSymlinksInPath().path
                if !paths.contains(path) { paths.append(path) }
            }
            save(paths, excluding: excluding)
        }
    }

    private func save(_ paths: [String], excluding: Bool) {
        var next = launcher.folders
        if excluding { next.excluded = paths } else { next.roots = paths }
        do { try launcher.apply(next); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

struct IndexControls: View {
    let launcher: Launcher
    let rebuild: () -> Void

    var body: some View {
        let status = launcher.status
        let warning = !status.scanning && status.errors > 0
        HStack(spacing: 6) {
            Circle().fill(launcher.folders.roots.isEmpty ? LumenStyle.secondary : warning ? Color.orange : LumenStyle.mint)
                .frame(width: 7, height: 7)
            if launcher.folders.roots.isEmpty {
                Text("未设置索引范围")
            } else if warning {
                Text("已索引 \(status.count.formatted()) 项 · \(status.errors) 个错误")
            } else {
                Text("\(status.scanning ? "正在索引" : "已索引") \(status.count.formatted()) 项")
            }
        }
        .font(.system(size: 12)).monospacedDigit().foregroundStyle(LumenStyle.secondary)
        .task(id: launcher.folders.roots.isEmpty) { await launcher.observeIndex() }

        Button("重建索引", systemImage: "arrow.clockwise", action: rebuild)
            .buttonStyle(LumenButton(.secondary)).controlSize(.small)
            .disabled(!launcher.canRebuildIndex)
            .help("跳过缓存，按当前索引范围和排除规则重新扫描")
    }
}

private struct ExclusionPatterns: View {
    let launcher: Launcher
    @State private var editing = false
    @State private var draft = ""
    @State private var failure: String?

    var body: some View {
        let patterns = launcher.folders.patterns
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("排除规则 · \(patterns.count)").fontWeight(.medium)
                Spacer()
                if editing {
                    Button("取消") { editing = false }
                    Button("保存规则", action: save).buttonStyle(LumenButton(.primary))
                } else {
                    Button(patterns.isEmpty ? "添加规则" : "编辑规则") {
                        draft = patterns.joined(separator: "\n")
                        failure = nil
                        editing = true
                    }
                }
            }
            DisclosureGroup("内置排除项与例外") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: "默认跳过隐藏项、符号链接、.app、.photoslibrary、~/Library 和 go/pkg/mod。")
                    Text(verbatim: "按名称跳过 node_modules、target、__pycache__、DerivedData、build、dist 和 Caches。")
                    Text("要搜索某个 build 目录，请将它单独加入「索引范围」。其他同名目录仍会跳过。")
                    Text(verbatim: ".git、手动排除的目录和规则仍然生效。同时遵循 .gitignore、.ignore、.git/info/exclude 和 Git 全局排除规则。")
                }
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(LumenStyle.secondary)
                .textSelection(.enabled).padding(.top, 5)
            }
            if editing {
                Text(verbatim: "每行一条，也可用逗号分隔。保存后对所有索引范围生效，例如 *.tmp, **/cache/**。")
                    .foregroundStyle(LumenStyle.secondary)
                TextEditor(text: $draft)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(height: 156).padding(6)
                    .scrollContentBackground(.hidden)
                    .background(.black.opacity(0.2), in: LumenStyle.control)
                    .accessibilityLabel("文件排除规则")
                if let failure { Text(failure).foregroundStyle(.orange) }
            } else {
                ForEach(patterns, id: \.self) { pattern in
                    Divider()
                    Text(pattern).textSelection(.enabled)
                }
            }
        }
        .font(.system(size: 13))
        .padding(.vertical, 12)
    }

    private func save() {
        var next = launcher.folders
        next.patterns = IndexFolders.parsePatterns(draft)
        do { try launcher.apply(next); editing = false }
        catch { failure = error.localizedDescription }
    }
}
