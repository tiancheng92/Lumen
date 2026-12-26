import AppKit

// A display can wake while the Mac is still locked or another user is active.
struct SessionActivity {
    static var current: Self { Self(CGSessionCopyCurrentDictionary() as? [String: Any]) }
    static let workspaceEvents = [
        NSWorkspace.willSleepNotification: NSWorkspace.didWakeNotification,
        NSWorkspace.screensDidSleepNotification: NSWorkspace.screensDidWakeNotification,
        NSWorkspace.sessionDidResignActiveNotification: NSWorkspace.sessionDidBecomeActiveNotification
    ]
    static let locked = Notification.Name("com.apple.screenIsLocked")
    static let unlocked = Notification.Name("com.apple.screenIsUnlocked")
    private var waitingFor = Set<Notification.Name>()
    var active: Bool { waitingFor.isEmpty }

    init(_ session: [String: Any]? = nil) {
        // A launch behind the lock screen won't receive the earlier lock notification.
        if session?["CGSSessionScreenIsLocked"] as? Bool == true { waitingFor.insert(Self.unlocked) }
        if session?[kCGSessionOnConsoleKey as String] as? Bool == false {
            waitingFor.insert(NSWorkspace.sessionDidBecomeActiveNotification)
        }
    }

    mutating func update(_ name: Notification.Name) -> Bool {
        if let resume = Self.workspaceEvents[name] {
            waitingFor.insert(resume)
        } else if name == Self.locked {
            waitingFor.insert(Self.unlocked)
        } else {
            waitingFor.remove(name)
        }
        return active
    }
}
