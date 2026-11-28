import SwiftUI

/// Type scale. SF Pro throughout, tight tracking on large numbers, tabular digits
/// so live values never jiggle. One serif voice (New York) for the daily headline —
/// used sparingly, it's the only "editorial" moment in the app.
enum NoraFont {
    /// The hero number on a screen (live BPM, a score).
    static func hero(_ size: CGFloat = 76) -> Font {
        .system(size: size, weight: .semibold, design: .default).monospacedDigit()
    }

    /// Large figures inside cards.
    static func figure(_ size: CGFloat = 34) -> Font {
        .system(size: size, weight: .semibold, design: .default).monospacedDigit()
    }

    /// Units next to a figure ("bpm", "ms", "h").
    static let unit = Font.system(size: 15, weight: .medium)

    /// The daily headline — the serif moment.
    static let headline = Font.system(size: 28, weight: .regular, design: .serif)

    static let title = Font.system(size: 22, weight: .semibold)
    static let body = Font.system(size: 16, weight: .regular)
    static let callout = Font.system(size: 15, weight: .regular)
    static let caption = Font.system(size: 13, weight: .regular)

    /// Small section / metric labels.
    static let label = Font.system(size: 12, weight: .semibold)
}

extension View {
    /// Large figures read better slightly tightened.
    func heroTracking(_ size: CGFloat = 76) -> some View {
        tracking(-size * 0.035)
    }

    /// Section label style: small, semibold, widened, secondary.
    func sectionLabel() -> some View {
        font(NoraFont.label)
            .tracking(0.6)
            .textCase(.uppercase)
            .foregroundStyle(Palette.textSecondary)
    }
}
