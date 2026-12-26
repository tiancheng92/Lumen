import SwiftUI

@MainActor @Observable final class BilibiliFlow {
    enum Tab: String, CaseIterable { case popular = "热门视频", recommended = "为你推荐" }

    private let store: Store
    private let client: BilibiliClient
    private var nextPage: [Tab: Int] = [.popular: 1, .recommended: 1]
    private var verifiedAccount: (session: String, mid: Int64)?
    private(set) var task: Task<Void, Never>?
    private(set) var tab = Tab.popular
    private(set) var videos: [BilibiliVideo] = []
    private(set) var hasSession: Bool
    private(set) var needsRelogin = false
    private(set) var accountName: String?
    private(set) var qrCode: CGImage?
    private(set) var scanned = false
    var index = 0
    var error: String?
    var selected: BilibiliVideo? { videos.indices.contains(index) ? videos[index] : nil }

    init(store: Store, client: BilibiliClient = BilibiliClient()) {
        self.store = store
        self.client = client
        hasSession = (try? store.get("bilibili_session").isEmpty) == false
    }

    func cancel() {
        task?.cancel()
        task = nil
        qrCode = nil
        scanned = false
    }

    func select(_ selection: Tab) {
        guard selection != tab else { return }
        tab = selection
        videos = []
        index = 0
        refresh()
    }

    func relogin() {
        logout()
        if error == nil { refresh() }
    }

    func refresh() {
        cancel()
        error = nil
        let activeTab = tab
        let page = nextPage[activeTab] ?? 1
        task = Task {
            do {
                try Task.checkCancellation()
                let account = activeTab == .recommended ? try await login() : nil
                let result = try await client.videos(page: page, account: account)
                try Task.checkCancellation()
                videos = result.videos
                nextPage[activeTab] = result.last ? 1 : page + 1
                index = 0
            } catch {
                guard !Task.isCancelled else { return }
                if error is BilibiliLogin.Expired {
                    logout()
                    if self.error == nil { self.error = "B 站登录已失效，请重新扫码。" }
                } else {
                    self.error = (error as? LumenError)?.message ?? "无法获取 B 站视频，请稍后重试。"
                }
            }
            qrCode = nil
            task = nil
        }
    }

    private func login() async throws -> (session: String, mid: Int64) {
        if let verifiedAccount { return verifiedAccount }
        let login = BilibiliLogin(client: client)
        let saved: String?
        do {
            saved = try store.bilibiliSession()
            needsRelogin = false
        } catch {
            needsRelogin = true
            throw error
        }
        let session: String
        if let saved {
            session = saved
        } else {
            session = try await scan(login)
            qrCode = nil
        }
        let user = try await login.verify(session)
        try Task.checkCancellation()
        if saved == nil { try store.saveBilibiliSession(session) }
        hasSession = true
        needsRelogin = false
        accountName = user.name
        let account = (session, user.mid)
        verifiedAccount = account
        return account
    }

    private func scan(_ login: BilibiliLogin) async throws -> String {
        scanned = false
        let challenge = try await login.begin()
        try Task.checkCancellation()
        guard let image = LumenStyle.qrCode(challenge.url) else { throw LumenError("无法显示二维码，请重试。") }
        qrCode = image
        let deadline = ContinuousClock.now + .seconds(180)
        while .now < deadline {
            try await Task.sleep(for: .seconds(2))
            let status = try await login.poll(challenge)
            try Task.checkCancellation()
            switch status {
            case .waiting: break
            case .scanned: scanned = true
            case .authorized(let session): return session
            }
        }
        throw LumenError("二维码已过期，请重新获取。")
    }

    func logout() {
        if tab == .recommended { cancel() }
        do {
            try store.saveBilibiliSession(nil)
            verifiedAccount = nil
            hasSession = false
            needsRelogin = false
            accountName = nil
            nextPage[.recommended] = 1
            if tab == .recommended {
                error = nil
                videos = []
                index = 0
            }
        } catch {
            self.error = "无法清除 B 站登录状态，请重试。"
        }
    }
}
