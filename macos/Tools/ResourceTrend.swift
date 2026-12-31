import SwiftUI

struct ResourceTrend: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let metric: ResourceMetric
    let system: Bool
    let compact: Bool
    let value: Double
    let history: ResourceHistory
    let baseline: Double?
    let average: Double

    private var tint: Color {
        switch metric {
        case .cpu: .blue
        case .fastCPU: .indigo
        case .otherCPU: .cyan
        case .gpu: .green
        case .memory: .purple
        case .power: .orange
        case .download: .teal
        case .upload: .indigo
        default: .pink
        }
    }

    private var title: String {
        guard system else { return metric.title }
        switch metric {
        case .cpu: return "整机 CPU"
        case .fastCPU, .otherCPU:
            guard let cores = ResourceCores.current else { return metric.title }
            let count = cores.fast.count { $0 == (metric == .fastCPU) }
            return "\(metric.title) ×\(count)"
        case .gpu: return "整机 GPU"
        case .memory: return "已用内存"
        case .power: return "进程 CPU 功率"
        default: return metric.title
        }
    }

    private func rollingReading(_ reading: String) -> some View {
        let previous = history.points.dropLast().last
        let oldValue = previous?.value(metric) ?? .nan
        let time = history.points.last?.time ?? 0
        let interval = time - (previous?.time ?? time)
        let roll = !reduceMotion && interval > 0 && interval < ResourceHistory.maxGap && oldValue.isFinite
        let up = value >= oldValue
        return GeometryReader { area in
            ResourceTicker(reading: reading, animated: roll, rising: up, size: area.size)
        }
        .frame(height: compact ? 20 : 24)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: reading))
    }

    private func format(_ number: Double) -> String { metric.format(number, system: system) }

    var body: some View {
        let peak = history.points.lazy.map { $0.value(metric) }.filter(\.isFinite).max() ?? .nan
        let label = baseline.map { start in
            var before = format(start)
            let after = format(average)
            if compact, let unit = before.firstIndex(of: " "), after.hasSuffix(before[unit...]) {
                before.removeSubrange(unit...)
            }
            return before + " → " + after
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(LumenStyle.secondary)
            }
            rollingReading(format(value))
            GeometryReader { area in
                ResourcePlot(line: ResourceLine(points: history.points, metric: metric, peak: peak, width: area.size.width),
                             size: area.size, tint: tint, animated: !reduceMotion)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }.frame(height: 26)
            Text(verbatim: label ?? "峰值 " + format(peak))
                .font(.system(size: 11)).foregroundStyle(LumenStyle.secondary).monospacedDigit()
        }.lineLimit(1).minimumScaleFactor(0.72).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, compact ? 8 : 12).padding(.vertical, 10)
            .background(tint.opacity(0.045), in: LumenStyle.card).lumenCard()
            .accessibilityElement(children: .combine)
            .help("\(title) · 近 60 秒均值 \(format(average)) · 近 1 小时峰值 \(format(peak))")
    }
}

// Give Core Animation two matching paths once per sample, even on a 120 Hz display.
private struct ResourcePlot: NSViewRepresentable {
    let line: ResourceLine
    let size: CGSize
    let tint: Color
    let animated: Bool

    final class Plot: NSView {
        let stroke = CAShapeLayer()
        let wash = CAGradientLayer()
        let area = CAShapeLayer()
        let tip = CAShapeLayer()
        var time: TimeInterval?
        var peak = 0.0
        override var isFlipped: Bool { true }
    }

    func makeNSView(context: Context) -> Plot {
        let view = Plot()
        view.stroke.fillColor = nil
        view.stroke.lineWidth = 1.55
        view.stroke.lineCap = .round
        view.stroke.lineJoin = .round
        view.tip.path = CGPath(ellipseIn: CGRect(x: -3, y: -3, width: 6, height: 6), transform: nil)
        view.tip.lineWidth = 2
        view.wash.mask = view.area
        view.layer = CALayer()
        view.wantsLayer = true
        view.layer?.sublayers = [view.wash, view.stroke, view.tip]
        return view
    }

    func updateNSView(_ view: Plot, context: Context) {
        let rect = CGRect(origin: .zero, size: size)
        let next = line.paths(in: rect)
        let color = NSColor(tint)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.stroke.frame = rect
        view.wash.frame = rect
        view.area.frame = rect
        view.stroke.strokeColor = color.cgColor
        view.wash.colors = [0.28, 0.015].map { color.withAlphaComponent($0).cgColor }
        view.stroke.path = next.stroke.cgPath
        view.area.path = next.area.cgPath
        view.tip.fillColor = color.cgColor
        view.tip.strokeColor = color.withAlphaComponent(0.25).cgColor
        view.tip.isHidden = next.tip == nil
        view.tip.position = next.tip ?? .zero
        if animated, line.connected, view.time == line.previous, line.peak > 0 || view.peak > 0 {
            let old = line.paths(in: rect, from: view.peak)
            func move(_ layer: CALayer, _ key: String, from: Any) {
                let animation = CABasicAnimation(keyPath: key)
                animation.fromValue = from
                animation.duration = 0.32
                animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.28, 0.02, 0.21, 1)
                animation.matchRefreshRate(of: view.window?.screen)
                layer.add(animation, forKey: key)
            }
            move(view.stroke, "path", from: old.stroke.cgPath)
            move(view.area, "path", from: old.area.cgPath)
            if let tip = old.tip, tip != next.tip {
                move(view.tip, "position", from: tip)
                move(view.tip, "transform.scale", from: 1.45)
            }
        } else if !animated || view.time != line.end {
            view.stroke.removeAllAnimations()
            view.area.removeAllAnimations()
            view.tip.removeAllAnimations()
        }
        CATransaction.commit()
        view.time = line.end
        view.peak = line.peak
    }
}

struct ResourceLine {
    private let runs: [[CGPoint]]
    private let start: TimeInterval
    let end: TimeInterval
    let peak: Double
    private var hasLatest: Bool { runs.last?.last?.x == CGFloat(end) }
    var previous: TimeInterval? {
        guard hasLatest, let run = runs.last, run.count >= 2 else { return nil }
        return TimeInterval(run[run.count - 2].x)
    }
    var connected: Bool { previous != nil }

    init(points: [ResourcePoint], metric: ResourceMetric, peak: Double, width: CGFloat) {
        start = points.first?.time ?? 0
        end = points.last?.time ?? 0
        self.peak = peak.isFinite ? peak : 0
        // Bin once per reading, preserving both extremes and the last segment for interpolation.
        let step = max(1, width - 4) / max(10, end - start)
        var runs: [[CGPoint]] = [], run: [CGPoint] = []
        var low = CGPoint.zero, high = CGPoint.zero
        var previous: TimeInterval?
        var column: CGFloat = 0
        func flush() {
            guard previous != nil else { return }
            run.append(low.x < high.x ? low : high)
            if low != high { run.append(low.x < high.x ? high : low) }
        }
        for (i, sample) in points.enumerated() {
            let p = CGPoint(x: sample.time, y: sample.value(metric))
            let gap = previous.map { p.x - $0 >= ResourceHistory.maxGap } ?? false
            if !p.y.isFinite || gap {
                flush()
                if !run.isEmpty { runs.append(run); run = [] }
                previous = nil
                if !p.y.isFinite { continue }
            }
            let x = floor((p.x - end) * step)
            if previous != nil, x == column, i < points.count - 2 {
                if p.y < low.y { low = p }
                if p.y > high.y { high = p }
            } else {
                flush()
                column = x
                low = p
                high = p
            }
            previous = p.x
        }
        flush()
        if !run.isEmpty { runs.append(run) }
        self.runs = runs
    }

    func paths(in rect: CGRect, from oldPeak: Double? = nil) -> (stroke: Path, area: Path, tip: CGPoint?) {
        var stroke = Path(), area = Path()
        var tip: CGPoint?
        let end = oldPeak != nil ? previous ?? self.end : self.end
        let span = max(10, end - start)
        let scale = max(oldPeak ?? peak, 0.000001)
        func project(_ p: CGPoint) -> CGPoint {
            CGPoint(x: 2 + (1 - (end - p.x) / span) * (rect.width - 4),
                    y: 2 + (1 - min(1, p.y / scale)) * (rect.height - 4))
        }
        for run in runs {
            guard var a = run.first, a.x <= end else { continue }
            let origin = project(a)
            var path = Path()
            path.move(to: origin)
            var slope: CGFloat = 0
            for i in run.indices.dropFirst() {
                var b = run[i]
                let left = (b.y - a.y) / (b.x - a.x)
                var next: CGFloat = 0
                if b.x > end {
                    b = a
                } else if i + 1 < run.count && b.x < end {
                    let c = run[i + 1]
                    let right = (c.y - b.y) / (c.x - b.x)
                    // The harmonic mean keeps the tangent continuous and flat at extrema.
                    if left * right > 0 { next = 2 * left * right / (left + right) }
                }
                let d = (b.x - a.x) / 3
                path.addCurve(to: project(b), control1: project(CGPoint(x: a.x + d, y: a.y + d * slope)),
                              control2: project(CGPoint(x: b.x - d, y: b.y - d * next)))
                a = b
                slope = next
            }
            let last = project(a)
            stroke.addPath(path)
            if run.count > 1 {
                path.addLine(to: CGPoint(x: last.x, y: rect.height))
                path.addLine(to: CGPoint(x: origin.x, y: rect.height))
                path.closeSubpath()
                area.addPath(path)
            }
            if hasLatest, a.x == end { tip = last }
        }
        return (stroke, area, tip)
    }
}

// Index by decimal place so the ones column survives 9.9 → 10.0.
struct ResourceDigits {
    private let digits: [Character]
    let places: Range<Int>
    let unit: String

    init(_ reading: String) {
        digits = Array(reading.prefix { $0.isNumber || $0 == "." })
        let point = digits.firstIndex(of: ".") ?? digits.count
        places = -point..<(digits.count - point)
        unit = String(reading.dropFirst(digits.count))
    }

    subscript(_ place: Int) -> Character { digits[place - places.lowerBound] }

    func shift(from old: Self, at place: Int, rising: Bool, height: CGFloat) -> CGFloat {
        if places.contains(place), old.places.contains(place), old[place] == self[place] { return 0 }
        return rising ? height : -height
    }
}

private struct ResourceTicker: NSViewRepresentable {
    let reading: String
    let animated: Bool
    let rising: Bool
    let size: CGSize

    final class Strip: NSView {
        var reading = ""
        var size: CGSize = .zero
        var dark = false
        var scale: CGFloat = 0
    }

    func makeNSView(context: Context) -> Strip {
        let view = Strip()
        view.layer = CALayer()
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: Strip, context: Context) {
        let dark = context.environment.colorScheme == .dark
        let scale = context.environment.displayScale
        guard let root = view.layer, size.width > 0,
              view.reading != reading || view.size != size || view.dark != dark || view.scale != scale else { return }
        let ink = dark ? NSColor.white.withAlphaComponent(0.88) : NSColor.black.withAlphaComponent(0.85)
        let now = ResourceDigits(reading), old = ResourceDigits(view.reading)
        let moving = animated && view.size == size && old.unit == now.unit && old.places.upperBound == now.places.upperBound
        let previous = moving ? old : now
        let height = size.height
        let fontSize = height - 4
        let system = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
        let font = system.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: fontSize) } ?? system
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
        var x: CGFloat = 0, oldX: CGFloat = 0
        let start = CACurrentMediaTime()
        let screen = view.window?.screen
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.sublayers = nil
        func draw(_ string: String, at place: Int = 0, from: CGFloat = 0, to: CGFloat = 0) -> CGFloat {
            let text = NSAttributedString(string: string, attributes: attributes)
            let width = text.size().width
            let layer = CATextLayer()
            layer.contentsScale = scale
            layer.string = text
            layer.anchorPoint = .zero
            layer.bounds.size = CGSize(width: ceil(width + 1), height: height)
            func position(_ offset: CGFloat, _ digits: ResourceDigits, _ y: CGFloat) -> CGPoint {
                let start = offset + CGFloat(min(0, place - digits.places.lowerBound)) * width
                return CGPoint(x: (start * scale).rounded() / scale, y: y)
            }
            layer.position = position(x, now, to)
            root.addSublayer(layer)
            let origin = position(oldX, previous, from)
            if origin != layer.position {
                let slide = CABasicAnimation(keyPath: "position")
                slide.fromValue = origin
                slide.duration = 0.27
                slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0, 0.2, 1)
                let delay = 0.014 * Double(now.places.upperBound - 1 - place)
                slide.beginTime = start + (previous.places == now.places ? delay : 0)
                slide.fillMode = .backwards
                slide.matchRefreshRate(of: screen)
                layer.add(slide, forKey: "roll")
                if to != 0 {
                    layer.opacity = 0
                    slide.keyPath = "opacity"
                    slide.fromValue = 1
                    layer.add(slide, forKey: "fade")
                }
            }
            return width
        }
        for place in min(now.places.lowerBound, previous.places.lowerBound)..<now.places.upperBound {
            let shift = now.shift(from: previous, at: place, rising: rising, height: height)
            let outgoing = shift != 0 && previous.places.contains(place)
            let before = outgoing ? draw(String(previous[place]), at: place, to: shift) : 0
            let after = now.places.contains(place) ? draw(String(now[place]), at: place, from: -shift) : 0
            oldX += shift == 0 ? after : before
            x += after
        }
        if !now.unit.isEmpty { x += draw(now.unit) }
        let ratio = min(1, size.width / max(1, x))
        var transform = CATransform3DMakeScale(ratio, ratio, 1)
        transform.m41 = (ratio - 1) * size.width / 2
        root.sublayerTransform = transform
        CATransaction.commit()
        view.size = size
        view.reading = reading
        view.dark = dark
        view.scale = scale
    }
}
