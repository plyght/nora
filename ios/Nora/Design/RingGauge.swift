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
    var lineWidth: CGFloat = 18
    /// Incremented once per heartbeat to trigger a pulse; nil = static.
    var beat: Int?
    /// Small chips drop the ticks and knob.
    var compact = false
    var showsKnob = true
    @ViewBuilder var center: Center

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.entranceScope) private var entranceScope
    @State private var shown: Double = 0
    @State private var pulse = false

    /// Open arc: 270°, gap at the bottom.
    private static var sweep: Double { 0.75 }
    private static var start: Angle { .degrees(135) }

    var body: some View {
        ZStack {
            // Track.
            ArcBand(start: 0, end: Self.sweep, thickness: lineWidth, origin: Self.start)
                .fill(tint.opacity(0.16))
            // Value.
            if progress > 0 {
                ArcBand(start: 0, end: Self.sweep * shown, thickness: lineWidth, origin: Self.start)
                    .fill(tint)
            }
            if !compact {
                ticks
                if showsKnob && progress > 0 { knob }
            }
            center
        }
        .scaleEffect(pulse ? 1.02 : 1)
        .onAppear {
            Entrance.play(in: entranceScope, Motion.adaptive(Motion.reveal, reduceMotion: reduceMotion)) { shown = progress }
        }
        .onChange(of: progress) { _, new in
            withAnimation(Motion.standard) { shown = new }
        }
        .onChange(of: beat) { _, _ in
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.1)) { pulse = true }
            withAnimation(.easeOut(duration: 0.4).delay(0.1)) { pulse = false }
        }
        .accessibilityElement(children: .combine)
    }

    private func arc(to fraction: Double) -> some Shape {
        Circle()
            .trim(from: 0, to: Self.sweep * fraction.clamped(to: 0...1))
            .rotation(Self.start)
    }

    /// Fine marks every 10%, just inside the band.
    private var ticks: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let r = min(size.width, size.height) / 2 - lineWidth * 1.45
            for i in 0...10 {
                let a = Self.start.radians + Self.sweep * 2 * .pi * Double(i) / 10
                let len: CGFloat = i % 5 == 0 ? 6 : 3
                var p = Path()
                p.move(to: CGPoint(x: c.x + cos(a) * r, y: c.y + sin(a) * r))
                p.addLine(to: CGPoint(x: c.x + cos(a) * (r - len), y: c.y + sin(a) * (r - len)))
                ctx.stroke(p, with: .color(Palette.textTertiary.opacity(0.7)), lineWidth: 1.2)
            }
        }
        .allowsHitTesting(false)
    }

    /// A solid knob where the value lands.
    private var knob: some View {
        GeometryReader { geo in
            let r = min(geo.size.width, geo.size.height) / 2 - lineWidth / 2
            let a = Self.start.radians + Self.sweep * 2 * .pi * shown.clamped(to: 0...1)
            Circle()
                .fill(Palette.canvas)
                .overlay(Circle().strokeBorder(tint, lineWidth: lineWidth * 0.3))
                .frame(width: lineWidth * 0.95, height: lineWidth * 0.95)
                .position(x: geo.size.width / 2 + cos(a) * r, y: geo.size.height / 2 + sin(a) * r)
        }
        .allowsHitTesting(false)
    }
}

/// A score in the gauge: big number, small label beneath.
struct ScoreGauge: View {
    let score: Int?
    let label: String
    let tint: Color
    var size: CGFloat = 220
    var lineWidth: CGFloat = 18

    var body: some View {
        RingGauge(progress: Double(score ?? 0) / 100, tint: tint, lineWidth: lineWidth) {
            VStack(spacing: 1) {
                Text(score.map(String.init) ?? "–")
                    .font(NoraFont.hero(size * 0.28))
                    .heroTracking(size * 0.28)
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
