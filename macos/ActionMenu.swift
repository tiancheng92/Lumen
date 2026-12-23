import SwiftUI
import Carbon.HIToolbox

@MainActor @Observable
final class ActionMenu {
    static let finderIcon = NSImage(systemSymbolName: "finder", accessibilityDescription: nil) == nil ? "folder" : "finder"

    struct Item {
        let title: String
        let icon: String
        var keys = ""
        var startsGroup = false
        var destructive = false
        let run: () -> Void
    }

    private(set) var title = ""
    private var items: [Item] = []
    var query = "" { didSet { index = 0 } }
    var index = 0
    var isPresented: Bool { !items.isEmpty }

    var results: [Item] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? items : items.filter { $0.title.localizedCaseInsensitiveContains(term) }
    }

    func present(_ title: String, items: [Item]) {
        self.title = title
        self.items = items
        query = ""
    }

    func dismiss() {
        title = ""
        items = []
        query = ""
    }

    func choose(_ item: Item) {
        dismiss()
        item.run()
    }

    static func shortcut(_ event: NSEvent) -> String? {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return switch (flags, Int(event.keyCode)) {
        case (.command, kVK_Return), (.command, kVK_ANSI_KeypadEnter): "⌘↵"
        case ([.control, .command], kVK_ANSI_C): "⌃⌘C"
        case ([.control, .command], kVK_ANSI_V): "⌃⌘V"
        case (.command, kVK_ANSI_I): "⌘I"
        case (.command, kVK_ANSI_R): "⌘R"
        case ([.command, .option], kVK_ANSI_I): "⌥⌘I"
        case ([.command, .shift], kVK_ANSI_F): "⇧⌘F"
        case ([.control, .shift], kVK_ANSI_Q): "⌃⇧Q"
        case ([.control, .option, .shift], kVK_ANSI_Q): "⌃⌥⇧Q"
        case ([.command, .option], kVK_ANSI_C): "⌥⌘C"
        case ([.command, .shift], kVK_ANSI_O): "⇧⌘O"
        default: nil
        }
    }

    func handle(_ event: NSEvent) -> Bool {
        guard isPresented else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = Int(event.keyCode)
        if flags == .command, key == kVK_ANSI_K {
            if !event.isARepeat { dismiss() }
            return true
        }
        if let shortcut = Self.shortcut(event), let item = items.first(where: { $0.keys == shortcut }) {
            if !event.isARepeat { choose(item) }
            return true
        }
        if key == kVK_Return || key == kVK_ANSI_KeypadEnter {
            let rows = results
            if flags.isEmpty, !event.isARepeat, rows.indices.contains(index) { choose(rows[index]) }
            return true
        }
        if key == kVK_Tab { return true }
        guard flags.isEmpty else { return false }
        switch key {
        case kVK_Escape:
            guard !event.isARepeat else { return true }
            if query.isEmpty { dismiss() } else { query = "" }
        case kVK_UpArrow, kVK_DownArrow:
            let count = results.count
            if count > 0 { index = (index + count + (key == kVK_UpArrow ? -1 : 1)) % count }
        default: return false
        }
        return true
    }
}

private struct ActionList: View {
    @Bindable var menu: ActionMenu
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let rows = menu.results
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(spacing: 0) {
            Text(verbatim: menu.title)
                .font(.system(size: 12, weight: .medium)).foregroundStyle(LumenStyle.secondary)
                .truncationMode(.middle).padding(.horizontal, 16).padding(.top, 4)
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 32)
            if rows.isEmpty {
                Text("没有匹配的操作").foregroundStyle(LumenStyle.secondary).frame(height: 36)
            }
            ForEach(Array(rows.enumerated()), id: \.element.title) { index, item in
                if index > 0 && (item.startsGroup || (item.destructive && !rows[index - 1].destructive)) { divider.padding(.vertical, 8) }
                Button { menu.choose(item) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.icon).frame(width: 17).accessibilityHidden(true)
                        Text(item.title)
                        Spacer()
                        HStack(spacing: 3) {
                            ForEach(Array(item.keys), id: \.self) { key in Text(String(key)).lumenKey() }
                        }
                    }
                    .foregroundStyle(item.destructive ? (scheme == .dark ? Color(red: 1, green: 0.42, blue: 0.43) : .red) : LumenStyle.ink)
                    .padding(.horizontal, 8).frame(height: 36).contentShape(Rectangle())
                    .background(menu.index == index ? LumenStyle.selection : .clear,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain).focusable(false).padding(.horizontal, 8)
                .accessibilityAddTraits(menu.index == index ? .isSelected : [])
                .onHover { if $0 { menu.index = index } }
            }
            divider.padding(.top, 8)
            TextField("搜索操作…", text: $menu.query)
                .textFieldStyle(.plain).focused($focused)
                .padding(.horizontal, 16).frame(height: 40)
        }
        .font(.system(size: 14)).lineLimit(1).frame(width: 350)
        .background((scheme == .dark ? LumenStyle.surface : .white).opacity(0.86), in: shape)
        .background(.regularMaterial, in: shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.7))
        .shadow(color: .black.opacity(scheme == .dark ? 0.36 : 0.18), radius: 16, y: 5)
        .task { await Task.yield(); focused = true }
    }

    private var divider: some View { Color.primary.opacity(0.12).frame(height: 0.5) }
}

extension View {
    func actionMenu(_ menu: ActionMenu) -> some View {
        allowsHitTesting(!menu.isPresented)
            .accessibilityHidden(menu.isPresented)
            .overlay {
                if menu.isPresented {
                    ZStack(alignment: .bottomTrailing) {
                        Color.clear.contentShape(Rectangle()).onTapGesture { menu.dismiss() }
                        ActionList(menu: menu).padding(8)
                            .modifier(PageMotion(depth: 1, initial: true))
                    }
                }
            }
    }
}

// Leave ordinary clicks and scrolling to the underlying SwiftUI row.
struct SecondaryClick: NSViewRepresentable {
    let action: () -> Void

    final class Target: NSView {
        var action: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .rightMouseDown ||
                    (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) { action?() }
        override func mouseDown(with event: NSEvent) { action?() }
    }

    func makeNSView(context: Context) -> Target { Target() }
    func updateNSView(_ view: Target, context: Context) { view.action = action }
}
