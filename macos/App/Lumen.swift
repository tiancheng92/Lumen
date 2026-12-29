import SwiftUI
import AVFoundation
import Carbon.HIToolbox

@main @MainActor
final class Lumen: NSObject, NSApplicationDelegate {
    private var panel: SearchPanel!
    private var statusItem: NSStatusItem!
    private var settings: SettingsWindow?
    private var assistantPanel: AssistantPanel?
    private var clipboardTimer: Timer?
    private var session = SessionActivity.current
    private var keys: [UInt32: EventHotKeyRef] = [:]
    private var commandKeys: [UInt32: EventHotKeyRef] = [:]
    private var quittingAfterRecording = false
    private var relaunching = false
    private var terminating = false
    private var preparingRecording: Task<Void, Never>?

    static func main() {
        if CommandLine.arguments.dropFirst() == ["--prepare-ocr"] {
            exit(ClipRecognition.prepareTranslation() ? 0 : 1)
        }
        AppRelaunch.waitForParent()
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
            Task.detached(priority: .utility) {
                WallpaperVideoConversion.removeAbandoned()
                WallpaperDownloads.removeAbandoned()
            }
            let launcher = try Launcher(store: store, sessionActive: session.active)
            launcher.refreshApps()
            ScreenshotController.shared.store = store
            panel = SearchPanel(launcher)
            let workspace = NSWorkspace.shared
            workspace.notificationCenter.addObserver(self, selector: #selector(appActivated),
                name: NSWorkspace.didActivateApplicationNotification, object: nil)
            workspace.notificationCenter.addObserver(self, selector: #selector(appTerminated),
                name: NSWorkspace.didTerminateApplicationNotification, object: nil)
            for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
                         NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didTerminateApplicationNotification,
                         NSWorkspace.didMountNotification] {
                workspace.notificationCenter.addObserver(self, selector: #selector(wallpaperEnvironmentChanged), name: name, object: nil)
            }
            NotificationCenter.default.addObserver(self, selector: #selector(wallpaperEnvironmentChanged),
                name: .NSProcessInfoPowerStateDidChange, object: nil)
            for (pause, resume) in SessionActivity.workspaceEvents {
                for name in [pause, resume] {
                    workspace.notificationCenter.addObserver(self, selector: #selector(sessionChanged), name: name, object: nil)
                }
            }
            for name in [SessionActivity.locked, SessionActivity.unlocked] {
                DistributedNotificationCenter.default().addObserver(self, selector: #selector(sessionChanged),
                    name: name, object: nil, suspensionBehavior: .deliverImmediately)
            }
            launcher.rememberWindowTarget(workspace.frontmostApplication)
            launcher.showSettings = { [weak self] in self?.openSettings($0) }
            ScreenshotController.shared.translationSettings = { [weak self] in self?.openSettings(.translation) }
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = statusItem.button {
                button.target = self
                button.action = #selector(statusClick)
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
                updateStatusItem()
            }
            launcher.toggleAssistant = { [weak self] in self?.toggleAssistant() }
            launcher.showClipboard = { [weak self] in self?.toggleClipboard() }
            launcher.lockScreen = { [weak self] in self?.lockScreen() }
            launcher.restartApp = { [weak self] in self?.restartApp() }
            launcher.quitApp = { [weak self] in self?.quitApp() }
            launcher.toggleRecording = { [weak self] in self?.toggleRecording() }
            launcher.toggleScreenAnnotate = { [weak self] target in self?.toggleScreenAnnotate(returningTo: target) }
            launcher.registerCommandHotkey = { [weak self] choice, hit, commit in
                try self?.registerCommand(choice, for: hit, commit: commit)
            }
            launcher.onCommandHotkey = { [weak self] in self?.triggerCommandHotkey($0) }
            ScreenshotController.shared.startRecording = { [weak self] in self?.startRecording($0, target: $1, audio: $2, showKeys: $3) }
            launcher.takeScreenshot = { [weak launcher] mode in
                guard !ScreenshotController.shared.isActive else { return }
                launcher?.assistant.abort(reason: .closed)
                let target = launcher?.panel?.focusReturnTarget
                // Close the menu or launcher before capturing, without activating another app in between.
                DispatchQueue.main.async { ScreenshotController.shared.start(mode, returningTo: target) }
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
            launcher.music.attachLyricsOverlay()
            launcher.music.attachSystemMedia()
            if session.active {
                launcher.keyDisplay.resume()
                if !Self.launchedAtLogin && !CommandLine.arguments.contains("--background") { launcher.show() }
                launcher.appSwitcher.updateTap()
                launcher.music.restoreAccountIfNeeded()
            }
            launcher.widgets.checkStartupAccess(active: session.active)
            launcher.attendance.setActive(session.active)
            launcher.wallpapers.setActive(session.active)
            NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(clockChanged),
                name: .NSSystemClockDidChange, object: nil)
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
                    if id.id == AssistantGuard.interruptID {
                        delegate.assistantPanel?.interrupt()
                        return
                    }
                    if id.id == LauncherKey.lockScreen.rawValue {
                        delegate.lockScreen()
                        return
                    }
                    if id.id == LauncherKey.recording.rawValue {
                        delegate.panel.launcher.toggleRecording()
                        return
                    }
                    if let mode = LauncherKey(rawValue: id.id)?.captureMode {
                        if ScreenshotController.shared.isActive { ScreenshotController.shared.cancel() }
                        else { delegate.panel.launcher.takeScreenshot(mode) }
                        return
                    }
                    guard !ScreenshotController.shared.isActive else { return }
                    switch id.id {
                    case LauncherKey.assistant.rawValue: delegate.toggleAssistant()
                    case LauncherKey.search.rawValue: delegate.toggle()
                    case LauncherKey.clipboard.rawValue: delegate.toggleClipboard()
                    default:
                        if let command = WindowCommand.allCases.first(where: { $0.hotKeyID == id.id }) {
                            delegate.panel.launcher.arrange(command)
                        } else if let commandHit = CommandCatalog.hit(forHotKeyID: id.id) {
                            delegate.triggerCommandHotkey(commandHit)
                        } else {
                            delegate.panel.launcher.appShortcuts.trigger(id: id.id)
                        }
                    }
                }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
            guard result == noErr else { throw LumenError("系统未能注册全局快捷键") }
            try launcher.restoreShortcuts(
                { try register($0, for: $1, startup: true) },
                restoreCommands: { try self.registerCommand($0, for: $1, startup: true) }
            )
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
        clipboardTimer?.tolerance = min(interval * 0.4, 0.5)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let launcher = panel?.launcher else { return .terminateNow }
        if terminating { return .terminateLater }
        terminating = true
        prepareForTermination()
        clipboardTimer?.invalidate()
        launcher.clipboard.sessionActive = false
        if let recording = launcher.recording {
            quittingAfterRecording = true
            recording.stop()
            return .terminateLater
        }
        guard launcher.clipboard.pending != nil || relaunching else { return .terminateNow }
        Task { await finishTermination(sender: sender) }
        return .terminateLater
    }

    private func finishTermination(sender: NSApplication) async {
        if let launcher = panel?.launcher {
            await launcher.clipboard.finishWrites()
        }
        if relaunching {
            do {
                try await AppRelaunch.launchReplacement()
            } catch {
                relaunching = false
                quittingAfterRecording = false
                terminating = false
                if let launcher = panel?.launcher {
                    launcher.clipboard.sessionActive = session.active
                    monitorClipboard()
                }
                sender.reply(toApplicationShouldTerminate: false)
                NSAlert(error: error).runModal()
                return
            }
        }
        sender.reply(toApplicationShouldTerminate: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        panel?.launcher.assistant.abort(reason: .appTerminating)
        clipboardTimer?.invalidate()
        for key in keys.values { UnregisterEventHotKey(key) }
        keys.removeAll()
        for key in commandKeys.values { UnregisterEventHotKey(key) }
        commandKeys.removeAll()
        panel?.launcher.widgets.checkStartupAccess(active: false)
        panel?.launcher.attendance.setActive(false)
        panel?.launcher.wallpapers.terminate()
        panel?.launcher.clipboard.clearSensitive()
        panel?.launcher.music.disconnectAccount(clearSavedSession: false)
        panel?.launcher.music.teardownSystemMedia()
        panel?.launcher.keyDisplay.suspend()
        panel?.launcher.appSwitcher.stop()
        panel?.launcher.windows.stopAnimation()
        if ScreenAnnotateController.shared.isActive { ScreenAnnotateController.shared.stop() }
    }

    private func prepareForTermination() {
        panel?.launcher.assistant.abort(reason: .appTerminating)
        preparingRecording?.cancel()
        if ScreenshotController.shared.isActive { ScreenshotController.shared.cancel() }
        if ScreenAnnotateController.shared.isActive { ScreenAnnotateController.shared.stop() }
        panel?.dismiss(immediately: true)
        settings?.close()
    }

    @objc private func restartApp() {
        guard !relaunching && !terminating else { return }
        relaunching = true
        prepareForTermination()
        NSApp.terminate(nil)
    }

    @objc private func quitApp() {
        guard !terminating else { return }
        relaunching = false
        prepareForTermination()
        NSApp.terminate(nil)
    }

    @objc private func appActivated(_ notification: Notification) {
        panel.launcher.keyDisplay.clear()
        panel.launcher.clipboard.poll()
        panel.launcher.wallpapers.environmentChanged()
        panel.launcher.rememberWindowTarget(notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if session.active, !ScreenshotController.shared.isActive, settings?.isKeyWindow != true { panel?.launcher.show() }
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
        if settings == nil {
            settings = SettingsWindow(launcher: panel.launcher) { [unowned self] in try register($0, for: $1) }
        }
        settings?.show(page)
    }

    @objc private func toggleAssistant() {
        guard session.active, !terminating, !ScreenshotController.shared.isActive else { return }
        let assistant = panel.launcher.assistant
        if assistant.state != .idle { assistant.abort(reason: .closed); return }
        guard assistant.config.enabled else { openSettings(.assistant); return }
        if assistantPanel == nil { assistantPanel = AssistantPanel(launcher: panel.launcher) }
        assistantPanel?.showAssistant()
    }

    @objc private func toggleClipboard() { panel.toggleClipboard() }

    @objc private func capture() { panel.launcher.takeScreenshot(.screenshot) }

    @objc private func toggleKeyDisplay() {
        let display = panel.launcher.keyDisplay
        do { try display.setEnabled(!display.enabled) }
        catch { NSAlert(error: error).runModal() }
    }

    @objc private func toggleScreenAnnotateFromMenu() {
        toggleScreenAnnotate(returningTo: nil)
    }

    private func toggleScreenAnnotate(returningTo target: NSRunningApplication? = nil) {
        DispatchQueue.main.async { ScreenAnnotateController.shared.toggle(returningTo: target) }
    }

    @objc private func toggleMusicLyrics() {
        panel.launcher.music.toggleLyrics()
    }

    @objc private func toggleRecording(_ item: NSMenuItem? = nil) {
        if let preparingRecording { preparingRecording.cancel(); return }
        let launcher = panel.launcher
        // The recording may have ended while the status menu was open.
        if let item, (item.representedObject as? ScreenRecording) !== launcher.recording { return }
        if let recording = launcher.recording {
            recording.stop(reveal: true)
            updateStatusItem()
            return
        }
        if ScreenshotController.shared.mode == .recording { ScreenshotController.shared.cancel() }
        else { launcher.takeScreenshot(.recording) }
    }

    private func startRecording(_ source: CaptureSource, target: ScreenRecording.Target, audio: RecordingAudio, showKeys: Bool) {
        let launcher = panel.launcher
        guard launcher.recording == nil, !terminating, !quittingAfterRecording, preparingRecording == nil else { return }
        preparingRecording = Task { [self] in
            defer { preparingRecording = nil }
            if audio.microphone && AVCaptureDevice.authorizationStatus(for: .audio) != .authorized,
               !(await AVCaptureDevice.requestAccess(for: .audio)) {
                guard !Task.isCancelled, !terminating else { return }
                let alert = NSAlert()
                alert.messageText = "未获麦克风权限，录屏未开始"
                alert.informativeText = "请在系统设置中允许 Lumen 使用麦克风，或关闭录屏工具条的麦克风后重试。"
                alert.addButton(withTitle: "打开系统设置")
                alert.addButton(withTitle: "取消")
                if alert.runModal() == .alertFirstButtonReturn,
                   let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
                return
            }
            guard !Task.isCancelled, !terminating else { return }
            do {
                let overlay = try launcher.keyDisplay.beginRecording(on: source.screen, target: target, showKeys: showKeys)
                try Task.checkCancellation()
                launcher.recording = try ScreenRecording(source: source, target: target, audio: audio, overlay: overlay) { [weak self] result in
                    guard let self else { return }
                    let reveal = launcher.recording?.revealOnFinish == true
                    launcher.recording = nil
                    launcher.keyDisplay.endRecording()
                    self.updateStatusItem()
                    switch result {
                    case .success(let url):
                        if reveal && !self.quittingAfterRecording { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    case .failure(let error):
                        LumenLog.recording.error("Recording failed, code \((error as NSError).code)")
                        NSAlert(error: error).runModal()
                    }
                    if self.quittingAfterRecording {
                        Task { await self.finishTermination(sender: NSApp) }
                    }
                }
                updateStatusItem()
            } catch {
                launcher.keyDisplay.endRecording()
                if !Task.isCancelled {
                    LumenLog.recording.error("Recording start failed, code \((error as NSError).code)")
                    NSAlert(error: error).runModal()
                }
            }
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let launcher = panel.launcher
        if let recording = launcher.recording {
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "正在录屏")
            button.setAccessibilityLabel(recording.isStopping ? "Lumen · 正在保存录屏" : "Lumen · 正在录屏")
            button.contentTintColor = .systemRed
            let shortcut = launcher.binding(for: .recording).map { "或按 \($0.title)" } ?? ""
            button.toolTip = recording.isStopping ? "正在保存录屏…" : "正在录屏，右键选择「停止录屏」\(shortcut)"
        } else {
            button.image = LumenMark.template()
            button.setAccessibilityLabel("Lumen · 流光一闪")
            button.contentTintColor = nil
            button.toolTip = "Lumen · 流光一闪  \(launcher.binding(for: .search)?.title ?? "")\n单击切换搜索窗口，右键打开菜单"
        }
    }

    @objc private func wallpaperEnvironmentChanged(_ notification: Notification) {
        panel?.launcher.wallpapers.environmentChanged(mounted: notification.name == NSWorkspace.didMountNotification)
    }

    @objc private func displaysChanged() {
        panel?.launcher.wallpapers.refreshDisplays()
    }

    @objc private func clockChanged() {
        panel.launcher.attendance.check()
    }

    @objc private func sessionChanged(_ notification: Notification) {
        let active = session.update(notification.name)
        if !active { panel.launcher.assistant.abort(reason: .sessionInactive) }
        guard !terminating else { return }
        if notification.name == SessionActivity.locked || notification.name == SessionActivity.unlocked {
            panel.launcher.wallpapers.output.session(locked: notification.name == SessionActivity.locked)
        }
        let brief = notification.name == SessionActivity.locked || notification.name == NSWorkspace.screensDidSleepNotification
        if !active && !brief && (notification.name == NSWorkspace.willSleepNotification ||
                                notification.name == NSWorkspace.sessionDidResignActiveNotification) {
            panel.launcher.wallpapers.setActive(false)
        } else if active != panel.launcher.clipboard.sessionActive {
            panel.launcher.wallpapers.setActive(active, brief: brief)
        }
        guard active != panel.launcher.clipboard.sessionActive else { return }
        panel.launcher.clipboard.sessionActive = active
        panel.launcher.attendance.setActive(active)
        panel.launcher.widgets.checkStartupAccess(active: active)
        if active {
            panel.launcher.keyDisplay.resume()
            panel.launcher.appSwitcher.updateTap()
            panel.launcher.music.restoreAccountIfNeeded()
            return
        }
        panel.launcher.keyDisplay.suspend()
        panel.launcher.music.suspend()
        panel.launcher.appSwitcher.stop()
        clearPasswords()
        preparingRecording?.cancel()
        if ScreenshotController.shared.mode == .recording { ScreenshotController.shared.cancel() }
        if ScreenAnnotateController.shared.isActive { ScreenAnnotateController.shared.stop() }
        panel.launcher.recording?.stop()
    }

    @objc private func translateImage() { panel.launcher.takeScreenshot(.translation) }

    @objc private func recognizeImage() { panel.launcher.takeScreenshot(.ocr) }

    @objc private func correctDocument() { panel.launcher.takeScreenshot(.document) }

    @objc private func appTerminated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if panel.launcher.recording?.applicationPID == app.processIdentifier { panel.launcher.recording?.stop() }
        if app.bundleIdentifier == PasswordFill.bundle { clearPasswords() }
    }

    private func clearPasswords() {
        panel.launcher.passwordList.clear()
        Task { await PasswordSDK.shared.close() }
        panel.launcher.clipboard.clearSensitive()
        if panel.passwordFlow != nil { panel.dismiss(immediately: true) }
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

    private func triggerCommandHotkey(_ hit: Hit) {
        guard !ScreenshotController.shared.isActive else { return }
        if hit == .screenAnnotate { toggleScreenAnnotate(); return }
        if hit == .keyDisplay { toggleKeyDisplay(); return }
        if hit == .switchApps { panel.launcher.appSwitcher.show(); return }
        if hit == .restartLumen { restartApp(); return }
        if hit == .quitLumen { quitApp(); return }
        if hit == .google {
            if panel.searchVisible && panel.launcher.inlineCommand?.hit == .google {
                panel.makeKeyAndOrderFront(nil)
                panel.launcher.focusField()
                return
            }
            panel.present(nil)
            guard panel.searchVisible else { return }
            let cmd = panel.launcher.primaryInlineTrigger(for: .google) ?? "gs"
            panel.launcher.beginInline(.google, command: cmd)
            return
        }
        panel.launcher.openCommand(hit)
    }

    private func registerCommand(_ choice: Shortcut?, for hit: Hit,
                                 startup: Bool = false, commit: () throws -> Void = {}) throws {
        guard let id = CommandCatalog.hotKeyID(for: hit) else {
            throw LumenError("此命令不支持独立快捷键。")
        }
        let launcher = panel.launcher
        guard let choice else {
            try commit()
            if let old = commandKeys.removeValue(forKey: id) { UnregisterEventHotKey(old) }
            launcher.commandHotkeys[hit.path] = nil
            return
        }
        if case .registered(let existing) = launcher.commandHotkeys[hit.path], existing == choice {
            try commit()
            return
        }
        if let owner = launcher.shortcutOwner(for: choice, excludingCommand: hit.path, registeredOnly: startup) {
            throw LumenError("\(choice.title) 已被「\(owner)」占用。")
        }
        let newKey = try choice.register(id: id)
        do {
            try commit()
        } catch {
            UnregisterEventHotKey(newKey)
            throw error
        }
        if let previous = commandKeys.updateValue(newKey, forKey: id) { UnregisterEventHotKey(previous) }
        launcher.commandHotkeys[hit.path] = .registered(choice)
    }

    private func register(_ choice: Shortcut?, for action: LauncherKey = .search, startup: Bool = false) throws {
        let launcher = panel.launcher
        let id = action.rawValue
        guard let choice else {
            guard action != .search else { throw LumenError("搜索快捷键不能清除。") }
            if action != .assistant || launcher.assistant.config.enabled { try launcher.store.set(action.setting, "") }
            if let old = keys.removeValue(forKey: id) { UnregisterEventHotKey(old) }
            launcher.hotkeys[action] = nil
            if action == .recording { updateStatusItem() }
            return
        }
        if action == .assistant && !launcher.assistant.config.enabled { throw LumenError("请先在设置中启用桌面助手。") }
        guard choice != launcher.binding(for: action) else { return }
        if let owner = launcher.shortcutOwner(for: choice, excludingAction: action, registeredOnly: startup) {
            throw LumenError("\(choice.title) 已被「\(owner)」占用。")
        }
        let newKey = try choice.register(id: id)
        do {
            if !startup { try launcher.store.set(action.setting, choice.rawValue) }
        } catch {
            UnregisterEventHotKey(newKey)
            throw error
        }
        if let previous = keys.updateValue(newKey, forKey: id) { UnregisterEventHotKey(previous) }
        launcher.hotkeys[action] = .registered(choice)
        if action == .search || action == .recording { updateStatusItem() }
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
        func menuTitle(_ title: String, _ shortcut: Shortcut?) -> String {
            shortcut.map { title + "    " + $0.title } ?? title
        }
        menu.addItem(withTitle: menuTitle("桌面助手", panel.launcher.binding(for: .assistant)), action: #selector(toggleAssistant), keyEquivalent: "").target = self
        menu.addItem(withTitle: menuTitle("剪贴板历史", panel.launcher.binding(for: .clipboard)), action: #selector(toggleClipboard), keyEquivalent: "").target = self
        menu.addItem(withTitle: menuTitle("截图…", panel.launcher.binding(for: .capture)), action: #selector(capture), keyEquivalent: "").target = self
        let recordingItem = menu.addItem(withTitle: menuTitle(panel.launcher.recordingAction, panel.launcher.binding(for: .recording)),
            action: panel.launcher.recording?.isStopping == true ? nil : #selector(toggleRecording), keyEquivalent: "")
        recordingItem.target = self
        recordingItem.representedObject = panel.launcher.recording
        let keyDisplay = menu.addItem(withTitle: menuTitle("桌面按键显示", panel.launcher.commandShortcut(for: .keyDisplay)), action: #selector(toggleKeyDisplay), keyEquivalent: "")
        keyDisplay.target = self
        keyDisplay.state = panel.launcher.keyDisplay.enabled ? .on : .off
        let screenAnnotate = menu.addItem(withTitle: menuTitle("桌面画笔", panel.launcher.commandShortcut(for: .screenAnnotate)), action: #selector(toggleScreenAnnotateFromMenu), keyEquivalent: "")
        screenAnnotate.target = self
        screenAnnotate.state = ScreenAnnotateController.shared.isActive ? .on : .off
        let musicLyrics = menu.addItem(withTitle: "桌面歌词字幕", action: #selector(toggleMusicLyrics), keyEquivalent: "")
        musicLyrics.target = self
        musicLyrics.state = panel.launcher.music.lyricsEnabled ? .on : .off
        menu.addItem(withTitle: menuTitle(Hit.ocr.title + "…", panel.launcher.binding(for: .ocr)), action: #selector(recognizeImage), keyEquivalent: "").target = self
        menu.addItem(withTitle: menuTitle(Hit.document.title + "…", panel.launcher.binding(for: .document)), action: #selector(correctDocument), keyEquivalent: "").target = self
        menu.addItem(withTitle: menuTitle("画框翻译…", panel.launcher.binding(for: .imageTranslation)), action: #selector(translateImage), keyEquivalent: "").target = self
        menu.addItem(withTitle: menuTitle("锁定屏幕", panel.launcher.binding(for: .lockScreen)), action: #selector(lockScreen), keyEquivalent: "").target = self
        menu.addItem(withTitle: menuTitle("卸载应用…", panel.launcher.commandShortcut(for: .uninstall)), action: #selector(browseUninstall), keyEquivalent: "").target = self
        menu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",").target = self
        let presets = NSMenu()
        menu.addItem(withTitle: "搜索快捷键预设", action: nil, keyEquivalent: "").submenu = presets
        for choice in ["controlOption", "option", "controlCommand", "commandShift"].compactMap(Shortcut.init(rawValue:)) {
            let item = presets.addItem(withTitle: choice.title, action: #selector(choose), keyEquivalent: "")
            item.target = self
            item.representedObject = choice
            item.state = choice == panel.launcher.binding(for: .search) ? .on : .off
        }
        menu.addItem(.separator())
        let restartItem = menu.addItem(withTitle: "重启 Lumen", action: #selector(restartApp), keyEquivalent: "")
        restartItem.target = self
        restartItem.isEnabled = !relaunching && !terminating
        let quitItem = menu.addItem(withTitle: "退出 Lumen", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        quitItem.isEnabled = !quittingAfterRecording
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }
}
