import SwiftUI

/// The loading curtain. While Nora pairs or reads the ring, a canvas panel covers the
/// app with the 3D ring sitting where onboarding left it. When the data is ready the
/// ring lifts off first and glides up out of frame, the panel follows it up like a
/// sheet being drawn away, and the app underneath sharpens into place.
struct RevealCurtain: View {
    /// False while covering; true once the reveal has been triggered.
    var lifted: Bool
    var label: String?

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showLabel = false

    var body: some View {
        GeometryReader { geo in
            let travel = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom + 80
            ZStack(alignment: .top) {
                // The panel. Its bottom corners round off as it rises, like a sheet.
                UnevenRoundedRectangle(bottomLeadingRadius: lifted ? 44 : 0,
                                       bottomTrailingRadius: lifted ? 44 : 0,
                                       style: .continuous)
                    .fill(Palette.canvas)
                    .ignoresSafeArea()
                    .offset(y: lifted && !reduceMotion ? -travel : 0)
                    .opacity(reduceMotion && lifted ? 0 : 1)
                    .animation(Self.panel, value: lifted)

                VStack(spacing: 18) {
                    // Same spot as the ring on onboarding's last page: below the top bar.
                    Color.clear.frame(height: 52)
                    Ring3DView(finish: model.finish, shape: model.shape, usSize: model.ringSize,
                               interactive: false, modelRevision: model.modelRevision)
                        .frame(height: 230)
                        // The ring leads: it rises a beat before the panel, a little
                        // faster, swelling slightly and softening as it picks up speed.
                        .scaleEffect(lifted && !reduceMotion ? 1.12 : 1)
                        .blur(radius: lifted && !reduceMotion ? 5 : 0)
                        .offset(y: lifted && !reduceMotion ? -travel * 0.9 : 0)
                        .opacity(reduceMotion && lifted ? 0 : 1)
                        .animation(Self.ring, value: lifted)

                    if let label {
                        Text(label)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Palette.textSecondary)
                            .opacity(showLabel && !lifted ? 1 : 0)
                            .blur(radius: showLabel && !lifted ? 0 : 4)
                            .animation(Motion.resolve, value: showLabel)
                            .animation(Motion.quick, value: lifted)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .allowsHitTesting(!lifted)
        .accessibilityHidden(lifted)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: lifted) { _, new in new }
        .task {
            // Only say anything if loading takes long enough to notice.
            try? await Task.sleep(for: .seconds(0.9))
            showLabel = true
        }
    }

    /// Ring: eases off the mark, then glides away.
    static let ring = Animation.timingCurve(0.55, 0, 0.15, 1, duration: 0.95)
    /// Panel: starts a touch later and travels a touch longer, so the ring pulls it up.
    static let panel = Animation.timingCurve(0.6, 0, 0.2, 1, duration: 1.05).delay(0.08)
    /// The app underneath resolves in on the panel's timing.
    static let content = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 1.0).delay(0.28)
    /// How long the whole reveal takes before the curtain can be removed.
    static let duration: Duration = .seconds(1.3)
}
