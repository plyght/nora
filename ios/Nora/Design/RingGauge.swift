import SwiftUI

/// Nora's signature gauge: a ring, like the one on your finger.
///
/// The track is drawn in the finish's metal; the progress arc blends the metric's
/// hue into the metal so a gold ring's readiness looks different from a silver
/// one's. A soft glow sits under the arc. When `pulse` is driven (live heart rate),
/// the ring breathes once per beat.
struct RingGauge<Center: View>: View {
    /// 0…1
    var progress: Double
    var tint: Color
    var lineWidth: CGFloat = 14
    /// Incremented once per heartbeat to trigger a pulse; nil = static.
    var beat: Int?
    @ViewBuilder var center: Center

    @Environment(\.ringFinish) private var finish
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Double = 0
    @State private var pulse = false

    var body: some View {
        ZStack {
            // Metal track — the ring itself.
            Circle()
                .strokeBorder(
                    AngularGradient(colors: finish.metal + [finish.metal[0]], center: .center),
                    lineWidth: lineWidth
                )
                .opacity(0.22)

            // Progress arc.
            Circle()
                .inset(by: lineWidth / 2)
                .trim(from: 0, to: shown)
                .stroke(
                    AngularGradient(
                        colors: [tint.opacity(0.55), tint, finish.metal[0].mix(with: tint, by: 0.6)],
                        center: .center,
                        startAngle: .degrees(0),
                        endAngle: .degrees(360 * max(shown, 0.01))
                    ),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .shadow(color: tint.opacity(0.45), radius: pulse ? 18 : 10)

            center
        }
        .scaleEffect(pulse ? 1.015 : 1)
        .onAppear {
            withAnimation(Motion.adaptive(Motion.reveal, reduceMotion: reduceMotion)) { shown = progress }
        }
        .onChange(of: progress) { _, new in
            withAnimation(Motion.standard) { shown = new }
        }
        .onChange(of: beat) { _, _ in
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.12)) { pulse = true }
            withAnimation(.easeOut(duration: 0.45).delay(0.12)) { pulse = false }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A score in the gauge: big number, small label beneath.
struct ScoreGauge: View {
    let score: Int?
    let label: String
    let tint: Color
    var size: CGFloat = 220
    var lineWidth: CGFloat = 14

    var body: some View {
        RingGauge(progress: Double(score ?? 0) / 100, tint: tint, lineWidth: lineWidth) {
            VStack(spacing: 2) {
                Text(score.map(String.init) ?? "–")
                    .font(NoraFont.hero(size * 0.3))
                    .heroTracking(size * 0.3)
                    .foregroundStyle(Palette.textPrimary)
                    .contentTransition(.numericText())
                Text(label).sectionLabel()
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel("\(label) \(score.map(String.init) ?? "unavailable")")
    }
}

#Preview {
    ScoreGauge(score: 84, label: "Readiness", tint: Palette.readiness)
        .padding(40)
        .background(Palette.canvas)
        .ringFinish(.roseGold)
        .preferredColorScheme(.dark)
}
