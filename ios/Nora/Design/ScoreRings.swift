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
    @Environment(\.entranceScope) private var entranceScope
    @State private var shown: Double = 0
    /// Bumped on every selection (a tap on a ring, or the switcher below): the
    /// chosen ring gives a small spring "click" and the phone a light tap.
    @State private var clicks = 0
    /// Per ring, so only the ring just chosen swells (not the one left behind).
    @State private var pops: [Metric: Int] = [:]

    private var band: CGFloat { size * 0.075 }
    private var gap: CGFloat { size * 0.022 }

    var body: some View {
        ZStack {
            ForEach(Array(rings.enumerated()), id: \.element.id) { index, ring in
                let inset = CGFloat(index) * (band + gap)
                let progress = Double(ring.value ?? 0) / 100
                ZStack {
                    Circle()
                        .inset(by: inset + band / 2)
                        .stroke(ring.metric.tint.opacity(0.14), lineWidth: band)
                    // No score, no arc: an empty track reads as "nothing yet",
                    // a sliver would read as a very low score.
                    if progress > 0 {
                        ArcBand(start: 0, end: progress * shown, thickness: band)
                            .fill(ring.metric.tint)
                            .padding(inset)
                    }
                }
                .contentShape(Circle().inset(by: inset))
                // A slight swell and settle, not a bounce: 3% out, then back.
                .keyframeAnimator(initialValue: CGFloat(1), trigger: pops[ring.metric, default: 0]) { view, scale in
                    view.scaleEffect(scale)
                } keyframes: { _ in
                    SpringKeyframe(reduceMotion ? 1 : 1.03, duration: 0.11, spring: .snappy)
                    SpringKeyframe(1, duration: 0.42, spring: .init(response: 0.36, dampingRatio: 0.62))
                }
                .onTapGesture {
                    if ring.metric == focus { pop(focus) }   // already chosen: still clicks
                    onSelect(ring.metric)
                }
            }

            if let focused = rings.first(where: { $0.metric == focus }) {
                let inner = size - CGFloat(rings.count) * (band + gap) * 2
                VStack(spacing: 1) {
                    Text(focused.value.map(String.init) ?? "–")
                        .font(NoraFont.hero(inner * 0.34))
                        .heroTracking(inner * 0.34)
                        .foregroundStyle(Palette.textPrimary)
                        .contentTransition(.numericText())
                    Text(focused.metric.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Palette.textSecondary)
                }
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .frame(width: inner * 0.78)
                .animation(Motion.standard, value: focus)
            }
        }
        .frame(width: size, height: size)
        .animation(Motion.standard, value: focus)
        .onChange(of: focus) { _, new in pop(new) }
        .sensoryFeedback(.impact(weight: .light, intensity: 0.8), trigger: clicks)
        .onAppear {
            Entrance.play(in: entranceScope, Motion.adaptive(Motion.reveal, reduceMotion: reduceMotion)) { shown = 1 }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rings.map { "\($0.metric.title) \($0.value.map(String.init) ?? "unavailable")" }
            .joined(separator: ", "))
    }

    private func pop(_ metric: Metric) {
        pops[metric, default: 0] += 1
        clicks += 1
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
    @Environment(\.entranceScope) private var entranceScope
    @State private var shown: Double = 0
    /// The factor under the finger, if any.
    @State private var selected: Int?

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
                ArcBand(start: Self.sweep * from, end: Self.sweep * (from + length),
                        thickness: lineWidth, origin: Self.start)
                    .fill(tint.opacity(0.14))
                // Fill: how well this contributor did, in this segment's own shade.
                ArcBand(start: Self.sweep * from,
                        end: Self.sweep * (from + length * seg.fraction.clamped(to: 0.02...1) * shown),
                        thickness: lineWidth, origin: Self.start)
                    .fill(Self.shade(tint, i, of: segments.count))
                    .opacity(selected == nil || selected == i ? 1 : 0.3)
            }
            if let selected, segments.indices.contains(selected) {
                let c = segments[selected]
                VStack(spacing: 4) {
                    Text(c.value)
                        .font(NoraFont.hero(34))
                        .foregroundStyle(Palette.textPrimary)
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                    Text(c.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Palette.textSecondary)
                    Text(c.status.0)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(c.status.1)
                }
                .frame(maxWidth: 150)
                .transition(.opacity)
            } else {
                center.transition(.opacity)
            }
        }
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { g in pick(at: g.location) }
                .onEnded { _ in withAnimation(Motion.standard) { selected = nil } }
        )
        .animation(Motion.quick, value: selected)
        .sensoryFeedback(.selection, trigger: selected)
        .onAppear {
            Entrance.play(in: entranceScope, Motion.adaptive(Motion.reveal, reduceMotion: reduceMotion)) { shown = 1 }
        }
        .accessibilityElement(children: .combine)
    }

    @State private var size: CGSize = .zero

    /// Maps a touch to the segment under it (by angle around the arc).
    private func pick(at p: CGPoint) {
        let side = min(size.width, size.height)
        guard side > 0 else { return }
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        var a = atan2(p.y - c.y, p.x - c.x) * 180 / .pi       // -180…180, 0 = east
        a -= Self.start.degrees                                // relative to arc start
        while a < 0 { a += 360 }
        let f = a / 360 / Self.sweep                            // 0…1 along the arc
        guard f <= 1.02 else { return }
        let ws = normalizedWeights
        let totalGap = gapFraction * Double(max(segments.count - 1, 0))
        let usable = 1 - totalGap
        var acc = 0.0
        for i in segments.indices {
            let end = acc + ws[i] * usable + gapFraction
            if f <= end { if selected != i { selected = i }; return }
            acc = end
        }
    }

    /// Distinct steps of the metric's hue, light → deep, so neighbouring
    /// segments read as separate factors.
    static func shade(_ tint: Color, _ i: Int, of n: Int) -> Color {
        let t = n > 1 ? Double(i) / Double(n - 1) : 0
        return t < 0.5 ? tint.mix(with: .white, by: 0.35 * (0.5 - t) * 2)
                       : tint.mix(with: .black, by: 0.35 * (t - 0.5) * 2)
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
