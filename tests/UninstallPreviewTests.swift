import AppKit
import Carbon.HIToolbox

@MainActor func testUninstallPreview() throws {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    func item(_ path: String, _ kind: UninstallItem.Kind, size: UInt64? = 1024) throws -> UninstallItem {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        var info = stat()
        precondition(lstat(url.path, &info) == 0)
        return UninstallItem(path: url.path, size: size, kind: kind, device: UInt64(info.st_dev), inode: info.st_ino)
    }
    let app = try item("Tool.app", .app)
    let cache = try item("Caches/org.example.tool", .id, size: 4096)
    let named = try item("Application Support/Tool", .name)
    let unreadable = try item("Logs/org.example.tool", .id, size: nil)
    let foreign = try item("Caches/org.example.toolbeta", .id)
    let target = UninstallTarget(app: app.path, id: "org.example.tool", ids: ["org.example.tool"], names: ["Tool"], warning: nil)
    let snapshot = UninstallPreview(target: target, items: [app, cache, named, unreadable])
    let flow = UninstallFlow(roots: [])
    precondition(flow.navigationDepth == nil)
    flow.display(snapshot)
    precondition(flow.navigationDepth == 2)
    precondition(flow.selected == [app.path, cache.path])
    flow.bySize = true
    precondition(flow.files.first?.path == cache.path)
    flow.query = "Caches"
    precondition(flow.files.map(\.path) == [cache.path])
    flow.query = ""
    flow.bySize = false
    precondition(flow.files.first?.path == app.path)
    flow.toggle(named)
    flow.toggle(unreadable)
    precondition(flow.selected == [app.path, cache.path])
    flow.toggle(cache)
    precondition(flow.selected == [app.path])
    flow.toggle(cache)
    flow.toggle(app)
    flow.query = "Tool.app"
    precondition(flow.files.count == 1 && flow.chosen.map(\.path) == [cache.path])
    flow.review()
    precondition(flow.navigationDepth == 3)
    precondition(flow.page == .confirm && flow.files.map(\.path) == [cache.path])
    flow.toggle(app)
    precondition(!flow.back() && flow.page == .files && flow.selected == [cache.path])
    flow.review()
    flow.resume()
    precondition(flow.page == .files && flow.selected == [cache.path])
    let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                  isARepeat: false, keyCode: UInt16(kVK_Escape))!
    var returned = false
    func back() { returned = flow.back() }
    flow.fileActions()
    precondition(flow.actions.isPresented && flow.handleKeyDown(escape, back: back))
    precondition(!flow.actions.isPresented && !returned && flow.page == .files)
    flow.toggle(cache)
    flow.review()
    precondition(flow.page == .files)
    precondition(flow.handleKeyDown(escape, back: back) && returned)

    flow.page = .apps
    flow.query = "Tool"
    flow.open(AppEntry(path: app.path, title: "Tool", aliases: []))
    flow.display(snapshot)
    precondition(flow.selected == [app.path, cache.path])
    flow.query = "Caches"
    precondition(!flow.back() && flow.page == .apps && flow.query == "Tool" && flow.preview == nil)
    precondition(flow.navigationDepth == 1)
    precondition(flow.back())
    flow.page = .moving
    precondition(flow.navigationDepth == nil)
    precondition(!flow.back() && flow.page == .moving)

    let expanded = UninstallPreview(target: target, items: snapshot.items + [foreign])
    let chosen = try snapshot.validated([cache.path], against: expanded)
    precondition(chosen.map(\.path) == [cache.path])
    for path in [named.path, unreadable.path, foreign.path] {
        precondition((try? snapshot.validated([app.path, path], against: expanded)) == nil)
    }
    let partial = try item("Caches/org.example.tool", .id, size: nil)
    let changed = UninstallPreview(target: target, items: [app, partial])
    precondition((try? snapshot.validated([app.path, cache.path], against: changed)) == nil)
    try fm.moveItem(at: cache.url, to: root.appendingPathComponent("moved"))
    try fm.createSymbolicLink(at: cache.url, withDestinationURL: foreign.url)
    precondition((try? snapshot.validated([cache.path], against: snapshot)) == nil)
    try fm.removeItem(at: cache.url)
    let replacement = try item("Caches/org.example.tool", .id)
    let replaced = UninstallPreview(target: target, items: [app, replacement])
    precondition((try? snapshot.validated([app.path, cache.path], against: replaced)) == nil)
    precondition((try? cache.moveToTrash()) == nil)
    precondition(fm.fileExists(atPath: replacement.path) && fm.fileExists(atPath: foreign.path) && fm.fileExists(atPath: app.path))
    print("Uninstall preview selection, identity drift, symlinks and confirmation OK")
}
