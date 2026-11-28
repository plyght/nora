import SwiftUI

/// The light behind a screen's hero: a soft mesh of the ring finish's glow and the
/// screen's mood colour, fading into the canvas. It replaces photography — the
/// "sky" of each screen is generated, so it adapts to the ring and to the day.
///
/// The mesh drifts very slowly (one cycle ≈ 40 s, well away from the ~0.2 Hz range
/// that bothers vestibular systems) and freezes under Reduce Motion.
struct Atmosphere: View {
    /// The screen's emotional colour — e.g. readiness sage, sleep periwinkle.
    var mood: Color
    /// 0…1 — how strongly the mood shows through the finish glow.
    var intensity: Double = 0.55
    /// Fraction of the view height the glow occupies before fading out.
    var height: Double = 0.5

    @Environment(\.ringFinish) private var finish
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            mesh(phase: t * (2 * .pi / 40))
        }
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black.opacity(0.6), location: height * 0.5),
                    .init(color: .clear, location: height),
                ],
                startPoint: .top, endPoint: .bottom
            )
        )
        .background(Palette.canvas)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func mesh(phase: Double) -> some View {
        let (glowA, glowB) = finish.glow
        let base = scheme == .dark ? Palette.canvas : Palette.canvas
        // Mood leads; the ring finish only tints. Kept low so content always wins.
        let a = glowA.opacity(scheme == .dark ? 0.32 : 0.16)
        let b = glowB.opacity(scheme == .dark ? 0.45 : 0.08)
        let m = mood.opacity(scheme == .dark ? intensity * 0.5 : intensity * 0.32)
        let dx = Float(sin(phase) * 0.08)
        let dy = Float(cos(phase * 0.8) * 0.06)

        return MeshGradient(
            width: 3, height: 3,
            points: [
                [0, 0], [0.5, 0], [1, 0],
                [0, 0.5], [0.5 + dx, 0.45 + dy], [1, 0.5],
                [0, 1], [0.5, 1], [1, 1],
            ],
            colors: [
                b, m, a,
                a, m.opacity(0.7), b,
                base, base, base,
            ],
            smoothsColors: true
        )
    }
}

#Preview {
    ZStack(alignment: .top) {
        Atmosphere(mood: Palette.readiness)
        Text("Ready").font(NoraFont.hero()).padding(.top, 120)
    }
    .ringFinish(.gold)
    .preferredColorScheme(.dark)
}
