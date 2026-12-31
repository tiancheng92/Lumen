import Foundation

struct WindowSpring {
    // Left, top, right, bottom, in AX coordinates.
    typealias Edges = SIMD4<Double>
    let start: CGRect
    let end: CGRect
    let duration: TimeInterval
    private let delta: Edges
    private let speed: Edges
    private static let rate = 5.4
    private static let tail = exp(-rate)

    init(from start: CGRect, to end: CGRect, velocity: Edges = .zero) {
        self.start = start
        self.end = end
        duration = WindowManager.duration(from: start, to: end)
        delta = Edges(end.minX - start.minX, end.minY - start.minY,
                      end.maxX - start.maxX, end.maxY - start.maxY)
        var speed = velocity * duration
        for i in 0..<4 {
            // Only inherit forward velocity. At critical damping this bound prevents overshoot.
            let d = delta[i]
            speed[i] = speed[i] * d > 0 ? d * min(Self.rate, speed[i] / d) : 0
        }
        if start.width == end.width { speed[2] = speed[0] }
        if start.height == end.height { speed[3] = speed[1] }
        self.speed = speed
    }

    func frame(at time: TimeInterval) -> CGRect {
        guard time > 0 else { return start }
        guard time < duration else { return end }
        let t = time / duration, a = Self.rate, tail = Self.tail
        let decay = exp(-a * t)
        // Normalize the finite spring so the last sample lands exactly on the tile.
        let progress = (1 - (1 + a * t) * decay) / (1 - (1 + a) * tail)
        let step = delta * progress + speed * (t * (decay - tail) / (1 - tail))
        return CGRect(x: start.minX + step[0], y: start.minY + step[1],
                      width: start.width + (step[2] - step[0]), height: start.height + (step[3] - step[1]))
    }

    func velocity(at time: TimeInterval) -> Edges {
        guard time >= 0, time < duration else { return .zero }
        let t = time / duration, a = Self.rate, tail = Self.tail
        let decay = exp(-a * t)
        let rate = a * a * t * decay / (1 - (1 + a) * tail)
        return (delta * rate + speed * (((1 - a * t) * decay - tail) / (1 - tail))) / duration
    }

    func keyframes(in area: CGRect, scale: CGFloat, ticks: Int) -> [CGRect] {
        func pixel(_ x: CGFloat) -> CGFloat { (x * scale).rounded() / scale }
        // Intermediate samples accommodate refresh jitter without interpolating text between pixels.
        let steps = ticks * 4
        return (0..<steps).map { i in
            let t = (Double(i) + 0.5) / (Double(steps) - 0.5)
            let f = frame(at: t * duration).offsetBy(dx: -area.minX, dy: -area.minY)
            let x = pixel(f.minX), y = pixel(f.minY)
            return CGRect(x: x, y: y, width: pixel(f.maxX) - x, height: pixel(f.maxY) - y)
        }
    }
}
