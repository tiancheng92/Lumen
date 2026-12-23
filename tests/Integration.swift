import SwiftUI
import Carbon.HIToolbox

@main
enum Integration {
    @MainActor static func testSearchPause() async throws {
        var starts = 0, stops = 0
        func tile(_ paused: Bool, _ id: Int) -> some View {
            Color.clear.searchTask(id: id) {
                starts += 1
                try? await Task.sleep(for: .seconds(30))
                stops += 1
            }
            .environment(\.searchPaused, paused)
        }
        let host = NSHostingView(rootView: tile(false, 0))
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 60, height: 60),
                             styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        for (paused, id, expectedStarts, expectedStops) in [
            (false, 0, 1, 0), (true, 0, 1, 1), (true, 1, 1, 1),
            (false, 1, 2, 1), (false, 2, 3, 2), (true, 2, 3, 3)
        ] {
            host.rootView = tile(paused, id)
            host.layoutSubtreeIfNeeded()
            let deadline = Date().addingTimeInterval(2)
            repeat { try await Task.sleep(for: .milliseconds(10)) }
            while (starts < expectedStarts || stops < expectedStops) && Date() < deadline
            precondition(starts == expectedStarts && stops == expectedStops)
        }
        print("Search tasks pause, resume and restart on visible changes OK")
    }

    @MainActor static func testSearchInput(_ launcher: Launcher) async throws {
        try launcher.widgets.save { $0.items = [WidgetItem(kind: .cpu)] }
        let panel = SearchPanel(launcher)
        let host = NSHostingView(rootView: PanelView(launcher: launcher))
        host.sizingOptions = []
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        for pass in 0..<2 {
            launcher.search("")
            launcher.focusField(selectAll: true)
            guard let field = launcher.field, let editor = field.currentEditor() as? NSTextView,
                  panel.firstResponder === editor, editor.string.isEmpty else { preconditionFailure("Search focus") }
            precondition(!launcher.widgetStripReady)
            if pass == 1 {
                let frame = field.convert(field.bounds, to: nil)
                editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                                     replacementRange: editor.selectedRange())
                let deadline = Date().addingTimeInterval(2)
                while !launcher.widgetStripReady && Date() < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                host.layoutSubtreeIfNeeded()
                precondition(launcher.widgetStripReady && field.convert(field.bounds, to: nil) == frame)
                precondition(launcher.field === field && panel.firstResponder === editor)
                precondition(editor.hasMarkedText() && editor.string == "ni" && launcher.text.isEmpty)
                editor.insertText("", replacementRange: editor.markedRange())
                precondition(!editor.hasMarkedText() && editor.string.isEmpty)
            }
            for expected in ["y", "yy"] {
                let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                    characters: "y", charactersIgnoringModifiers: "y", isARepeat: false, keyCode: UInt16(kVK_ANSI_Y))!
                precondition(!panel.performKeyEquivalent(with: key))
                panel.sendEvent(key)
                panel.sendEvent(key) // Redeliver the same event during focus transfer.
                host.layoutSubtreeIfNeeded()
                precondition(editor.string == expected && field.stringValue == expected && launcher.text == expected)
                // A redraw with the previous query must leave the editor and its caret intact.
                launcher.text = String(expected.dropLast())
                host.layoutSubtreeIfNeeded()
                precondition(editor.string == expected && editor.selectedRange() == NSRange(location: expected.count, length: 0))
                launcher.text = expected
            }
            if pass == 0 {
                try await Task.sleep(for: .seconds(LumenStyle.openDuration + 0.05))
                precondition(!launcher.widgetStripReady && editor.string == "yy")
                let height = field.frame.height
                let pasted = String(repeating: "流光", count: 5000) + "END"
                editor.selectAll(nil)
                editor.insertText(pasted, replacementRange: editor.selectedRange())
                host.layoutSubtreeIfNeeded()
                precondition(field.frame.height == height && editor.string == pasted && launcher.text == pasted)
                precondition(editor.selectedRange() == NSRange(location: pasted.utf16.count, length: 0))
            }
            panel.makeFirstResponder(nil)
        }
        func press(_ code: Int) {
            panel.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: UInt16(code))!)
        }
        launcher.editField("")
        launcher.focusField()
        for scope in [Scope.commands, .apps, .files, .all] {
            press(kVK_Tab)
            precondition(launcher.scope == scope && launcher.field?.currentEditor() != nil)
        }
        let comma = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: ",", charactersIgnoringModifiers: ",",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_Comma))!
        let showSettings = launcher.showSettings
        defer { launcher.showSettings = showSettings }
        var pages: [SettingsPage?] = []
        launcher.showSettings = { pages.append($0) }
        precondition(panel.performKeyEquivalent(with: comma))
        precondition(panel.handleClipboardKeyEquivalent(comma))
        precondition(pages == [nil, .clipboard])
        for (command, hit) in [("gs", Hit.google), ("tr", .translate)] {
            launcher.editField(command)
            launcher.focusField()
            press(kVK_Tab)
            precondition(launcher.inlineCommand?.hit == hit && launcher.field?.stringValue == "")
            press(kVK_Delete)
            precondition(launcher.inlineCommand == nil && launcher.field?.stringValue == command)
            launcher.editField(command + " 你好")
            precondition(launcher.inlineCommand?.hit == hit && launcher.field?.stringValue == "你好")
            press(kVK_Escape)
            precondition(launcher.inlineCommand == nil && launcher.field?.stringValue == command)
        }
        print("Deferred widgets, focus, marked text, first letter, repeated input and inline command keys OK")
        let savedAction = launcher.lockScreen
        defer { launcher.lockScreen = savedAction }
        var activations = 0
        launcher.lockScreen = { activations += 1 }
        launcher.selectScope(.commands)
        launcher.hits = [.screenshot]
        for keyboard in [false, true] {
            launcher.search("锁屏")
            precondition(launcher.pending)
            if keyboard { launcher.open() }
            else { launcher.openResult(.screenshot, at: 0) }
            let deadline = ContinuousClock.now + .seconds(2)
            while launcher.pending && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            precondition(!launcher.pending && launcher.hits == [.lockScreen] && activations == (keyboard ? 1 : 0))
        }
        print("A stale click cannot launch a new result, Return waits for the latest search OK")
        launcher.hits = [.passwords]
        launcher.openResult(.passwords, at: 0)
        precondition(launcher.passwordAccounts.isEmpty && pages == [nil, .clipboard, .passwords])
    }

    @MainActor static func testReturnToSearch(_ launcher: Launcher) throws {
        let panel = SearchPanel(launcher)
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        for (delay, scope) in [(90, Scope.files), (-1, .apps), (0, .commands)] {
            try launcher.setResetDelay(delay)
            panel.contentView = NSView(frame: panel.frame)
            panel.orderFrontRegardless()
            launcher.selectScope(scope)
            launcher.editField(scope == .files ? "" : "lumen")
            panel.dismiss(immediately: true)
            if delay != 0 {
                precondition(launcher.scope == scope && launcher.text == (scope == .files ? "" : "lumen"))
                try launcher.setResetDelay(0)
            }
            let stored = try launcher.store.get("scope")
            precondition(launcher.scope == .all && stored == String(Scope.all.rawValue))
            precondition(launcher.text.isEmpty && launcher.selected == 0 && launcher.hits.isEmpty)
        }
        try launcher.setResetDelay(90)
        panel.contentView = NSView(frame: panel.frame)
        panel.orderFrontRegardless()
        panel.displayHistory()
        let history = panel.contentView
        let motion = history?.layer?.animation(forKey: "lumen.page")
        precondition((motion == nil) == NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        panel.displayHistory()
        precondition(history !== panel.contentView && history?.layer?.animation(forKey: "lumen.page") == nil)
        let replacement = panel.contentView
        panel.dismiss(immediately: true)
        precondition(replacement?.layer?.animation(forKey: "lumen.page") == nil)
        print("Return to main search resets the tab, including an empty non-default scope OK")
    }

    @MainActor static func testAppearance() async throws {
        let pages = SettingsPage.groups.flatMap(\.pages)
        precondition(pages == SettingsPage.allCases)
        precondition(pages.allSatisfy { NSImage(systemSymbolName: $0.icon, accessibilityDescription: nil) != nil })
        let blue = LumenStyle.primary.resolve(in: EnvironmentValues())
        precondition([blue.red, blue.green, blue.blue].map { Int(($0 * 255).rounded()) } == [49, 103, 185])
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            let accent = LumenStyle.accent.resolve(in: environment)
            precondition((accent.blue > 0.8) == (scheme == .dark))
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try Store(directory: directory)
        try store.set("file_roots", "")
        let launcher = try Launcher(store: store)
        launcher.rememberWindowTarget(.current)
        precondition(launcher.windowTarget == nil)
        if let app = NSWorkspace.shared.frontmostApplication, app != .current {
            launcher.rememberWindowTarget(app)
            launcher.rememberWindowTarget(.current)
            precondition(launcher.windowTarget == app)
        }
        precondition(launcher.appearance == .standard && launcher.appearance.scheme == .dark)
        var custom = launcher.appearance
        custom.color = Color(red: 1, green: 0.8, blue: 0.6)
        custom.transparency = 0
        precondition(custom.rawValue == "FFCC99:0" && custom.scheme == .light)
        try launcher.setAppearance(custom)
        let reopened = try Launcher(store: Store(directory: directory))
        precondition(reopened.appearance == custom)
        custom.transparency = 100
        precondition(custom.overlay.resolve(in: EnvironmentValues()).opacity == 0 && custom.scheme == .dark)
        try reopened.setAppearance(.standard)
        let reset = try store.get("panel_appearance")
        precondition(PanelAppearance(rawValue: reset) == .standard)
        for invalid in ["", "BADHEX:50", "FFFFFF:-1", "333333:101", "000000::50"] {
            precondition(PanelAppearance(rawValue: invalid) == nil)
        }
        let icon = LumenMark.template()
        precondition(icon.isTemplate && icon.size == NSSize(width: 18, height: 18))
        let panel = NSView(frame: NSRect(origin: .zero, size: SearchPanel.size))
        for opening in [true, false, true] {
            panel.animateLumen(opening: opening)
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                precondition(panel.layer?.animation(forKey: "lumen.visibility") == nil)
                continue
            }
            let motion = panel.layer?.animation(forKey: "lumen.visibility") as? CAAnimationGroup
            precondition(motion?.duration == (opening ? LumenStyle.openDuration : LumenStyle.closeDuration))
            precondition(motion?.animations?.count == 2 && motion?.animations?.allSatisfy { $0.duration > 0 } == true)
            let tracks = panel.layer?.sublayers?.filter { $0.name == "lumen.glint" } ?? []
            precondition(tracks.count == 1 && tracks[0].masksToBounds)
            precondition(tracks[0].cornerRadius == LumenStyle.panelRadius && tracks[0].cornerCurve == .continuous)
            let sweep = tracks[0].sublayers?.first?.animation(forKey: "sweep") as? CAKeyframeAnimation
            guard let path = sweep?.path else { preconditionFailure("Missing light path") }
            precondition(path.boundingBoxOfPath == panel.bounds.insetBy(dx: 1, dy: 1))
            var start: CGPoint?
            path.applyWithBlock { if start == nil { start = $0.pointee.points[0] } }
            for point in [start!, path.currentPoint] {
                precondition(abs(point.x - panel.bounds.midX) < 0.01 && abs(point.y - 1) < 0.01)
            }
        }
        panel.stopLumenMotion()
        precondition(panel.layer?.animation(forKey: "lumen.visibility") == nil)
        precondition(panel.layer?.sublayers?.contains { $0.name == "lumen.glint" } != true)
        let search = NSTextField(), filter = NSTextField(), menu = NSTextField()
        let overlay = NSView()
        panel.subviews = [search, filter, overlay]
        overlay.addSubview(menu)
        filter.isEnabled = false
        precondition(SearchPanel.editableInput(in: panel, excluding: search) === menu)
        overlay.isHidden = true
        let preview = NSTextView()
        preview.isEditable = false
        panel.addSubview(preview)
        precondition(SearchPanel.editableInput(in: panel, excluding: search) == nil)
        preview.isEditable = true
        precondition(SearchPanel.editableInput(in: panel, excluding: search) === preview)
        preview.removeFromSuperview()
        filter.isEnabled = true
        precondition(SearchPanel.editableInput(in: panel, excluding: search) === filter)
        try await testSearchInput(reopened)
        try testReturnToSearch(reopened)
        try testNavigation(reopened)
        let devPanel = SearchPanel(reopened)
        let developer = DeveloperView(panel: devPanel, tool: .json, input: "{}")
        let host = NSHostingView(rootView: developer)
        host.frame.size = SearchPanel.size
        devPanel.contentView = host
        host.layoutSubtreeIfNeeded()
        let editor = SearchPanel.editableInput(in: host, excluding: nil) as? NSTextView
        precondition(editor?.string == "{}" && editor?.isRichText == false)
        precondition(editor?.isAutomaticQuoteSubstitutionEnabled == false &&
                     editor?.isAutomaticDashSubstitutionEnabled == false)
        devPanel.contentView = nil
        testFilePreview(launcher)
        try testActions(launcher)
        testInlineTranslation(launcher)
        try await testPasswords(launcher)
        print("Panel appearance, SQLite persistence, contrast and menu template OK")
    }

    @MainActor static func testAppChanges() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("Applications")
        let user = base.appendingPathComponent("UserApps")
        let first = root.appendingPathComponent("Tools/First.app")
        let second = user.appendingPathComponent("Second.app")
        let executable = first.appendingPathComponent("Contents/MacOS/Dummy")
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        func rename(_ title: String) throws {
            let info = ["CFBundleIdentifier": "local.tests.watcher", "CFBundleExecutable": "Dummy",
                        "CFBundleDisplayName": title, "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: first.appendingPathComponent("Contents/Info.plist"), options: .atomic)
        }
        try rename("First")
        let settings = base.appendingPathComponent("AppSettings")
        let store = try Store(directory: settings)
        try store.set("application_roots", root.path + "\n" + user.path)
        try store.set("file_roots", "")
        let appPath = Applications.scan(roots: [root.path]).first!.path
        let shortcut = AppShortcut.doubleTap(UInt32(controlKey))
        try store.setAppShortcut(appPath, shortcut)
        try store.setFavorite(appPath, enabled: true)
        let launcher = try Launcher(store: store)
        func expect(_ names: [String]) async throws {
            let deadline = Date().addingTimeInterval(6)
            while launcher.apps.map({ URL(fileURLWithPath: $0.path).lastPathComponent + "/" + $0.title }) != names {
                precondition(Date() < deadline, "App catalog did not update to \(names)")
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        func expectSearch(_ terms: [String], visible: Bool) throws {
            lumen_request(7)
            for scope in [Scope.all, .apps] {
                for term in terms {
                    let paths = try Search.query(term, scope: scope, limit: 10, ticket: 7).map(\.path)
                    precondition(paths == (visible ? [appPath] : []), "Unexpected \(scope) results for \(term): \(paths)")
                }
            }
        }
        launcher.refreshApps()
        try await expect(["First.app/First"])
        let aliases = " Quick ， 飞船, quick,  "
        let options = AppSearchOptions(aliases: aliases)
        precondition(options.aliases == ["Quick", "飞船"])
        try launcher.setAppSearchOptions(appPath, options)
        try expectSearch(["First", "QUICK", "飞船"], visible: true)
        let hidden = AppSearchOptions(aliases: aliases, searchable: false)
        try launcher.setAppSearchOptions(appPath, hidden)
        try expectSearch(["", "First", "quick", "飞船"], visible: false)
        precondition(launcher.apps.map(\.path) == [appPath] && launcher.favoritePaths.contains(appPath))
        precondition(launcher.appShortcuts.bindings[appPath] == shortcut)
        let reopened = try Store(directory: settings)
        let saved = try reopened.appSearchOptions()
        let bindings = try reopened.appShortcuts()
        precondition(saved[appPath] == hidden && bindings[appPath] == shortcut)
        try rename("Renamed")
        try await expect(["First.app/Renamed"])
        try expectSearch(["", "Renamed", "quick"], visible: false)
        try launcher.setAppSearchOptions(appPath, options)
        try expectSearch(["", "Renamed", "First", "quick", "飞船"], visible: true)
        try launcher.setAppSearchOptions(appPath, AppSearchOptions())
        try expectSearch(["quick", "飞船"], visible: false)
        try expectSearch(["First", "Renamed"], visible: true)
        let cleared = try reopened.appSearchOptions()
        precondition(cleared.isEmpty && launcher.appSearchOptions.isEmpty)
        try fm.createDirectory(at: user, withIntermediateDirectories: false)
        try fm.moveItem(at: first, to: second)
        try await expect(["Second.app/Renamed"])
        let outside = base.appendingPathComponent("Outside.app")
        try fm.moveItem(at: second, to: outside)
        try await expect([])
        try fm.moveItem(at: outside, to: first)
        try await expect(["First.app/Renamed"])
        try fm.removeItem(at: first)
        try await expect([])
        print("App aliases, visibility, SQLite persistence, directory changes, late roots, moves and removal OK")
    }

    static func testPersistentIndex() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let data = base.appendingPathComponent("Data")
        let store = try Store(directory: data)
        let defaults = try store.indexFolders()
        precondition(defaults.roots == [NSHomeDirectory(), "/Applications"] && defaults.excluded.isEmpty && defaults.patterns.isEmpty)
        precondition(IndexFolders.parsePatterns(" a.tmp,*.temp，a.tmp\nfoo bar ") == ["a.tmp", "*.temp", "foo bar"])
        let cache = data.appendingPathComponent(".file-index")
        let root = base.appendingPathComponent("Files")
        let folder = root.appendingPathComponent("资料")
        let rules = folder.appendingPathComponent(".ignore")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = folder.appendingPathComponent("Before\n测试.txt")
        let new = folder.appendingPathComponent("After.md")
        try Data("index never stores this content".utf8).write(to: old)
        try Data("*.tmp\n".utf8).write(to: rules)
        var scope = IndexFolders(roots: [root.path], excluded: [])
        func restart(_ count: Int? = nil, rebuild: Bool = false) throws {
            try Search.start(scope, in: store, rebuild: rebuild)
            let deadline = Date().addingTimeInterval(5)
            while lumen_status().scanning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            let status = lumen_status()
            precondition(!status.scanning && status.errors == 0)
            if let count { precondition(status.count == count) }
            lumen_request(1)
        }
        func paths(_ query: String) throws -> [String] {
            try Search.query(query, scope: .files, limit: 10, ticket: 1).map(\.title)
        }
        try restart(2)
        let attributes = try fm.attributesOfItem(atPath: cache.path)
        let bytes = try Data(contentsOf: cache)
        precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        precondition(bytes.range(of: Data("index never stores this content".utf8)) == nil)
        try restart(2)
        let reused = try fm.attributesOfItem(atPath: cache.path)
        precondition(reused[.systemFileNumber] as? NSNumber == attributes[.systemFileNumber] as? NSNumber)
        let restored = try paths("before")
        precondition(restored == [old.lastPathComponent])
        try fm.moveItem(at: old, to: new)
        try restart(2)
        let removed = try paths("before"), added = try paths("after")
        precondition(removed.isEmpty && added == [new.lastPathComponent])
        try Data("*.md\n".utf8).write(to: rules)
        try restart(1)
        try fm.removeItem(at: rules)
        try restart(2)
        try Data(bytes.prefix(21)).write(to: cache)
        try restart(2)
        let repaired = try Data(contentsOf: cache)
        precondition(repaired.count > 21)
        let live = folder.appendingPathComponent("Live.txt")
        try Data().write(to: live)
        let deadline = Date().addingTimeInterval(7)
        while try Data(contentsOf: cache).range(of: Data(live.lastPathComponent.utf8)) == nil {
            precondition(Date() < deadline, "Live changes did not reach the file index cache")
            Thread.sleep(forTimeInterval: 0.05)
        }
        try restart(3)
        let liveResults = try paths("live")
        precondition(liveResults == [live.lastPathComponent])
        let parentRules = base.appendingPathComponent(".gitignore")
        let childRules = folder.appendingPathComponent(".gitignore")
        try Data("Files/资料/After.md\n".utf8).write(to: parentRules)
        try Data("/Live.txt\n".utf8).write(to: childRules)
        try restart(1)
        try Data("资料/After.md\n".utf8).write(to: parentRules)
        try restart(2)
        let afterParentEdit = try paths("after")
        precondition(afterParentEdit == [new.lastPathComponent])
        try Data("/After.md\n".utf8).write(to: childRules)
        try restart(2)
        let afterChildEdit = try paths("live")
        precondition(afterChildEdit == liveResults)
        try fm.removeItem(at: parentRules)
        try fm.removeItem(at: childRules)
        scope.excluded = [folder.path]
        try restart(0)
        let filtered = try Data(contentsOf: cache)
        precondition(filtered.range(of: Data(new.lastPathComponent.utf8)) == nil)
        let hidden = ["probe.tmp", "sub/probe.temp", "node_modules/probe.txt", "Cache/probe.txt", "sub/cache/probe.txt",
                      "Mobile Documents/PreferenceSync/probe.txt", "Mobile Documents/Data/PreferenceSync/probe.txt",
                      "conductor/workspaces/probe.txt"]
        let kept = ["probe.tmpx", "Cache2/probe.txt", "sub/PreferenceSync/probe.txt", "workspaces/probe.txt"]
        for name in hidden + kept + ["conductor/Cache"] {
            let file = root.appendingPathComponent(name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        scope.patterns = ["*.tmp", "*.temp", "node_modules", "**/[Cc]ache/**",
                          "**/Mobile Documents/**/PreferenceSync/**", "**/conductor/workspaces/**"]
        try store.save(scope)
        let saved = try Store(directory: data).indexFolders()
        precondition(saved == scope)
        try restart()
        // Each saved snapshot includes the scan start time, even when the files are unchanged.
        let snapshot = try Data(contentsOf: cache)
        try restart()
        let unchanged = try Data(contentsOf: cache)
        precondition(unchanged == snapshot)
        try restart(rebuild: true)
        let rebuilt = try Data(contentsOf: cache)
        let settings = try store.indexFolders()
        precondition(rebuilt != snapshot && settings == saved)
        let probes = try Search.query("probe", scope: .files, limit: 20, ticket: 1).map(\.path)
        precondition(probes.count == kept.count && kept.allSatisfy { name in probes.contains { $0.hasSuffix("/Files/" + name) } })
        let caches = try paths("cache")
        let stillExcluded = try paths("live")
        precondition(caches.sorted() == ["Cache", "Cache2"] && stillExcluded.isEmpty)
        try restart()
        let reusedSnapshot = try Data(contentsOf: cache)
        precondition(reusedSnapshot == rebuilt)
        scope.patterns.removeAll { $0 == "*.temp" }
        try restart()
        let unfiltered = try paths("probe.temp")
        precondition(unfiltered == ["probe.temp"])
        scope.roots = []
        try restart(0)
        precondition(!fm.fileExists(atPath: cache.path))
        print("Persistent file index, restart, forced rebuild, ignore rules, exclusion patterns, corruption recovery and disabling OK")
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = base.appendingPathComponent("流光一闪")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try await testSearchPause()
        try await testAppearance()
        try await testAppChanges()
        try testPersistentIndex()
        try testWidgets()
        try await testCodexPipe()
        try await testCodexCache()
        try testWindowManagement()
        testModifierTap()
        try testAppShortcuts(directory: base)
        try await testApplicationToggle()
        try await testExchangeRates()
        try await testBrewServices()
        try testDeveloperTools()
        testCodeLanguage()
        try await testCodeHighlight()
        try await testProcessInspector()
        try await testProcessFlow()
        try testCaptureSource()
        try await testCaptureAudio()
        try testCaptureMarks()
        try testCaptureEditor()
        try await testCaptureDocument()
        try await testCaptureStitch()
        testAgendaWidget()
        try await testWeatherWidget()
        precondition(FullDiskAccess.status(for: EPERM) == .unavailable)
        precondition(FullDiskAccess.status(for: EACCES) == .unavailable)
        precondition(FullDiskAccess.status(for: ENOENT) == .unknown)
        precondition(FullDiskAccess.settingsURL.query == "Privacy_AllFiles")
        precondition(FullDiskAccess.isNavigationRow(role: kAXButtonRole, identifier: "完全磁盘访问权限_Navigator"))
        precondition(FullDiskAccess.isNavigationRow(role: kAXButtonRole, identifier: "完全磁盘访问权限_Navigator, 8"))
        precondition(!FullDiskAccess.isNavigationRow(role: kAXButtonRole, identifier: "文件与文件夹_Navigator, 0"))
        precondition(!FullDiskAccess.isNavigationRow(role: kAXCheckBoxRole, identifier: "完全磁盘访问权限_Navigator"))
        precondition(!FullDiskAccess.isNavigationRow(role: kAXButtonRole, identifier: "Lumen_Toggle"))
        try testUninstallTarget()
        try testUninstallPreview()
        let sample = try testClip()
        try testClipboardStore(directory: base, clip: sample)
        try await testClipboardHistory(directory: base)
        try testClipMarkup()
        let samplePNG = try await Task.detached(priority: .utility) { try await testClipRecognition() }.value
        try await testCaptureOCR(samplePNG)
        try await testCaptureTranslation(samplePNG)
        try await testLazyClipboard(directory: base, png: samplePNG)
        try await testClipExtraction(directory: base, png: samplePNG)
        try await testClipDocuments(directory: base)
        print("Vision OCR, document extraction, encrypted backfill and search OK")
        try await testModelClient()
        try testTranslation()
        print("Clipboard formats, privacy, encrypted storage, history and Chat Completions OK")
        let file = folder.appendingPathComponent("Lumen's 测试 2026.md")
        try Data().write(to: file)
        let store = try Store(directory: base)
        try store.set("scope", "2")
        let defaultKey = try store.get("hotkey")
        let login = try store.get("launch_at_login")
        precondition(Shortcut(rawValue: defaultKey) == .standard && login == "0")
        precondition(Shortcut(rawValue: "37:512") == nil)
        let custom = Shortcut(rawValue: "37:6400")!
        try store.set("hotkey", custom.rawValue)
        try store.set(LauncherKey.lockScreen.setting, "")
        let scopes = IndexFolders(roots: [base.path], excluded: [])
        try store.save(scopes)
        try Search.start(store.indexFolders(), in: store)
        let apps = Applications.scan(roots: try store.roots("application_roots"))
        try Search.update(.init(apps: apps, usage: [:], favorites: []))
        func waitForIndex() {
            let deadline = Date().addingTimeInterval(5)
            while lumen_status().scanning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            precondition(!lumen_status().scanning && lumen_status().errors == 0)
        }
        waitForIndex()
        lumen_request(2)
        func check(_ query: String, _ first: String?, _ scope: Scope = .all) throws {
            let hits = try Search.query(query, scope: scope, limit: 10, ticket: 2)
            if hits.first?.url.lastPathComponent != first { throw LumenError("Unexpected result for \(query) : \(hits.first?.path ?? "empty")") }
        }
        try check("Calculator", "Calculator.app")
        if Locale.preferredLanguages.first?.hasPrefix("zh-Hans") == true {
            for word in ["计算器", "jsq", "jisuanqi"] { try check(word, "Calculator.app") }
        }
        try check("Safari", "Safari.app", .apps)
        try check("Calculator", nil, .files)
        try check("流光一闪", "流光一闪", .files)
        try check("测试 md", file.lastPathComponent)
        try check("lumen's 测试", file.lastPathComponent, .files)
        try check("流光一闪/lumen", file.lastPathComponent, .files)
        let opened = try Search.query("测试 md", scope: .files, limit: 1, ticket: 2)[0]
        try store.record(opened.path)
        let reopened = try Store(directory: base)
        let savedScope = try reopened.get("scope")
        let savedKey = try reopened.get("hotkey")
        let lockKey = try reopened.get(LauncherKey.lockScreen.setting)
        precondition(lockKey.isEmpty)
        let savedFolders = try reopened.indexFolders()
        precondition(Shortcut(rawValue: savedKey) == custom && savedFolders == scopes)
        let usage = try reopened.usage()
        precondition(savedScope == "2" && usage[opened.path] != nil)
        try Search.update(.init(apps: apps, usage: usage, favorites: []))
        try check("", file.lastPathComponent)
        for scope in [Scope.all, .apps] {
            let list = try Search.query("  ", scope: scope, limit: 1, ticket: 2)
            let paths = list.filter { $0.kind == .app }.map(\.path)
            precondition(paths.count == apps.count && Set(paths) == Set(apps.map(\.path)))
            precondition(list.count == apps.count + (scope == .all ? 1 : 0))
        }
        try check("测试 md", nil, .apps)
        let favorites = apps.suffix(2).map(\.path)
        for path in favorites + favorites { try store.setFavorite(path, enabled: true) }
        let restored = try Store(directory: base).favoritePaths()
        precondition(restored == favorites)
        try Search.update(.init(apps: apps, usage: usage, favorites: restored))
        for scope in [Scope.all, .apps] {
            let rows = try Search.query("", scope: scope, limit: 1, ticket: 2)
            precondition(rows.prefix(restored.count).map(\.path) == restored)
            precondition(rows.filter { $0.kind == .app }.count == apps.count)
        }
        try check("", file.lastPathComponent, .files)
        for path in favorites { try store.setFavorite(path, enabled: false) }
        try Search.update(.init(apps: apps, usage: usage, favorites: []))
        let stale = try Search.query("Calculator", scope: .all, limit: 10, ticket: 1)
        precondition(stale.isEmpty)
        try store.save(IndexFolders(roots: [base.path], excluded: [folder.path]))
        try Search.start(reopened.indexFolders(), in: reopened)
        waitForIndex()
        try check("测试 md", nil)
        try check("", nil, .files)
        try store.save(IndexFolders(roots: [], excluded: []))
        try Search.start(reopened.indexFolders(), in: reopened)
        precondition(!lumen_status().scanning && lumen_status().count == 0)
        try check("Calculator", "Calculator.app")
        try Search.start(scopes, in: reopened)
        waitForIndex()
        try check("测试 md", file.lastPathComponent)
        print("Swift 6 ↔ Rust OK · \(apps.count) apps · SQLite, shortcut, scopes, exclusions, paths, history, cancellation")
    }
}


extension Store {
    func loadClips(migrate: Bool = false) throws -> [Clip] {
        try loadHeaders(migrate: migrate).map { try clip($0.id) }
    }
}
