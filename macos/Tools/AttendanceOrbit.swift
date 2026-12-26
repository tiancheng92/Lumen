import SwiftUI

struct AttendanceOrbit: View {
    let accent: Color
    let edge: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion)) { tick in
            let t = reduceMotion ? 0 : tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60)
            Canvas { context, size in
                context.translateBy(x: size.width - 152, y: 120)
                context.scaleBy(x: 0.86, y: 0.86)
                draw(in: &context, phase: t * .pi / 30)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func draw(in ctx: inout GraphicsContext, phase: Double) {
        let violet = Color(red: 0.38, green: 0.12, blue: 1)
        let glow = Gradient(colors: [accent.opacity(0.58), violet.opacity(0.5), violet.opacity(0)])
        ctx.fill(Path(ellipseIn: CGRect(x: -195, y: -195, width: 390, height: 390)),
                 with: .radialGradient(glow, center: .zero, startRadius: 0, endRadius: 195))
        ctx.blendMode = .plusLighter
        var ticks = Path(), rays = Path()
        for i in 0..<144 {
            let angle = Double(i) * .pi / 72
            let x = cos(angle), y = sin(angle)
            let r = i % 6 == 0 ? 124.0 : 118
            ticks.move(to: CGPoint(x: x * 114, y: y * 114))
            ticks.addLine(to: CGPoint(x: x * r, y: y * r))
            let distance = 117 + (Double(i * 73) + phase * 72).truncatingRemainder(dividingBy: 172)
            rays.move(to: CGPoint(x: distance * x, y: distance * y))
            rays.addLine(to: CGPoint(x: (distance + Double(i % 8)) * x, y: (distance + Double(i % 8)) * y))
        }
        ctx.stroke(ticks, with: .color(accent.opacity(0.46)), lineWidth: 1)
        ctx.stroke(rays, with: .color(edge.opacity(0.63)), lineWidth: 0.8)
        for (i, radius) in [130.0, 110, 104, 98, 86].enumerated() {
            var circle = Path()
            circle.addArc(center: .zero, radius: radius, startAngle: .zero, endAngle: .degrees(360), clockwise: false)
            let color = i % 2 == 0 ? edge : accent
            let dash: [CGFloat] = [[2, 5], [90, 8, 4, 9, 28, 38], [11, 6], [37, 117], [1, 3]][i]
            ctx.stroke(circle, with: .color(color.opacity(i % 2 == 0 ? 0.48 : 0.9)),
                       style: StrokeStyle(lineWidth: [1, 2, 1, 4, 1][i], dash: dash,
                                          dashPhase: phase * radius * (i % 2 == 0 ? 3 : -4)))
        }
        // Orthographic projection of a rotating ribbon around a trefoil knot.
        for i in 0..<24 {
            var line = Path()
            let offset = Double(i) * .pi / 12
            for step in 0...144 {
                let u = Double(step) * .pi / 72
                let v = 3 * u + phase * 5
                let radius = 54 + 19 * cos(v) + 8 * cos(offset)
                let x = radius * cos(2 * u - phase * 4)
                let y = radius * sin(2 * u - phase * 4)
                let z = 27 * sin(v) + 8 * sin(offset)
                let point = CGPoint(x: x + 0.21 * y, y: y * 0.80 + z * 0.60)
                if step == 0 { line.move(to: point) } else { line.addLine(to: point) }
            }
            let color = i < 12 ? accent : edge
            ctx.stroke(line, with: .color(color.opacity(i % 6 == 0 ? 0.86 : 0.31)), lineWidth: i % 6 == 0 ? 1.3 : 0.75)
        }
        for i in 0..<3 {
            let angle = phase * 7 + Double(i) * 2 * .pi / 3
            let p = CGPoint(x: 98 * cos(angle), y: 98 * sin(angle))
            let flare = Gradient(colors: [.white, accent.opacity(0.72), accent.opacity(0)])
            let spot = Path(ellipseIn: CGRect(x: p.x - 17, y: p.y - 17, width: 34, height: 34))
            ctx.fill(spot, with: .radialGradient(flare, center: p, startRadius: 1, endRadius: 17))
            ctx.fill(Path(CGRect(x: p.x - 45, y: p.y, width: 90, height: 1)),
                     with: .linearGradient(Gradient(colors: [accent.opacity(0), .white, accent.opacity(0)]),
                                           startPoint: CGPoint(x: p.x - 45, y: p.y), endPoint: CGPoint(x: p.x + 45, y: p.y)))
        }
    }
}
