import SwiftUI

/// A ring seen at an angle, rendered in the chosen finish. A specular highlight
/// travels around the band so the metal reads as metal; `spin` drives it.
///
/// Drawn, not photographed: it changes finish instantly, scales to any size, and
/// has no third-party artwork in it.
struct RingRender: View {
    var finish: RingFinish
    /// 0…1 — position of the travelling highlight.
    var spin: Double
    /// Vertical squash: 1 = seen face-on, ~0.35 = seen from the side.
    var tilt: Double = 0.42

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let band = w * 0.13
            let rect = CGRect(x: band / 2, y: (size.height - w * tilt) / 2 + band / 2,
                              width: w - band, height: w * tilt - band)
            let ellipse = Path(ellipseIn: rect)
            let metal = finish.metal

            // Shadow on the "floor".
            var shadow = ctx
            shadow.addFilter(.blur(radius: w * 0.05))
            shadow.fill(Path(ellipseIn: rect.offsetBy(dx: 0, dy: w * 0.16).insetBy(dx: w * 0.08, dy: rect.height * 0.25)),
                        with: .color(.black.opacity(0.45)))

            // Band thickness: the far edge, offset upward, darker.
            ctx.stroke(ellipse.offsetBy(dx: 0, dy: -band * 0.32),
                       with: .linearGradient(Gradient(colors: [metal[2], metal[1], metal[2]]),
                                             startPoint: CGPoint(x: 0, y: rect.midY),
                                             endPoint: CGPoint(x: w, y: rect.midY)),
                       lineWidth: band)

            // Main band face with a sweeping angular sheen.
            let angle = Angle.degrees(spin * 360)
            ctx.stroke(ellipse,
                       with: .conicGradient(Gradient(colors: [metal[0], metal[1], metal[2], metal[3], metal[0]]),
                                            center: CGPoint(x: rect.midX, y: rect.midY), angle: angle),
                       lineWidth: band)

            // Inner edge line catches light.
            ctx.stroke(Path(ellipseIn: rect.insetBy(dx: band / 2, dy: band / 2)),
                       with: .color(metal[0].opacity(0.35)), lineWidth: 1)

            // Travelling specular highlight on the near (bottom) half.
            let t = spin * 2 * .pi
            let hx = rect.midX + cos(t) * rect.width / 2
            let hy = rect.midY + abs(sin(t)) * rect.height / 2
            var glow = ctx
            glow.addFilter(.blur(radius: band * 0.6))
            glow.fill(Path(ellipseIn: CGRect(x: hx - band, y: hy - band * 0.5, width: band * 2, height: band)),
                      with: .color(.white.opacity(0.55)))
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// A ring that turns slowly on its own (pauses under Reduce Motion).
struct SpinningRing: View {
    var finish: RingFinish
    var period: Double = 9
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            RingRender(finish: finish, spin: reduceMotion ? 0.15 : (t / period).truncatingRemainder(dividingBy: 1))
        }
    }
}

/// The small ring mark used in toolbars.
struct RingGlyph: View {
    var size: CGFloat
    @Environment(\.ringFinish) private var finish

    var body: some View {
        Ellipse()
            .strokeBorder(
                AngularGradient(colors: finish.metal + [finish.metal[0]], center: .center, angle: .degrees(-30)),
                lineWidth: size * 0.2
            )
            .frame(width: size, height: size * 0.62)
            .accessibilityHidden(true)
    }
}

#Preview {
    VStack {
        ForEach(RingFinish.allCases) { f in
            SpinningRing(finish: f).frame(width: 160)
        }
    }
    .background(Palette.canvas)
}
