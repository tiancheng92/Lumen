import SwiftUI
import Carbon.HIToolbox

@main @MainActor
final class Lumen: NSObject, NSApplicationDelegate {
    private var panel: SearchPanel!
    private var statusItem: NSStatusItem!
    private var settings: SettingsWindow?
    private var clipboardTimer: Timer?
    private var keys: [UInt32: EventHotKeyRef] = [:]

    static func main() {
        if CommandLine.arguments.dropFirst() == ["--prepare-ocr"] {
            exit(ClipRecognition.prepareTranslation() ? 0 : 1)
        }
        let app = NSApplication.shared
        let delegate = Lumen()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let directory = URL.applicationSupportDirectory.appending(path: "Lumen", directoryHint: .isDirectory)
            let store = try Store(directory: directory)
            let launcher = try Launcher(store: store)
            launcher.refreshApps()
            ScreenshotController.shared.store = store
            panel = SearchPanel(launcher)
            let workspace = NSWorkspace.shared
            workspace.notificationCenter.addObserver(self, selector: #selector(appActivated),
                name: NSWorkspace.didActivateApplicationNotification, object: nil)
            for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                         NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.didTerminateApplicationNotification] {
                workspace.notificationCenter.addObserver(self, selector: #selector(clearPasswords), name: name, object: nil)
            }
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(clearPasswords),
                name: .init("com.apple.screenIsLocked"), object: nil, suspensionBehavior: .deliverImmediately)
            launcher.rememberWindowTarget(workspace.frontmostApplication)
            panel.clipboardSettings = { [weak self] in self?.openSettings(.clipboard) }
            panel.translationSettings = { [weak self] in self?.openSettings(.translation) }
            ScreenshotController.shared.translationSettings = panel.translationSettings
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = statusItem.button {
                button.image = LumenMark.template()
                button.target = self
                button.action = #selector(statusClick)
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            }
            launcher.showSettings = { [weak self] in self?.showSettings() }
            launcher.showWindowSettings = { [weak self] in self?.openSettings(.windows) }
            launcher.showClipboard = { [weak self] in self?.toggleClipboard() }
            launcher.lockScreen = { [weak self] in self?.lockScreen() }
            launcher.takeScreenshot = { mode in
                guard !ScreenshotController.shared.isActive else { return }
                // Let AppKit close the status menu before freezing the screen.
                DispatchQueue.main.async { ScreenshotController.shared.start(mode) }
            }
            launcher.appShortcuts.onTrigger = { [weak self] path in
                guard let self, !ScreenshotController.shared.isActive else { return }
                self.panel.dismiss(immediately: true)
                Task {
                    do { try await ApplicationToggle.toggle(URL(fileURLWithPath: path, isDirectory: true)) }
                    catch { NSAlert(error: error).runModal() }
                }
            }
            launcher.showUninstall = { [weak self] in self?.panel.showUninstall($0) }
            monitorClipboard()
            if !Self.launchedAtLogin { launcher.show() }
            launcher.appSwitcher.updateTap()
            Task {
                // The first calendar permission check can block the main thread during activation.
                do { try await Task.sleep(for: .seconds(LumenStyle.openDuration)) }
                catch { return }
                let widgets = launcher.widgets
                if !widgets.layout.enabled.isDisjoint(with: [.schedule, .nextEvent]) {
                    await AgendaAccess.shared.requestIfNeeded()
                }
                if widgets.layout.enabled.contains(.playing) {
                    await NowPlayingWidget.requestAccessIfNeeded()
                }
            }
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                var id = EventHotKeyID()
                guard let event, let context,
                      GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                      id.signature == 0x4C554D4E else { return OSStatus(eventNotHandledErr) }
                let delegate = Unmanaged<Lumen>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated {
                    // Carbon can consume a chord before the event monitors see its keyDown.
                    delegate.panel.launcher.appShortcuts.resetTap()
                    guard !ShortcutRecorder.reportConflictIfRecording() else { return }
                    if id.id == LauncherKey.lockScreen.rawValue {
                        delegate.lockScreen()
                        return
                    }
                    if let mode = LauncherKey(rawValue: id.id)?.captureMode {
                        if ScreenshotController.shared.isActive { ScreenshotController.shared.cancel() }
                        else { delegate.panel.launcher.takeScreenshot(mode) }
                        return
                    }
                    guard !ScreenshotController.shared.isActive else { return }
                    switch id.id {
                    case LauncherKey.search.rawValue: delegate.toggle()
                    case LauncherKey.clipboard.rawValue: delegate.toggleClipboard()
                    default:
                        if let command = WindowCommand.allCases.first(where: { $0.hotKeyID == id.id }) {
                            delegate.panel.launcher.arrange(command)
                        } else {
                            delegate.panel.launcher.appShortcuts.trigger(id: id.id)
                        }
                    }
                }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
            guard result == noErr else { throw LumenError("系统未能注册全局快捷键") }
            defer {
                // Register the new default last so it cannot displace an existing binding.
                launcher.windows.retry()
                do {
                    if let choice = Shortcut(rawValue: try store.get(LauncherKey.capture.setting)) {
                        try register(choice, for: .capture)
                    }
                } catch { launcher.captureError = error.localizedDescription }
                launcher.appShortcuts.retry()
                do {
                    if let choice = Shortcut(rawValue: try store.get(LauncherKey.imageTranslation.setting)) {
                        try register(choice, for: .imageTranslation)
                    }
                } catch { launcher.imageTranslationError = error.localizedDescription }
                do {
                    let raw = try store.get(LauncherKey.lockScreen.setting)
                    if !raw.isEmpty {
                        guard let choice = Shortcut(rawValue: raw) else { throw LumenError("请重新设置锁屏快捷键。") }
                        try register(choice, for: .lockScreen)
                    }
                } catch { launcher.lockScreenError = error.localizedDescription }
                do {
                    guard let choice = Shortcut(rawValue: try store.get(LauncherKey.ocr.setting)) else {
                        throw LumenError("请重新设置 OCR 快捷键。")
                    }
                    try register(choice, for: .ocr)
                } catch { launcher.ocrError = error.localizedDescription }
                do {
                    guard let choice = Shortcut(rawValue: try store.get(LauncherKey.document.setting)) else {
                        throw LumenError("请重新设置文档矫正快捷键。")
                    }
                    try register(choice, for: .document)
                } catch { launcher.documentError = error.localizedDescription }
            }
            let mainKey = Shortcut(rawValue: try store.get(LauncherKey.search.setting))
            if let choice = Shortcut(rawValue: try store.get(LauncherKey.clipboard.setting)), choice != mainKey {
                do { try register(choice, for: .clipboard) }
                catch { launcher.clipboard.error = error.localizedDescription }
            }
            guard let mainKey else { throw LumenError("请在菜单栏重新选择唤起快捷键") }
            try register(mainKey)
        } catch {
            NSAlert(error: error).runModal()
            if panel == nil { NSApp.terminate(nil) }
        }
    }

    private func monitorClipboard() {
        clipboardTimer?.invalidate()
        let history = panel.launcher.clipboard
        let interval = withObservationTracking {
            history.pollInterval
        } onChange: { [weak self] in
            Task { @MainActor in self?.monitorClipboard() }
        }
        guard let interval else { return }
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak history] _ in
            MainActor.assumeIsolated { history?.poll() }
        }
        clipboardTimer?.tolerance = 0.05
    }

    func applicationWillTerminate(_ notification: Notification) {
        clipboardTimer?.invalidate()
        panel?.launcher.clipboard.clearSensitive()
        panel?.launcher.appSwitcher.stop()
        panel?.launcher.windows.stopAnimation()
    }

    @objc private func appActivated(_ notification: Notification) {
        panel.launcher.rememberWindowTarget(notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !ScreenshotController.shared.isActive, settings?.isKeyWindow != true { panel?.launcher.show() }
        return true
    }

    private static var launchedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem ||
            event.paramDescriptor(forKeyword: keyAELaunchedAsLogInItem) != nil
    }

    @objc private func showSettings() { openSettings() }

    @objc private func browseUninstall() { panel.showUninstall(nil) }

    private func openSettings(_ page: SettingsPage? = nil) {
        panel.launcher.hide()
        if settings == nil {
            settings = SettingsWindow(launcher: panel.launcher) { [unowned self] in try register($0, for: $1) }
        }
        NSApp.activate()
        if page == .clipboard { panel.launcher.clipboard.load() }
        settings?.show(page)
    }

    @objc private func toggleClipboard() { panel.toggleClipboard() }

    @objc private func capture() { panel.launcher.takeScreenshot(.screenshot) }

    @objc private func translateImage() { panel.launcher.takeScreenshot(.translation) }

    @objc private func recognizeImage() { panel.launcher.takeScreenshot(.ocr) }

    @objc private func correctDocument() { panel.launcher.takeScreenshot(.document) }

    @objc private func clearPasswords(_ notification: Notification? = nil) {
        if let notification, notification.name == NSWorkspace.didTerminateApplicationNotification,
           (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier != PasswordFill.bundle {
            return
        }
        panel.launcher.passwordList.clear()
        Task { await PasswordSDK.shared.close() }
        panel.launcher.clipboard.clearSensitive()
        if case .passwords = panel.page { panel.dismiss(immediately: true) }
    }

    @objc private func lockScreen() {
        clearPasswords()
        panel.dismiss(immediately: true)
        let error = LumenError("未能锁定 Mac，请按 ⌃⌘Q 锁定屏幕。")
        // Resolve the private login framework at runtime so an OS change cannot prevent launch.
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/A/login", RTLD_LAZY | RTLD_LOCAL) else {
            NSAlert(error: error).runModal()
            return
        }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "SACLockScreenImmediate"),
              unsafeBitCast(symbol, to: (@convention(c) () -> OSStatus).self)() == noErr else {
            NSAlert(error: error).runModal()
            return
        }
    }

    private func register(_ choice: Shortcut?, for action: LauncherKey = .search) throws {
        let launcher = panel.launcher
        let id = action.rawValue
        guard let choice else {
            guard action == .lockScreen else { throw LumenError("此快捷键不能清除。") }
            try launcher.store.set(action.setting, "")
            if let old = keys.removeValue(forKey: id) { UnregisterEventHotKey(old) }
            launcher.lockScreenShortcut = nil
            launcher.lockScreenError = nil
            return
        }
        guard choice != launcher.binding(for: action) else { return }
        guard launcher.boundAction(for: choice) == nil else {
            throw LumenError("\(choice.title) 已被 Lumen 的其他功能占用。")
        }
        let newKey = try choice.register(id: id)
        do {
            try launcher.store.set(action.setting, choice.rawValue)
        } catch {
            UnregisterEventHotKey(newKey)
            throw error
        }
        if let old = keys.updateValue(newKey, forKey: id) { UnregisterEventHotKey(old) }
        switch action {
        case .clipboard:
            launcher.clipboard.shortcut = choice
            launcher.clipboard.error = nil
        case .capture:
            launcher.captureShortcut = choice
            launcher.captureError = nil
        case .imageTranslation:
            launcher.imageTranslationShortcut = choice
            launcher.imageTranslationError = nil
        case .ocr:
            launcher.ocrShortcut = choice
            launcher.ocrError = nil
        case .document:
            launcher.documentShortcut = choice
            launcher.documentError = nil
        case .lockScreen:
            launcher.lockScreenShortcut = choice
            launcher.lockScreenError = nil
        case .search:
            launcher.shortcut = choice
            statusItem.button?.toolTip = "Lumen · 流光一闪  \(choice.title)\n右键打开设置"
        }
    }

    @objc private func choose(_ item: NSMenuItem) {
        guard let choice = item.representedObject as? Shortcut else { return }
        do { try register(choice) } catch { NSAlert(error: error).runModal() }
    }

    @objc private func toggle() { panel.toggleSearch() }

    @objc private func statusClick() {
        guard NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true,
              let button = statusItem.button else { toggle(); return }
        let menu = NSMenu()
        menu.addItem(withTitle: "Lumen · 流光一闪", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        let hint = panel.launcher.clipboard.shortcut?.title ?? ""
        menu.addItem(withTitle: "剪贴板历史    " + hint, action: #selector(toggleClipboard), keyEquivalent: "").target = self
        let captureHint = panel.launcher.captureShortcut?.title ?? ""
        menu.addItem(withTitle: "截图…    " + captureHint, action: #selector(capture), keyEquivalent: "").target = self
        let ocrHint = panel.launcher.ocrShortcut?.title ?? ""
        menu.addItem(withTitle: Hit.ocr.title + "…    " + ocrHint, action: #selector(recognizeImage), keyEquivalent: "").target = self
        let documentHint = panel.launcher.documentShortcut?.title ?? ""
        menu.addItem(withTitle: Hit.document.title + "…    " + documentHint, action: #selector(correctDocument), keyEquivalent: "").target = self
        let translationHint = panel.launcher.imageTranslationShortcut?.title ?? ""
        menu.addItem(withTitle: "画框翻译…    " + translationHint, action: #selector(translateImage), keyEquivalent: "").target = self
        let lockHint = panel.launcher.lockScreenShortcut?.title ?? ""
        menu.addItem(withTitle: "锁定屏幕    " + lockHint, action: #selector(lockScreen), keyEquivalent: "").target = self
        menu.addItem(withTitle: "卸载应用…", action: #selector(browseUninstall), keyEquivalent: "").target = self
        menu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",").target = self
        let presets = NSMenu()
        menu.addItem(withTitle: "快捷键预设", action: nil, keyEquivalent: "").submenu = presets
        for choice in ["controlOption", "option", "controlCommand", "commandShift"].compactMap(Shortcut.init(rawValue:)) {
            let item = presets.addItem(withTitle: choice.title, action: #selector(choose), keyEquivalent: "")
            item.target = self
            item.representedObject = choice
            item.state = choice == panel.launcher.shortcut ? .on : .off
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 Lumen", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }
}
