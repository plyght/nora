import SwiftUI

/// A soft highlight that sweeps across placeholder content. Static under Reduce Motion.
struct Shimmer: ViewModifier {
    @State private var phase: CGFloat = -1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay {
                if !reduceMotion {
                    GeometryReader { geo in
                        LinearGradient(colors: [.clear, .white.opacity(0.10), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: geo.size.width * 0.6)
                            .offset(x: phase * geo.size.width * 1.6)
                    }
                    .mask(content)
                    .allowsHitTesting(false)
                }
            }
            .onAppear {
                withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { phase = 1 }
            }
    }
}

extension View {
    func shimmering() -> some View { modifier(Shimmer()) }
}

/// First-launch placeholder for Today: the real layout, redacted, shimmering —
/// so the screen has its final shape before the first sync lands.
struct SkeletonToday: View {
    private static let placeholder = DemoData.snapshot(days: 7)

    var body: some View {
        let snap = Self.placeholder
        VStack(spacing: 24) {
            if let day = snap.today {
                // Same blocks, sizes and spacing as TodayView, so nothing shifts
                // when the real content replaces it.
                DayStrip(days: snap.days, selectedID: .constant(day.id))
                    .padding(.horizontal, 16)
                Digest(day: day, baselines: snap.hasPersonalBaseline ? snap.baselines : nil)
                    .padding(.horizontal, 20)
                VStack(spacing: 22) {
                    ScoreRings(rings: [.init(metric: .readiness, value: nil),
                                       .init(metric: .sleep, value: nil),
                                       .init(metric: .activity, value: nil)],
                               focus: .readiness, size: 236)
                    Text("Loading").font(NoraFont.callout.weight(.medium))
                    Capsule().fill(Palette.surface).frame(height: 52).padding(.horizontal, 16)
                }
                .padding(.top, 4)
                VStack(spacing: 14) {
                    SectionHeader(title: "Your day")
                    Card { Color.clear.frame(height: 190) }
                }
                .padding(.horizontal, 16)
                VitalsGrid(day: day, snapshot: snap)
                    .padding(.horizontal, 16)
            }
        }
        .redacted(reason: .placeholder)
        .shimmering()
        .accessibilityLabel("Loading your data")
        .accessibilityElement(children: .ignore)
    }
}
