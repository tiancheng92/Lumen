import AppKit

enum AppRelaunch {
    static let flag = "--relaunch"

    static func parentPID(in arguments: [String] = CommandLine.arguments) -> pid_t? {
        guard let index = arguments.dropFirst().firstIndex(of: flag),
              arguments.indices.contains(index + 1),
              let pid = pid_t(arguments[index + 1]),
              pid > 0, pid != getpid() else { return nil }
        return pid
    }

    static func waitForParent(arguments: [String] = CommandLine.arguments, timeout: TimeInterval = 5) {
        guard let pid = parentPID(in: arguments) else { return }
        let kq = kqueue()
        guard kq >= 0 else { return }
        defer { close(kq) }
        var change = kevent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        // Register first: ESRCH means the previous instance has already exited.
        guard kevent(kq, &change, 1, nil, 0, nil) == 0 else { return }
        let deadline = ContinuousClock.now + .milliseconds(Int(max(0, timeout) * 1000))
        while true {
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { return }
            let components = remaining.components
            var spec = timespec(
                tv_sec: Int(max(0, components.seconds)),
                tv_nsec: Int(max(0, components.attoseconds / 1_000_000_000))
            )
            var event = kevent()
            let count = kevent(kq, nil, 0, &event, 1, &spec)
            if count < 0 {
                if errno == EINTR { continue }
                return
            }
            return
        }
    }

    @MainActor
    static func launchReplacement(bundleURL: URL = Bundle.main.bundleURL,
                                  parentPID: pid_t = getpid()) async throws {
        guard bundleURL.pathExtension == "app" else {
            throw LumenError("当前未从应用包运行，无法自动重启。")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = false
        config.arguments = [flag, String(parentPID)]
        _ = try await NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
    }
}
