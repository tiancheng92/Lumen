import AppKit

@MainActor func testWindowManagement() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try Store(directory: directory)
    let manager = try WindowManager(store: store)
    let screen = CGRect(x: -1301, y: -70, width: 1301, height: 951)
    let other = CGRect(x: 0, y: 24, width: 1440, height: 876)
    let normal = CGRect(x: -700, y: 100, width: 500, height: 400)
    let encoded = ChromeBounds.rectangle(normal)
    precondition(encoded?.descriptorType == typeQDRectangle)
    precondition(encoded?.data == [Int16(100), -700, 500, -200].withUnsafeBytes { Data($0) })
    precondition(ChromeBounds.rectangle(normal.offsetBy(dx: 40_000, dy: 0)) == nil)
    precondition(ChromeBounds.rectangle(normal.offsetBy(dx: 0.5, dy: 0)) == nil)
    func move(_ command: WindowCommand, from window: CGRect) throws -> CGRect {
        try manager.layout(command, frame: window, screens: [other, screen]).target
    }
    precondition(manager.windowGap == 0 && manager.screenGap == 0 && manager.cycle == .sizes)
    let commands = WindowCommand.allCases
    let launcher = try store.get("hotkey")
    precondition(Shortcut(rawValue: launcher) == .standard && manager.shortcuts[.maximize] == nil)
    precondition(commands.count == 9 && Set(manager.shortcuts.values.map(\.rawValue)).count == 8)
    precondition(!manager.shortcuts.values.contains(.standard))
    precondition(commands.allSatisfy { $0.hit.windowCommand == $0 && NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) != nil })
    precondition(WindowCommand.matching("窗口管理") == commands && WindowCommand.matching("bottomleft") == [.bottomLeft])
    let maximized = try move(.maximize, from: normal)
    precondition(maximized == screen)
    precondition(Set(commands.map(\.tileIdentifier)).count == commands.count)
    for command in commands {
        let target = try move(command, from: normal)
        precondition(manager.canTileNatively(command, target: target, bounds: screen, from: normal))
    }
    let rightTile = try move(.right, from: normal)
    let unfinished = rightTile.insetBy(dx: -1, dy: 0).intersection(screen)
    precondition(unfinished.minX == rightTile.minX - 1 && unfinished.maxX == rightTile.maxX)
    func nextCheck(_ ms: Int, _ frame: CGRect) -> Duration? {
        WindowManager.nativeCheckDelay(elapsed: .milliseconds(ms), frame: frame, initial: normal, target: rightTile)
    }
    precondition(nextCheck(0, normal) == .milliseconds(200))
    precondition(nextCheck(200, normal) == nil)
    precondition(nextCheck(200, rightTile) == nil)
    precondition(nextCheck(200, unfinished) == .milliseconds(400))
    precondition(nextCheck(600, unfinished) == .milliseconds(16))
    precondition(nextCheck(616, rightTile) == nil)
    precondition(nextCheck(695, unfinished) == .milliseconds(5))
    precondition(nextCheck(700, unfinished) == nil)
    let twoThirds = try move(.right, from: rightTile)
    precondition(!manager.canTileNatively(.right, target: twoThirds, bounds: screen, from: rightTile))
    precondition(!manager.canTileNatively(.right, target: rightTile, bounds: screen, from: other))
    let destination = try move(.bottomRight, from: maximized)
    var previous = maximized
    for step in 0...20 {
        let frame = WindowManager.interpolate(from: maximized, to: destination, progress: CGFloat(step) / 20)
        precondition(frame.maxX == screen.maxX && frame.maxY == screen.maxY)
        precondition(frame.minX >= previous.minX && frame.minY >= previous.minY)
        precondition(frame.contains(destination) && screen.contains(frame))
        if step == 0 { precondition(frame == maximized) }
        if step == 10 { precondition(frame != destination && frame != maximized) }
        previous = frame
    }
    precondition(previous == destination)
    let left = CGRect(x: 0, y: 39, width: 900, height: 1130)
    let rightHalf = left.offsetBy(dx: 900, dy: 0)
    let full = left.union(rightHalf)
    let display = CGSize(width: full.maxX, height: full.maxY)
    let quarter = WindowCommand.bottomRight.frame(in: full, gap: 0)
    precondition(WindowManager.canSlide(from: full, to: rightHalf, display: display))
    precondition(WindowManager.canSlide(from: full, to: quarter, display: display))
    precondition(!WindowManager.canSlide(from: quarter, to: full, display: display))
    precondition(!WindowManager.canSlide(from: left, to: rightHalf, display: display))
    precondition(!WindowManager.canSlide(from: full, to: quarter.insetBy(dx: 16, dy: 16), display: display))
    let dock = CGSize(width: full.maxX, height: full.maxY + 60)
    precondition(!WindowManager.canSlide(from: full, to: quarter, display: dock))
    let minimum = CGSize(width: 1040, height: 645)
    precondition(WindowAccess.position(quarter, fitting: minimum, in: full) == CGPoint(x: 760, y: 524))
    precondition(WindowAccess.position(quarter, fitting: quarter.size, in: full) == quarter.origin)
    precondition(WindowAccess.position(destination, fitting: minimum, in: screen) ==
                 CGPoint(x: screen.maxX - minimum.width, y: screen.maxY - minimum.height))
    precondition(WindowAccess.position(quarter, fitting: CGSize(width: 2000, height: 2000), in: full) == full.origin)
    let duration = WindowManager.duration(from: left, to: rightHalf)
    precondition(duration <= 0.23)
    precondition(WindowManager.duration(from: left, to: left.offsetBy(dx: 300, dy: 0)) < duration)
    precondition(WindowManager.duration(from: left, to: left.offsetBy(dx: 4000, dy: 0)) <= 0.25)
    var lastX = left.minX
    for tick in 1...Int(ceil(duration * 120)) {
        let next = WindowManager.interpolate(from: left, to: rightHalf, progress: Double(tick) / (120 * duration))
        precondition(next.size == left.size && next.minX >= lastX && next.minX - lastX <= 39)
        lastX = next.minX
    }
    precondition(lastX == rightHalf.minX)
    let halfway = WindowManager.interpolate(from: normal, to: destination, progress: 0.5)
    precondition(WindowManager.interpolate(from: halfway, to: screen, progress: 0) == halfway)
    precondition(WindowManager.interpolate(from: halfway, to: screen, progress: 1.1) == screen)
    try manager.setGaps(window: 8, screen: 16)
    let bounds = screen.insetBy(dx: 16, dy: 16)
    let tl = try move(.topLeft, from: normal)
    let tr = try move(.topRight, from: normal)
    let bl = try move(.bottomLeft, from: normal)
    let br = try move(.bottomRight, from: normal)
    precondition(!manager.canTileNatively(.bottomRight, target: br, bounds: bounds, from: normal))
    precondition(tl.origin == bounds.origin && br.maxX == bounds.maxX && br.maxY == bounds.maxY)
    precondition(tr.minX - tl.maxX == 8 && bl.minY - tl.maxY == 8 && tr.minX == br.minX && bl.minY == br.minY)
    for command in [WindowCommand.left, .right, .top, .bottom] {
        let half = try move(command, from: normal)
        let large = try move(command, from: half)
        let small = try move(command, from: large)
        let repeated = try move(command, from: small)
        precondition(large.width * large.height > half.width * half.height && small.width * small.height < half.width * half.height)
        precondition(repeated == half && bounds.contains(half) && bounds.contains(large) && bounds.contains(small))
    }
    try manager.setCycle(.none)
    let right = try move(.right, from: normal)
    let same = try move(.right, from: right)
    precondition(same == right)
    try manager.setCycle(.displays)
    let adjacent = try move(.right, from: right)
    precondition(adjacent == WindowCommand.left.frame(in: other.insetBy(dx: 16, dy: 16), gap: 8))
    let above = CGRect(x: -1200, y: -1150, width: 1440, height: 1000)
    let across = try manager.layout(.right, frame: right, screens: [screen, above, other])
    precondition(across.target == adjacent)
    let top = try move(.top, from: normal)
    let up = try manager.layout(.top, frame: top, screens: [screen, above, other])
    precondition(up.target == WindowCommand.bottom.frame(in: above.insetBy(dx: 16, dy: 16), gap: 8))
    try manager.bind(.left, to: nil)
    let restored = try WindowManager(store: Store(directory: directory))
    precondition(restored.shortcuts[.left] == nil && restored.shortcuts.count == 7)
    precondition(restored.cycle == .displays && restored.windowGap == 8 && restored.screenGap == 16)
    print("Window commands, gaps, cycling, display coordinates and shortcut persistence OK")
}
