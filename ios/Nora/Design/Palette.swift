import SwiftUI
import UIKit

/// Nora's colour system.
///
/// Dark-first: a near-black with a trace of blue so it never reads as dead `#000`.
/// Metric hues are muted, mid-saturation pastels — soft enough to sit together on one
/// screen, saturated enough to never look washed out or childish. Each has a light
/// variant tuned for contrast on paper-white.
nonisolated enum Palette {
    // MARK: Surfaces
    static let canvas = dynamic(dark: 0x0F0F0F, light: 0xF5F3EF)
    static let surface = dynamic(dark: 0x191918, light: 0xEDEBE6)
    static let surfaceRaised = dynamic(dark: 0x242422, light: 0xEAE9E6)
    static let hairline = dynamic(dark: 0xFFFFFF, darkAlpha: 0.07, light: 0x000000, lightAlpha: 0.07)

    // MARK: Text
    static let textPrimary = dynamic(dark: 0xF2F1EE, light: 0x161615)
    static let textSecondary = dynamic(dark: 0xF2F1EE, darkAlpha: 0.70, light: 0x161615, lightAlpha: 0.62)
    static let textTertiary = dynamic(dark: 0xF2F1EE, darkAlpha: 0.50, light: 0x161615, lightAlpha: 0.46)

    // MARK: Metric hues
    static let readiness = dynamic(dark: 0x7FD3A2, light: 0x2E8A57)   // sage
    static let sleep = dynamic(dark: 0x8E9BFF, light: 0x4A57D6)       // periwinkle
    static let activity = dynamic(dark: 0xFFA463, light: 0xD9661E)    // apricot
    static let heart = dynamic(dark: 0xFF7B8C, light: 0xD63F58)       // rose
    static let stress = dynamic(dark: 0xEE8C7E, light: 0xBF5446)      // coral
    static let oxygen = dynamic(dark: 0x9FD3DD, light: 0x3B8797)      // glacier
    static let temperature = dynamic(dark: 0xC9A9E8, light: 0x7E58B0) // lilac

    // MARK: Sleep stages (one family, distinct steps — not a rainbow)
    static let stageAwake = dynamic(dark: 0xF1E7D8, light: 0xC9B79C)
    static let stageREM = dynamic(dark: 0xB7C0FF, light: 0x7C88E6)
    static let stageLight = dynamic(dark: 0x7486D9, light: 0x5466C4)
    static let stageDeep = dynamic(dark: 0x3F4FA8, light: 0x2E3A86)

    // MARK: Status
    static let good = readiness
    /// "Fair" stays neutral so only genuine warnings carry colour.
    static let caution = textSecondary
    static let attention = dynamic(dark: 0xF2A48C, light: 0xC2553A)

    static func dynamic(dark: UInt32, darkAlpha: Double = 1, light: UInt32, lightAlpha: Double = 1) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .light
                ? UIColor(hex: light, alpha: lightAlpha)
                : UIColor(hex: dark, alpha: darkAlpha)
        })
    }
}

nonisolated extension UIColor {
    convenience init(hex: UInt32, alpha: Double = 1) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

nonisolated extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

/// The areas Nora tracks. Owns each area's hue and symbol so screens never
/// hard-code a colour.
nonisolated enum Metric: String, CaseIterable, Identifiable, Sendable {
    case readiness, sleep, activity, heart, stress, oxygen, temperature

    var id: String { rawValue }

    var tint: Color {
        switch self {
        case .readiness: Palette.readiness
        case .sleep: Palette.sleep
        case .activity: Palette.activity
        case .heart: Palette.heart
        case .stress: Palette.stress
        case .oxygen: Palette.oxygen
        case .temperature: Palette.temperature
        }
    }

    var title: String {
        switch self {
        case .readiness: "Readiness"
        case .sleep: "Sleep"
        case .activity: "Activity"
        case .heart: "Heart"
        case .stress: "Stress"
        case .oxygen: "Blood oxygen"
        case .temperature: "Temperature"
        }
    }

    var symbol: String {
        switch self {
        case .readiness: "leaf"
        case .sleep: "moon"
        case .activity: "figure.walk"
        case .heart: "heart"
        case .stress: "waveform.path.ecg"
        case .oxygen: "drop"
        case .temperature: "thermometer.medium"
        }
    }
}
