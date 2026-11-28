import SwiftUI

/// The loading curtain. While Nora pairs or reads the ring, a canvas panel covers the
/// app with the 3D ring sitting where onboarding left it. While history streams in,
/// the ring spins up and readings flow out of it into a running count. When the data
/// is ready the ring dips, lifts off and glides up out of frame, the panel follows
/// like a sheet being drawn away, and the app underneath sharpens into place.
struct RevealCurtain: View {
    /// False while covering; true once the reveal has been triggered.
    var lifted: Bool
    /// Show sync progress (ring mode). Demo has nothing to read.
    var showsSync: Bool

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settled = false

    /// Layout, in points from the top of the safe area. Matches onboarding's ring.
    static let ringTop: CGFloat = 52
    static let ringHeight: CGFloat = 230
    static var ringCenter: CGFloat { ringTop + ringHeight / 2 }
    static var counterTop: CGFloat { ringTop + ringHeight + 22 }

    var body: some View {
        let meter = SyncMeter.shared
        let streaming = showsSync && !lifted && (meter.stage == .reading || meter.stage == .authenticating)
        GeometryReader { geo in
            let travel = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom + 80
            ZStack(alignment: .top) {
                // The panel and everything printed on it lift together.
                ZStack(alignment: .top) {
                    UnevenRoundedRectangle(bottomLeadingRadius: lifted ? 44 : 0,
                                           bottomTrailingRadius: lifted ? 44 : 0,
                                           style: .continuous)
                        .fill(Palette.canvas)
                        .ignoresSafeArea()

                    if showsSync && !reduceMotion {
                        ReadingStream(lastIncrease: meter.lastIncrease, active: streaming,
                                      paused: lifted,
                                      fromY: Self.ringCenter, toY: Self.counterTop + 18)
                            .allowsHitTesting(false)
                    }

                    if showsSync {
                        SyncReadout(stage: meter.stage, events: meter.events)
                            .padding(.top, Self.counterTop)
                            .opacity(settled && !lifted ? 1 : 0)
                            .blur(radius: settled && !lifted ? 0 : 4)
                            .animation(Motion.resolve, value: settled)
                            .animation(Motion.quick, value: lifted)
                    }
                }
                .offset(y: lifted && !reduceMotion ? -travel : 0)
                .opacity(reduceMotion && lifted ? 0 : 1)
                .animation(Self.panel, value: lifted)

                // The ring leads: a small dip, then it lifts off a beat before the
                // panel, swelling slightly as it picks up speed.
                Ring3DView(finish: model.finish, shape: model.shape, usSize: model.ringSize,
                           interactive: false, modelRevision: model.modelRevision,
                           spin: streaming ? 3.2 : 1)
                    .ringEdgeFade()
                    .frame(height: Self.ringHeight)
                    .padding(.top, Self.ringTop)
                    .scaleEffect(lifted && !reduceMotion ? 1.1 : 1)
                    .blur(radius: lifted && !reduceMotion ? 3 : 0)
                    .offset(y: lifted && !reduceMotion ? -travel * 0.9 : 0)
                    .opacity(reduceMotion && lifted ? 0 : 1)
                    .animation(Self.ring, value: lifted)
            }
        }
        .allowsHitTesting(!lifted)
        .accessibilityHidden(lifted)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: lifted) { _, new in new }
        .task {
            // A fast load shouldn't flash text; a real sync shows itself right away.
            try? await Task.sleep(for: .seconds(0.35))
            settled = true
        }
    }

    /// Ring: a slight dip back (anticipation), then it glides away.
    static let ring = Animation.timingCurve(0.45, -0.3, 0.2, 1, duration: 1.0)
    /// Panel: starts a touch later and travels a touch longer, so the ring pulls it up.
    static let panel = Animation.timingCurve(0.6, 0, 0.2, 1, duration: 1.05).delay(0.12)
    /// The app underneath resolves in on the panel's timing.
    static let content = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 1.0).delay(0.3)
    /// How long the whole reveal takes before the curtain can be removed.
    static let duration: Duration = .seconds(1.35)
}

/// The running count under the ring: how many readings have come off it, and what
/// step the sync is on.
private struct SyncReadout: View {
    var stage: SyncMeter.Stage
    var events: Int

    var body: some View {
        VStack(spacing: 6) {
            if events > 0 {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(events.formatted())
                        .font(.system(size: 44, weight: .semibold).monospacedDigit())
                        .tracking(-1.2)
                        .foregroundStyle(Palette.textPrimary)
                        .contentTransition(.numericText(value: Double(events)))
                    Text("readings")
                        .font(.body.weight(.medium))
                        .foregroundStyle(Palette.textSecondary)
                }
                .transition(.opacity.combined(with: .resolveBlur))
            }
            Text(stage == .idle ? SyncMeter.Stage.connecting.label : stage.label)
                .font(.callout.weight(.medium))
                .foregroundStyle(events > 0 ? Palette.textTertiary : Palette.textSecondary)
                .id(stage)
                .transition(.opacity.combined(with: .resolveBlur))
        }
        .frame(maxWidth: .infinity)
        .animation(Motion.standard, value: events)
        .animation(Motion.resolve, value: stage)
        .accessibilityElement(children: .combine)
    }
}

/// Readings leaving the ring: small specks spill off the band's lower rim and curve
/// down into the count. The stream is as lively as the sync — dense while the count
/// climbs, thinning out when it pauses, gone once history is in.
private struct ReadingStream: View {
    var lastIncrease: Date
    var active: Bool
    var paused: Bool
    var fromY: CGFloat
    var toY: CGFloat

    private static let count = 72

    var body: some View {
        let color = Palette.textPrimary
        let last = lastIncrease
        let on = active
        TimelineView(.animation(minimumInterval: nil, paused: paused)) { tl in
            Canvas { ctx, size in
                let now = tl.date
                let t = now.timeIntervalSinceReferenceDate
                let since = max(0, now.timeIntervalSince(last))
                let flow = on ? 0.18 + 0.82 * exp(-since / 1.4) : 0
                let cx = size.width / 2
                let dst = CGPoint(x: cx, y: toY)
                for i in 0..<Self.count {
                    let gate = Self.hash(i, 1)
                    let presence = min(max((flow - gate) * 5, 0), 1)
                    guard presence > 0 else { continue }
                    let life = 1.2 + Self.hash(i, 2) * 0.9
                    let p = (t / life + Self.hash(i, 3)).truncatingRemainder(dividingBy: 1)
                    let e = p * p * (3 - 2 * p)
                    // Leave from somewhere along the band's lower, nearer rim.
                    let a = Double.pi * (0.1 + 0.8 * Self.hash(i, 4))
                    let start = CGPoint(x: cx + cos(a) * 78, y: fromY + sin(a) * 26 + 10)
                    let ctrl = CGPoint(x: cx + cos(a) * (110 + Self.hash(i, 5) * 50),
                                       y: (fromY + toY) / 2 + 30)
                    let u = 1 - e
                    let x = u * u * start.x + 2 * u * e * ctrl.x + e * e * dst.x
                    let y = u * u * start.y + 2 * u * e * ctrl.y + e * e * dst.y
                    let r = (0.9 + Self.hash(i, 6) * 1.5) * (1 - 0.55 * e)
                    let alpha = sin(p * .pi) * 0.6 * presence
                    ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                             with: .color(color.opacity(alpha)))
                }
            }
        }
        .frame(height: toY + 40)
        .accessibilityHidden(true)
    }

    /// Stable per-particle randomness in 0..<1 (SplitMix64).
    nonisolated static func hash(_ i: Int, _ k: Int) -> Double {
        var z = UInt64(truncatingIfNeeded: i &* 1_000_003 &+ k &* 7_919) &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Double(z >> 11) / Double(UInt64(1) << 53)
    }
}
