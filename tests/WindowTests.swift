import AppKit

@MainActor func testWindowManagement() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try Store(directory: directory)
    let manager = try WindowManager(store: store)
    let screen = CGRect(x: -1301, y: -70, width: 1301, height: 951)
    let other = CGRect(x: 0, y: 24, width: 1440, height: 876)
    for area in [screen, other] {
        let hint = WindowHint.placement(CGSize(width: 177, height: 39), in: area)
        precondition(abs(hint.midX - area.midX) <= 0.5 && hint.minY == area.minY + 48)
    }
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
    precondition(Shortcut.carbonFlags([.option, .control, .numericPad, .function]) == Int(Shortcut.standard.modifiers))
    precondition(Shortcut.carbonFlags([.command, .shift]) == Int(Shortcut(rawValue: "commandShift")!.modifiers))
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
    let edge = CGPoint(x: full.maxX, y: full.maxY)
    let neighbor = CGPoint(x: full.maxX + 1440, y: full.maxY)
    precondition(WindowManager.slideSize(from: full, to: rightHalf, edge: neighbor) == .zero)
    precondition(WindowManager.slideSize(from: full, to: quarter, edge: neighbor) == CGSize(width: 0, height: full.height))
    precondition(WindowManager.slideSize(from: full, to: rightHalf.insetBy(dx: 8, dy: 8), edge: edge) == .zero)
    precondition(WindowManager.slideSize(from: left, to: rightHalf, edge: edge) == .zero)
    let interrupted = full.offsetBy(dx: 87, dy: 34)
    precondition(WindowManager.slideSize(from: interrupted, to: full, edge: edge) == full.size)
    precondition(WindowManager.slideSize(from: interrupted, to: quarter, edge: edge) == full.size)
    // Chrome can present either write one refresh late. Both combinations must still cover the pinned edges.
    for tile in [rightHalf, quarter, WindowCommand.bottom.frame(in: full, gap: 0)] {
        for (from, to) in [(full, tile), (tile, full)] {
            let size = WindowManager.slideSize(from: from, to: to, edge: edge)
            for ticks in [17, 34] {
                var last = WindowAccess.slidingFrame(from, minimum: size)
                precondition(last.intersection(full) == from)
                for i in 1...ticks {
                    let visible = WindowManager.interpolate(from: from, to: to, progress: Double(i) / Double(ticks))
                    let current = WindowAccess.slidingFrame(visible, minimum: size)
                    precondition(CGRect(origin: last.origin, size: current.size).intersection(full) == last.intersection(full))
                    precondition(CGRect(origin: current.origin, size: last.size).intersection(full) == visible)
                    last = current
                }
                precondition(last.intersection(full) == to)
            }
        }
    }
    let minimum = CGSize(width: 1040, height: 645)
    precondition(WindowAccess.position(quarter, fitting: minimum, in: full) == CGPoint(x: 760, y: 524))
    precondition(WindowAccess.position(quarter, fitting: quarter.size, in: full) == quarter.origin)
    precondition(WindowAccess.position(destination, fitting: minimum, in: screen) ==
                 CGPoint(x: screen.maxX - minimum.width, y: screen.maxY - minimum.height))
    precondition(WindowAccess.position(quarter, fitting: CGSize(width: 2000, height: 2000), in: full) == full.origin)
    let grow = CGSize(width: quarter.width + 64, height: quarter.height + 32)
    let away = quarter.offsetBy(dx: -10, dy: -8).origin
    for side in [quarter.offsetBy(dx: 0, dy: -80), quarter.offsetBy(dx: -80, dy: 0)] {
        precondition(WindowAccess.growthOrigin(side, size: grow, fixed: away, in: full) == side.origin)
    }
    precondition(WindowAccess.growthOrigin(quarter, size: grow, fixed: away, in: full) == away)
    precondition(WindowAccess.growthOrigin(quarter, size: grow, fixed: quarter.origin, in: full) ==
                 CGPoint(x: quarter.minX - 1, y: quarter.minY))
    let taller = CGSize(width: quarter.width, height: grow.height)
    precondition(WindowAccess.growthOrigin(quarter, size: taller, fixed: quarter.origin, in: full) ==
                 CGPoint(x: quarter.minX, y: quarter.minY - 1))
    let duration = WindowManager.duration(from: left, to: rightHalf)
    precondition(duration == 0.26)
    precondition(WindowManager.duration(from: left, to: left.offsetBy(dx: 300, dy: 0)) == 0.20)
    precondition(WindowManager.duration(from: left, to: left.offsetBy(dx: 4000, dy: 0)) == 0.28)
    precondition(WindowManager.interpolate(from: left, to: rightHalf, progress: 0.25).minX == 150)
    precondition(WindowManager.interpolate(from: left, to: rightHalf, progress: 0.75).minX == 750)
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
    // The window moved right and up between the bounds query and the capture.
    let canvas = CGContext(data: nil, width: 240, height: 192, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    canvas.setFillColor(gray: 0, alpha: 0.2)
    canvas.fill(CGRect(x: 0, y: 0, width: 240, height: 192))
    precondition(WindowSnapshot.croppedWindow(canvas.makeImage()!, margin: 32) == nil)
    canvas.setFillColor(gray: 1, alpha: 1)
    canvas.fill(CGRect(x: 48, y: 40, width: 176, height: 128))
    let face = WindowSnapshot.croppedWindow(canvas.makeImage()!, margin: 32)
    precondition(face?.width == 176 && face?.height == 128)
    canvas.fill(CGRect(x: 0, y: 40, width: 48, height: 128))
    precondition(WindowSnapshot.croppedWindow(canvas.makeImage()!, margin: 32) == nil)

    let moveRight = WindowSpring(from: left, to: rightHalf)
    precondition(moveRight.frame(at: 0) == left && moveRight.frame(at: duration) == rightHalf)
    precondition(moveRight.frame(at: 0.1).minX > rightHalf.minX * 0.6)
    precondition(moveRight.velocity(at: duration) == .zero)
    let turn = WindowSpring(from: moveRight.frame(at: 0.05), to: left, velocity: moveRight.velocity(at: 0.05))
    precondition(turn.velocity(at: 0) == .zero)
    // Retarget a downward slide to the bottom half without disturbing its right edge.
    for hz in [60, 120] {
        let ticks = Int(ceil(moveRight.duration * Double(hz)))
        for scale: CGFloat in [1, 2] {
            let frames = moveRight.keyframes(in: full, scale: scale, ticks: ticks)
            precondition(frames.last == rightHalf.offsetBy(dx: 0, dy: -full.minY))
            precondition(frames.allSatisfy { $0.size == left.size && $0.minY == 0 && ($0.minX * scale).rounded() == $0.minX * scale })
            let resize = WindowSpring(from: screen, to: destination).keyframes(in: screen, scale: scale, ticks: ticks)
            precondition(resize.allSatisfy { $0.maxX == screen.width && $0.maxY == screen.height })
        }
        let down = WindowSpring(from: WindowCommand.topRight.frame(in: full, gap: 0), to: quarter)
        let bottom = WindowCommand.bottom.frame(in: full, gap: 0)
        for time in [1 / Double(hz), 0.05, 0.12] {
            let current = down.frame(at: time)
            let path = WindowSpring(from: current, to: bottom, velocity: down.velocity(at: time))
            precondition(current.size == quarter.size && path.velocity(at: 0)[1] > 0)
            var last = current
            for tick in 1...Int(ceil(path.duration * Double(hz))) {
                let frame = path.frame(at: Double(tick) / Double(hz))
                precondition(abs(frame.maxX - full.maxX) < 1e-8 && frame.minX <= last.minX)
                precondition(frame.minY >= last.minY && frame.maxY >= last.maxY && frame.maxY <= full.maxY + 1e-8)
                last = frame
            }
            precondition(last == bottom)
        }
    }
    try manager.setGaps(window: 8, screen: 16)
    let bounds = screen.insetBy(dx: 16, dy: 16)
    func place(_ command: WindowCommand, _ frame: CGRect) throws -> CGRect {
        try manager.layout(command, frame: frame, screens: [other, screen], resizable: false).target
    }
    let centerX = bounds.minX + ((bounds.width - normal.width) / 2).rounded()
    let centerY = bounds.minY + ((bounds.height - normal.height) / 2).rounded()
    let rightX = bounds.maxX - normal.width, bottomY = bounds.maxY - normal.height
    let placements: [WindowCommand: CGPoint] = [
        .left: CGPoint(x: bounds.minX, y: centerY), .right: CGPoint(x: rightX, y: centerY),
        .top: CGPoint(x: centerX, y: bounds.minY), .bottom: CGPoint(x: centerX, y: bottomY),
        .topLeft: bounds.origin, .topRight: CGPoint(x: rightX, y: bounds.minY),
        .bottomLeft: CGPoint(x: bounds.minX, y: bottomY), .bottomRight: CGPoint(x: rightX, y: bottomY),
        .maximize: CGPoint(x: centerX, y: centerY)
    ]
    for command in commands {
        let target = try place(command, normal)
        let repeated = try place(command, target)
        precondition(target.origin == placements[command] && target.size == normal.size && repeated == target)
    }
    let oversized = CGSize(width: screen.width + 20, height: screen.height + 20)
    let pinned = WindowAccess.aligned(WindowCommand.bottomRight.frame(in: bounds, gap: 8), size: oversized, in: bounds)
    precondition(pinned.origin == bounds.origin && pinned.size == oversized)
    let fractional = CGRect(x: 140, y: 140, width: 423.5, height: 387.5)
    let fixedTarget = try place(.right, fractional)
    for step in 1...20 {
        let tick = WindowManager.interpolate(from: fractional, to: fixedTarget, progress: CGFloat(step) / 20)
        precondition(tick.size == fractional.size)
    }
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
    let fixedRight = try place(.right, normal)
    let fixedAcross = try place(.right, fixedRight)
    precondition(fixedAcross.size == normal.size && fixedAcross.minX == other.minX + 16 && fixedAcross.midY == other.midY)
    let adjacent = try move(.right, from: right)
    precondition(adjacent == WindowCommand.left.frame(in: other.insetBy(dx: 16, dy: 16), gap: 8))
    let above = CGRect(x: -1200, y: -1150, width: 1440, height: 1000)
    let across = try manager.layout(.right, frame: right, screens: [screen, above, other])
    precondition(across.target == adjacent)
    let top = try move(.top, from: normal)
    let up = try manager.layout(.top, frame: top, screens: [screen, above, other])
    precondition(up.target == WindowCommand.bottom.frame(in: above.insetBy(dx: 16, dy: 16), gap: 8))
    let fixedTop = try place(.top, normal)
    let fixedUp = try manager.layout(.top, frame: fixedTop, screens: [screen, above, other], resizable: false).target
    precondition(fixedUp.size == normal.size && fixedUp.maxY == above.maxY - 16 && fixedUp.midX == above.midX)
    try manager.bind(.left, to: nil)
    let restored = try WindowManager(store: Store(directory: directory))
    precondition(restored.shortcuts[.left] == nil && restored.shortcuts.count == 7)
    precondition(restored.cycle == .displays && restored.windowGap == 8 && restored.screenGap == 16)
    print("Window commands, gaps, cycling, display coordinates and shortcut persistence OK")
}
