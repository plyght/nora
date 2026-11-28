import SwiftUI

/// Type scale. SF Pro only, built on Apple's text styles so it scales with Dynamic
/// Type. Few sizes, clear jumps, tabular digits for anything that updates.
enum NoraFont {
    /// The one big number on a screen.
    static func hero(_ size: CGFloat = 64) -> Font {
        .system(size: size, weight: .semibold).monospacedDigit()
    }

    /// Figures inside cards.
    static func figure(_ size: CGFloat = 28) -> Font {
        .system(size: size, weight: .semibold).monospacedDigit()
    }

    static let unit = Font.subheadline.weight(.medium)
    static let headline = Font.title3
    static let title = Font.title3.weight(.semibold)
    static let body = Font.body
    static let callout = Font.callout
    static let caption = Font.footnote
    static let label = Font.subheadline.weight(.medium)
}

extension View {
    /// Large figures read better very slightly tightened.
    func heroTracking(_ size: CGFloat = 64) -> some View {
        tracking(-size * 0.015)
    }

    /// Metric labels: sentence case, secondary. No shouty caps.
    func sectionLabel() -> some View {
        font(NoraFont.label)
            .foregroundStyle(Palette.textSecondary)
    }
}
