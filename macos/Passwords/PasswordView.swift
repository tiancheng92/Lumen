import SwiftUI

struct PasswordView: View {
    @Bindable var flow: PasswordFlow
    unowned let panel: SearchPanel
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let fields = flow.fields
        let rows = fields == nil ? flow.rows : []
        let count = fields?.count ?? rows.count
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                LumenBackButton(action: flow.back)
                if fields != nil {
                    Text("选择要复制的字段").font(.system(size: 17, weight: .semibold))
                    Spacer()
                } else {
                    TextField("搜索 1Password 条目", text: $flow.query)
                        .font(.system(size: 19)).textFieldStyle(.plain).focused($focused)
                        .disabled(flow.actions.isPresented)
                    icon("arrow.clockwise", "刷新", "⌘R", { flow.refresh() }).disabled(flow.busy)
                }
            }.lumenPageHeader()
            Divider()
            Group {
                if let fields {
                    if fields.isEmpty { empty }
                    else { list(rows: [], fields: fields) }
                } else {
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            category(count)
                            Divider().opacity(0.5)
                            list(rows: rows, fields: nil)
                        }.frame(width: 288).background(Color.primary.opacity(0.02))
                        Divider()
                        if rows.indices.contains(flow.index) { detail(rows[flow.index]) }
                        else { empty }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(PageMotion(depth: fields == nil ? 1 : 2, panel: panel))
            if count > 0 { footer(rows.indices.contains(flow.index) ? rows[flow.index] : nil).lumenFooter() }
        }
        .font(.system(size: 13)).buttonStyle(.plain)
        .actionMenu(flow.actions)
        .onChange(of: flow.actions.isPresented || fields != nil, initial: true) { _, covered in
            focused = !covered
        }
    }

    private func category(_ count: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "square.grid.2x2.fill").foregroundStyle(LumenStyle.accent)
            Picker("类别", selection: $flow.loginFilter) {
                Text("所有类别").tag(nil as Bool?)
                Text("登录").tag(true as Bool?)
                Text("密码").tag(false as Bool?)
            }.labelsHidden().pickerStyle(.menu).menuStyle(.borderlessButton).frame(width: 92)
                .accessibilityLabel("类别").disabled(flow.busy)
            Spacer()
            Text("\(count) 项").font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
        }.padding(.horizontal, 17).frame(height: 42)
    }

    private func list(rows: [PasswordItem], fields: [String]?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(0..<(fields?.count ?? rows.count), id: \.self) { index in
                        row(fields == nil ? rows[index] : nil, field: fields?[index], at: index).id(index)
                    }
                }.padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 8)
            }.onChange(of: flow.index, initial: true) { _, index in proxy.scrollTo(index) }
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            if flow.busy {
                ProgressView().controlSize(.small)
                HStack(spacing: 8) {
                    Text(flow.message)
                    Text(flow.loadStarted, style: .timer).monospacedDigit().fixedSize()
                }
                Text("若出现授权提示，请在 1Password 中确认。")
                    .foregroundStyle(LumenStyle.secondary)
                Button("取消读取", action: flow.cancelLoading).buttonStyle(LumenButton(.secondary))
            } else if flow.fields == nil && flow.error == nil && (!flow.query.isEmpty || flow.loginFilter != nil) {
                LumenEmptyState(symbol: "magnifyingglass", title: "没有匹配的条目", subtitle: "试试搜索站点名、用户名或保险库")
            } else {
                LumenEmptyState(
                    symbol: flow.error == nil ? "lock.shield" : "exclamationmark.circle",
                    tint: flow.error == nil ? LumenStyle.accent : LumenStyle.amber,
                    title: flow.error ?? (flow.fields == nil ? "没有可用的登录或密码条目" : "没有可复制的字段")
                ) {
                    HStack(spacing: 10) {
                        if flow.fields == nil {
                            Button(flow.error == nil ? "刷新" : "重试") { flow.refresh(useCache: flow.error != nil) }.buttonStyle(LumenButton(.primary))
                        }
                        Button("打开 1Password", action: flow.openApp).buttonStyle(LumenButton(.secondary))
                    }.padding(.top, 4)
                }
            }
        }.padding(.horizontal, 28).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func badge(_ item: PasswordItem, size: CGFloat) -> some View {
        // Local initials keep vault domains out of network requests.
        let palette: [Color] = [LumenStyle.sky, LumenStyle.mint, Color(red: 0.71, green: 0.63, blue: 1),
                                LumenStyle.amber, LumenStyle.coral, .teal, LumenStyle.accent]
        let name = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let seed = name.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
        let color = palette[seed]
        let shape = RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
        return ZStack {
            shape.fill(color.opacity(scheme == .dark ? 0.22 : 0.16))
                .overlay(shape.strokeBorder(color.opacity(scheme == .dark ? 0.42 : 0.30), lineWidth: 0.8))
            if item.login && !name.isEmpty {
                Text(verbatim: String(name.prefix(2))).font(.system(size: size * 0.40, weight: .bold, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.8)
            } else {
                Image(systemName: "key.fill").font(.system(size: size * 0.42, weight: .medium))
            }
        }
        .frame(width: size, height: size)
        .foregroundStyle(scheme == .dark ? color : color.opacity(0.95))
        .accessibilityHidden(true)
    }

    private func row(_ item: PasswordItem?, field: String?, at index: Int) -> some View {
        let selected = flow.index == index
        return HStack(spacing: 10) {
            Button { flow.index = index } label: {
                HStack(spacing: 11) {
                    if let item { badge(item, size: 32) }
                    else { Image(systemName: "text.alignleft").foregroundStyle(LumenStyle.accent) }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: field ?? item?.title ?? "").font(.system(size: 14.5, weight: .medium))
                        if let item {
                            Text(verbatim: [item.username, item.host].compactMap { $0 }.first { !$0.isEmpty } ?? item.vaultName)
                                .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: .infinity).contentShape(Rectangle())
            }.accessibilityAddTraits(selected ? .isSelected : [])
            if item == nil { icon("doc.on.doc", "复制字段", "", { flow.copyField(index) }) }
        }
        .lineLimit(1).truncationMode(.middle).padding(.horizontal, 10).frame(height: item == nil ? 42 : 54)
        .lumenRow(selected: selected, accentBar: true)
        .disabled(flow.busy)
        .overlay {
            if item != nil && !flow.busy {
                SecondaryClick { flow.index = index; flow.showActions() }
            }
        }
    }

    private func detail(_ item: PasswordItem) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "key.fill").foregroundStyle(LumenStyle.accent)
                Text(verbatim: item.vaultName).lineLimit(1)
                Spacer()
                icon("arrow.up.forward.square", "在 1Password 中查看", "", flow.openApp)
                icon("ellipsis", "操作", "⌘K", flow.showActions)
            }.foregroundStyle(LumenStyle.secondary).frame(height: 42)
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    HStack(spacing: 14) {
                        badge(item, size: 48)
                        Text(verbatim: item.title).font(.system(size: 20, weight: .semibold))
                            .lineLimit(2).truncationMode(.middle).textSelection(.disabled)
                    }.padding(.vertical, 3)
                    credentials(item)
                    if let host = item.host {
                        field("网站", host, copy: flow.copyWebsite, action: item.canFill ? { flow.performPrimary() } : nil)
                    }
                    HStack {
                        Button(action: flow.showFields) {
                            Label("其他字段", systemImage: "list.bullet.rectangle")
                        }.foregroundStyle(LumenStyle.accent)
                        Spacer()
                        if let updated = item.updated {
                            Text("最后编辑 \(updated.formatted(date: .numeric, time: .shortened))")
                                .font(.system(size: 11)).foregroundStyle(LumenStyle.secondary)
                        }
                    }.padding(.horizontal, 4)
                }.padding(.bottom, 12)
            }.id(item.id)
        }.padding(.horizontal, 20).disabled(flow.busy)
    }

    private func credentials(_ item: PasswordItem) -> some View {
        let code = flow.revealedOTP
        return VStack(spacing: 0) {
            if item.login {
                field("用户名", item.username.flatMap { $0.isEmpty ? nil : $0 } ?? "点击复制", copy: flow.copyUsername)
                Divider()
            }
            field("密码", "••••••••••", copy: flow.copyPassword)
            if item.login {
                Divider()
                field("一次性密码", code ?? "点击查看", copy: flow.copyOTP, action: code == nil ? { flow.revealOTP() } : nil)
            }
        }
        .background(LumenStyle.control.fill(Color.primary.opacity(0.025)))
        .overlay(LumenStyle.control.strokeBorder(Color.primary.opacity(0.15)).allowsHitTesting(false))
    }

    private func field(_ name: String, _ value: String, copy: @escaping () -> Void, action: (() -> Void)? = nil) -> some View {
        HStack(spacing: 8) {
            Button(action: action ?? copy) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(scheme == .dark ? Color(red: 0.75, green: 0.7, blue: 1) : .indigo)
                    Text(verbatim: value).font(.system(size: 14.5)).monospacedDigit().lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(name == "网站" ? LumenStyle.accent : LumenStyle.ink)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.help(action == nil ? "复制" + name : name == "网站" ? "打开并填充" : "显示 10 秒")
            icon("doc.on.doc", "复制" + name, "", copy)
        }.padding(.horizontal, 14).frame(height: 49)
    }

    private func icon(_ image: String, _ title: String, _ keys: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: image).font(.system(size: 15)) }
            .buttonStyle(LumenButton(.icon)).accessibilityLabel(title)
            .help(keys.isEmpty ? title : title + "  " + keys)
    }

    private func footer(_ item: PasswordItem?) -> some View {
        let fields = flow.fields
        let fill = item?.canFill == true
        return HStack(spacing: 10) {
            if flow.busy { ProgressView().controlSize(.small) }
            if let error = flow.error {
                Text(verbatim: error).foregroundStyle(LumenStyle.coral).help(error).lineLimit(1)
            } else if !flow.message.isEmpty {
                Text(verbatim: flow.message).foregroundStyle(LumenStyle.secondary).help(flow.message).lineLimit(1)
            } else if fields == nil {
                HStack(spacing: 4) {
                    Text("⌥").lumenKey()
                    Text("⌘").lumenKey()
                    Text("C").lumenKey()
                    Text("复制密码").foregroundStyle(LumenStyle.secondary)
                }
            } else {
                Text("仅显示字段名称").foregroundStyle(LumenStyle.secondary)
            }
            Spacer(minLength: 4)
            if item != nil || fields?.indices.contains(flow.index) == true {
                Button(action: flow.performPrimary) {
                    HStack {
                        Image(systemName: fill ? "arrow.up.forward" : "doc.on.doc")
                        Text(fill ? "打开并填充" : fields == nil ? "复制密码" : "复制字段")
                        Text("↵").lumenKey()
                    }
                }.buttonStyle(LumenButton(.primary)).fixedSize()
                if fields == nil {
                    Button(action: flow.showActions) {
                        HStack(spacing: 4) { Text("操作"); Text("⌘").lumenKey(); Text("K").lumenKey() }
                    }.buttonStyle(LumenButton(.secondary)).fixedSize()
                }
            }
        }.disabled(flow.busy)
    }
}

extension PasswordView: PanelPage {
    var pageTitle: String { "1Password" }
    var canRemember: Bool { false }
    var actionsVisible: Bool { flow.actions.isPresented }

    func show(restoring: NSView?, opening: Bool) {
        panel.displayTool(self, restoring: nil)
        flow.refresh(useCache: true)
    }

    func leave() -> Bool {
        flow.close()
        return true
    }

    func lostFocus() {
        if flow.busy { flow.checkAuthorizationFocus() }
        else { panel.dismiss() }
    }

    func handle(_ event: NSEvent, equivalent: Bool) -> Bool { flow.handle(event) }
}
