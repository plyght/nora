import SwiftUI

/// The screen background. Deliberately flat: a single neutral canvas so data and
/// type carry the design. (Kept as a view so screens can pass a mood if a subtle
/// treatment is ever reintroduced.)
struct Atmosphere: View {
    var mood: Color = .clear
    var intensity: Double = 0
    var height: Double = 0

    var body: some View {
        Palette.canvas
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
