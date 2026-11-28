import SwiftUI

// MARK: - Concentric score rings

/// The day's three scores as nested rings: readiness outside, sleep, then activity.
/// One glance shows all three; the focused ring stays full-strength while the others
/// step back, and its number sits in the centre.
struct ScoreRings: View {
    struct Ring: Identifiable {
        let metric: Metric
        let value: Int?
        var id: Metric { metric }
    }

    let rings: [Ring]
    var focus: Metric
    var size: CGFloat = 240
    var onSelect: (Metric) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Double = 0

    private var band: CGFloat { size * 0.085 }
    private var gap: CGFloat { size * 0.022 }

    var body: some View {
        ZStack {
            ForEach(Array(rings.enumerated()), id: \.element.id) { index, ring in
                let inset = CGFloat(index) * (band + gap)
                let progress = Double(ring.value ?? 0) / 100
                let dimmed = ring.metric != focus
                ZStack {
                    Circle()
                        .inset(by: inset + band / 2)
                        .stroke(ring.metric.tint.opacity(0.14), lineWidth: band)
                    Circle()
                        .inset(by: inset + band / 2)
                        .trim(from: 0, to: max(0.001, progress * shown))
                        .stroke(ring.metric.tint.opacity(dimmed ? 0.45 : 1),
                                style: StrokeStyle(lineWidth: band, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .contentShape(Circle().inset(by: inset))
                .onTapGesture { onSelect(ring.metric) }
            }

            if let focused = rings.first(where: { $0.metric == focus }) {
                VStack(spacing: 0) {
                    Text(focused.value.map(String.init) ?? "–")
                        .font(NoraFont.hero(size * 0.2))
                        .heroTracking(size * 0.2)
                        .foregroundStyle(Palette.textPrimary)
                        .contentTransition(.numericText())
                    Text(focused.metric.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Palette.textSecondary)
                }
                .animation(Motion.standard, value: focus)
            }
        }
        .frame(width: size, height: size)
        .animation(Motion.standard, value: focus)
        .onAppear {
            withAnimation(Motion.adaptive(Motion.reveal, reduceMotion: reduceMotion)) { shown = 1 }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rings.map { "\($0.metric.title) \($0.value.map(String.init) ?? "unavailable")" }
            .joined(separator: ", "))
    }
}

// MARK: - Segmented gauge

/// A score broken into its contributors: each segment of the 270° arc is one factor
/// (total sleep, efficiency, deep…), sized by its weight, separated by small gaps,
/// and filled by how well that factor did. It shows *why* the score is what it is.
struct SegmentedGauge<Center: View>: View {
    let segments: [Contributor]
    var weights: [Double]? = nil
    let tint: Color
    var lineWidth: CGFloat = 16
    @ViewBuilder var center: Center

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Double = 0

    private static var sweep: Double { 0.75 }
    private static var start: Angle { .degrees(135) }
    private let gapFraction = 0.018

    var body: some View {
        ZStack {
            let ws = normalizedWeights
            let totalGap = gapFraction * Double(max(segments.count - 1, 0))
            let usable = 1 - totalGap
            ForEach(Array(segments.enumerated()), id: \.offset) { i, seg in
                let from = ws.prefix(i).reduce(0, +) * usable + Double(i) * gapFraction
                let length = ws[i] * usable
                // Track for this segment.
                segment(from: from, to: from + length)
                    .stroke(tint.opacity(0.14), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                // Fill: how well this contributor did.
                segment(from: from, to: from + length * seg.fraction.clamped(to: 0.02...1) * shown)
                    .stroke(tint.opacity(0.55 + 0.45 * seg.fraction),
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            }
            center
        }
        .padding(lineWidth / 2)
        .onAppear {
            withAnimation(Motion.adaptive(Motion.reveal, reduceMotion: reduceMotion)) { shown = 1 }
        }
        .accessibilityElement(children: .combine)
    }

    private var normalizedWeights: [Double] {
        let raw = weights ?? Array(repeating: 1, count: segments.count)
        let total = raw.reduce(0, +)
        return total > 0 ? raw.map { $0 / total } : raw
    }

    private func segment(from a: Double, to b: Double) -> some Shape {
        Circle()
            .trim(from: Self.sweep * a, to: Self.sweep * max(a, b))
            .rotation(Self.start)
    }
}
