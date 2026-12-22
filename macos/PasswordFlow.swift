import AppKit
import Carbon.HIToolbox

@MainActor final class PasswordListCache {
    private var list: (items: [PasswordItem], expires: ContinuousClock.Instant)?
    private var expiry: Task<Void, Never>?
    private(set) var generation = 0

    func clear() {
        generation &+= 1
        expiry?.cancel()
        expiry = nil
        list = nil
    }

    func cached(at now: ContinuousClock.Instant = ContinuousClock.now) -> [PasswordItem]? {
        guard let list else { return nil }
        guard now < list.expires else { clear(); return nil }
        return list.items
    }

    func store(_ items: [PasswordItem], ifCurrent generation: Int) -> Bool {
        guard generation == self.generation else { return false }
        let expires = ContinuousClock.now + .seconds(300)
        list = (items, expires)
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(until: expires, clock: .continuous)
            if !Task.isCancelled { self?.clear() }
        }
        return true
    }
}

@MainActor @Observable final class PasswordFlow {
    private weak var panel: SearchPanel?
    private let client: OnePassword
    let actions = ActionMenu()
    private var items: [PasswordItem] = []
    private var details: [PasswordField]?
    private var itemIndex = 0
    private var openingQuickAccess = false
    private(set) var task: Task<Void, Never>?
    private(set) var error: String?
    private(set) var message = ""
    private(set) var loadStarted = Date.now
    // This limits display time, not the OTP lifetime.
    struct OTPPreview {
        let digits: String
        let deadline = ContinuousClock.now + .seconds(10)
        func value(at now: ContinuousClock.Instant = .now) -> String? { now < deadline ? digits : nil }
    }
    private var otp: OTPPreview?
    @ObservationIgnored private var otpGeneration = 0
    var query = "" { didSet { if query != oldValue { resetSelection() } } }
    var loginFilter: Bool? { didSet { if loginFilter != oldValue { resetSelection() } } }
    var index = 0 { didSet { if index != oldValue { clearOTP(); error = nil } } }
    var revealedOTP: String? { otp?.value() }
    var busy: Bool { task != nil }
    var fields: [String]? { details?.map(\.name) }

    init(panel: SearchPanel, client: OnePassword? = nil) {
        self.panel = panel
        self.client = client ?? OnePassword(accounts: panel.launcher.passwordAccounts)
    }

    var rows: [PasswordItem] {
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        if tokens.isEmpty && loginFilter == nil { return items }
        return items.filter { (loginFilter == nil || $0.login == loginFilter) && $0.matches(tokens) }
    }

    var selected: PasswordItem? {
        let list = rows
        let position = details == nil ? index : itemIndex
        return list.indices.contains(position) ? list[position] : nil
    }

    private func resetSelection() {
        clearOTP()
        index = 0
        error = nil
    }

    func close() {
        task?.cancel()
        task = nil
        clearOTP()
        items = []
        details = nil
        query = ""
        actions.dismiss()
    }

    func back() {
        if details != nil && !busy {
            details = nil
            index = itemIndex
            message = ""
            error = nil
        } else { panel?.back() }
    }

    // The SDK may bring 1Password or the system authentication prompt to the front.
    private var authorizing: Bool {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return id.hasPrefix("com.1password.") || ["com.apple.LocalAuthentication.UIAgent",
            "com.apple.SecurityAgent", "com.apple.CoreServicesUIAgent"].contains(id)
    }

    func checkAuthorizationFocus() {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, let panel, case .passwords(let current) = panel.page, current === self else { return }
            while busy && !panel.isKeyWindow && (openingQuickAccess || authorizing) {
                try? await Task.sleep(for: .milliseconds(150))
            }
            if !panel.isKeyWindow, case .passwords(let current) = panel.page, current === self { panel.dismiss() }
        }
    }

    private func request(_ progress: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        actions.dismiss()
        message = progress
        error = nil
        task = Task {
            defer { task = nil }
            do { try await work() }
            catch {
                guard !Task.isCancelled else { return }
                self.error = (error as? LumenError)?.message ?? "1Password 操作失败，请重试。"
                message = ""
            }
        }
    }

    private func resumeAfterAuthorization() throws {
        try Task.checkCancellation()
        guard let panel, panel.isPresented else { throw CancellationError() }
        if !panel.isKeyWindow {
            guard authorizing || NSApp.isActive else { panel.dismiss(); throw CancellationError() }
            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func refresh(useCache: Bool = false) {
        guard !busy, details == nil, let cache = panel?.launcher.passwordList else { return }
        clearOTP()
        index = 0
        if useCache, let list = cache.cached() {
            items = list
            error = nil
            message = ""
            return
        }
        items = []
        cache.clear()
        let generation = cache.generation
        loadStarted = .now
        request("正在连接 1Password…") { [self] in
            let list = try await client.list { [weak self] index, count in
                guard !Task.isCancelled else { return }
                let account = count > 1 ? "（账号 \(index)/\(count)）" : ""
                self?.message = "正在读取登录和密码条目\(account)…"
            }
            try resumeAfterAuthorization()
            guard cache.store(list, ifCurrent: generation) else { throw CancellationError() }
            items = list
            message = ""
        }
    }

    func cancelLoading() {
        guard busy, items.isEmpty else { return }
        task?.cancel()
        message = ""
        error = "已取消读取 1Password 条目。"
    }

    func performPrimary() {
        if details != nil { copyField(index) }
        else if let item = selected, item.canFill, let panel {
            let unique = items.lazy.filter { $0.title == item.title }.prefix(2).count == 1
            request("正在打开 1Password 快速访问…") { [self] in
                openingQuickAccess = true
                defer { openingQuickAccess = false }
                try await PasswordFill.fill(item, uniqueTitle: unique, in: panel)
                try Task.checkCancellation()
                panel.dismiss(immediately: true)
            }
        } else { copyPassword() }
    }

    func copyPassword() { copy { [client] in try await client.read($0, field: "password") } }
    func copyUsername() {
        copy { [client] item in
            if let username = item.username, !username.isEmpty { return username }
            return try await client.read(item, field: "username")
        }
    }
    func copyOTP() {
        let generation = otpGeneration
        copy { [self] item in
            guard generation == otpGeneration else { throw CancellationError() }
            if let revealedOTP { return revealedOTP }
            return try await client.otp(item)
        }
    }

    private func clearOTP() {
        otpGeneration &+= 1
        otp = nil
    }

    func revealOTP() {
        guard !busy, details == nil, let item = selected, item.login else { return }
        clearOTP()
        let generation = otpGeneration
        request("正在读取动态验证码…") { [self] in
            let value = try await client.otp(item)
            try resumeAfterAuthorization()
            message = ""
            guard generation == otpGeneration, selected?.id == item.id else { return }
            let preview = OTPPreview(digits: value)
            otp = preview
            Task { [weak self, deadline = preview.deadline] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                if self?.otpGeneration == generation { self?.clearOTP() }
            }
        }
    }

    private func copy(_ read: @escaping @MainActor (PasswordItem) async throws -> String) {
        guard let item = selected, let panel else { return }
        let board = panel.launcher.clipboard
        let version = board.pasteboardVersion
        request("正在从 1Password 读取…") { [self] in
            let value = try await read(item)
            try resumeAfterAuthorization()
            guard selected?.id == item.id else { throw CancellationError() }
            guard board.pasteboardVersion == version else { throw LumenError("剪贴板已更新，未覆盖新内容。") }
            try board.copySensitive(value)
            panel.dismiss(restoreFocus: true, immediately: true)
        }
    }

    func showFields() {
        guard let item = selected else { return }
        clearOTP()
        request("正在读取字段名称…") { [self] in
            let list = try await client.fields(item)
            try resumeAfterAuthorization()
            guard selected?.id == item.id else { throw CancellationError() }
            itemIndex = index
            details = list
            index = 0
            message = ""
        }
    }

    func copyField(_ position: Int) {
        guard let details, details.indices.contains(position) else { return }
        let path = details[position].path
        copy { [client] in try await client.read($0, field: path) }
    }

    func openApp() {
        do { try PasswordFill.view(selected); panel?.dismiss(immediately: true) }
        catch { self.error = error.localizedDescription }
    }

    func copyWebsite() { copy(client.website) }

    func showActions() {
        guard let item = selected, !busy, details == nil else { return }
        var list: [ActionMenu.Item] = []
        if item.canFill {
            list.append(.init(title: "打开并填充", icon: "arrow.up.forward", keys: "↵") { [weak self] in self?.performPrimary() })
        }
        list.append(.init(title: "复制密码", icon: "key", keys: "⌥⌘C") { [weak self] in self?.copyPassword() })
        if item.login {
            list.append(.init(title: "复制用户名", icon: "person", keys: "⌃⌘V") { [weak self] in self?.copyUsername() })
            list.append(.init(title: "复制动态验证码", icon: "timer", keys: "⌃⌘C") { [weak self] in self?.copyOTP() })
        }
        if item.host != nil {
            list.append(.init(title: "复制网址", icon: "link") { [weak self] in self?.copyWebsite() })
        }
        list.append(.init(title: "复制其他字段…", icon: "list.bullet") { [weak self] in self?.showFields() })
        list.append(.init(title: "在 1Password 中查看", icon: "lock.shield", startsGroup: true) { [weak self] in self?.openApp() })
        actions.present(item.title, items: list)
    }

    func handle(_ event: NSEvent) -> Bool {
        if actions.isPresented { return actions.handle(event) }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let code = Int(event.keyCode)
        if (flags.isEmpty && code == kVK_Escape) || (flags == .command && code == kVK_ANSI_W) {
            if !event.isARepeat { back() }
            return true
        }
        if busy && !items.isEmpty { return true }
        if flags.isEmpty, code == kVK_UpArrow || code == kVK_DownArrow {
            let count = details?.count ?? rows.count
            if count > 0 { index = (index + count + (code == kVK_UpArrow ? -1 : 1)) % count }
            return true
        }
        if flags.isEmpty, code == kVK_Return || code == kVK_ANSI_KeypadEnter {
            if !event.isARepeat && !busy { performPrimary() }
            return true
        }
        guard details == nil, !event.isARepeat else { return false }
        if flags == .command && code == kVK_ANSI_K { showActions(); return true }
        if flags == .command && code == kVK_ANSI_R { refresh(); return true }
        switch ActionMenu.shortcut(event) {
        case "⌘↵", "⌥⌘C": copyPassword()
        case "⌃⌘V" where selected?.login == true: copyUsername()
        case "⌃⌘C" where selected?.login == true: copyOTP()
        default: return false
        }
        return true
    }
}
