import SwiftUI

/// The live heart-rate trace: newest beat on the right, history scrolling left,
/// drawn with a gradient that fades into the past. Redraws per beat only.
struct LiveTrace: View {
    /// (time, bpm) pairs, oldest first.
    let samples: [(Date, Double)]
    /// Seconds of history visible.
    var window: TimeInterval = 90
    var color: Color

    var body: some View {
        Canvas { ctx, size in
            guard let newest = samples.last?.0 else { return }
            let visible = samples.filter { newest.timeIntervalSince($0.0) <= window }
            guard visible.count > 1 else { return }
            let values = visible.map(\.1)
            let lo = (values.min() ?? 50) - 4
            let hi = (values.max() ?? 100) + 4
            let span = max(hi - lo, 10)

            func point(_ s: (Date, Double)) -> CGPoint {
                let age = newest.timeIntervalSince(s.0)
                return CGPoint(
                    x: size.width * (1 - age / window),
                    y: size.height * (1 - (s.1 - lo) / span)
                )
            }

            var path = Path()
            path.move(to: point(visible[0]))
            for s in visible.dropFirst() { path.addLine(to: point(s)) }

            var fill = path
            fill.addLine(to: CGPoint(x: point(visible.last!).x, y: size.height))
            fill.addLine(to: CGPoint(x: point(visible[0]).x, y: size.height))
            fill.closeSubpath()

            let fade = Gradient(stops: [
                .init(color: color.opacity(0), location: 0),
                .init(color: color.opacity(0.9), location: 0.55),
                .init(color: color, location: 1),
            ])
            ctx.fill(fill, with: .linearGradient(
                Gradient(colors: [color.opacity(0.18), color.opacity(0)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            ctx.stroke(path, with: .linearGradient(fade, startPoint: .zero,
                                                   endPoint: CGPoint(x: size.width, y: 0)),
                       style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

            let head = point(visible.last!)
            ctx.fill(Path(ellipseIn: CGRect(x: head.x - 4, y: head.y - 4, width: 8, height: 8)), with: .color(color))
            ctx.fill(Path(ellipseIn: CGRect(x: head.x - 10, y: head.y - 10, width: 20, height: 20)),
                     with: .color(color.opacity(0.18)))
        }
        .accessibilityHidden(true)
    }
}
