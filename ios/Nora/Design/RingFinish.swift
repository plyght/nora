import SwiftUI

/// The finish of the wearer's ring. Chosen at onboarding; the whole app picks up
/// its accent, its metal sheen and the colour of the atmosphere from it.
nonisolated enum RingFinish: String, CaseIterable, Identifiable, Codable, Sendable {
    case silver
    case black
    case stealth
    case gold
    case roseGold
    case titanium
    case ceramicWhite
    case ceramicNavy
    case ceramicTeal
    case ceramicPink

    var id: String { rawValue }

    var name: String {
        switch self {
        case .silver: "Silver"
        case .black: "Black"
        case .stealth: "Matte Black"
        case .gold: "Gold"
        case .roseGold: "Rose Gold"
        case .titanium: "Brushed Titanium"
        case .ceramicWhite: "Ceramic White"
        case .ceramicNavy: "Ceramic Navy"
        case .ceramicTeal: "Ceramic Teal"
        case .ceramicPink: "Ceramic Pink"
        }
    }

    var isCeramic: Bool {
        switch self {
        case .ceramicWhite, .ceramicNavy, .ceramicTeal, .ceramicPink: true
        default: false
        }
    }

    /// Light-to-dark stops of the metal, used to draw the ring itself.
    var metal: [Color] {
        switch self {
        case .silver: [Color(hex: 0xFBFBFC), Color(hex: 0xC9CDD3), Color(hex: 0x8C9199), Color(hex: 0xE6E8EB)]
        case .black: [Color(hex: 0x6E7177), Color(hex: 0x2A2C31), Color(hex: 0x0E0F12), Color(hex: 0x45484E)]
        case .stealth: [Color(hex: 0x3A3B3F), Color(hex: 0x1D1E21), Color(hex: 0x0B0B0D), Color(hex: 0x2A2B2E)]
        case .gold: [Color(hex: 0xFFF1C9), Color(hex: 0xE2C27D), Color(hex: 0xA9843E), Color(hex: 0xF3DDA2)]
        case .roseGold: [Color(hex: 0xFFE3DA), Color(hex: 0xE5AF9F), Color(hex: 0xA8705F), Color(hex: 0xF2CBBE)]
        case .titanium: [Color(hex: 0xE4E1DC), Color(hex: 0xA9A59E), Color(hex: 0x6B6862), Color(hex: 0xCAC6BF)]
        case .ceramicWhite: [Color(hex: 0xFFFFFF), Color(hex: 0xECEAE5), Color(hex: 0xC9C6BF), Color(hex: 0xF6F4F0)]
        case .ceramicNavy: [Color(hex: 0x5A6A8E), Color(hex: 0x243150), Color(hex: 0x0F1528), Color(hex: 0x3A4870)]
        case .ceramicTeal: [Color(hex: 0x8DC0C0), Color(hex: 0x3F7E80), Color(hex: 0x1D4647), Color(hex: 0x66A2A3)]
        case .ceramicPink: [Color(hex: 0xFBE4E2), Color(hex: 0xE3B9B6), Color(hex: 0xB48682), Color(hex: 0xF0CFCC)]
        }
    }

    /// The accent: buttons, selection, the live pulse. Kept soft so it reads as
    /// a tint of the metal, not a brand colour.
    var accent: Color {
        switch self {
        case .silver: Color(hex: 0xC7D2E0)
        case .black: Color(hex: 0xB9BEC8)
        case .stealth: Color(hex: 0x9EA3AC)
        case .gold: Color(hex: 0xE9CD8F)
        case .roseGold: Color(hex: 0xEDB7A7)
        case .titanium: Color(hex: 0xCFC7BB)
        case .ceramicWhite: Color(hex: 0xE9E6DF)
        case .ceramicNavy: Color(hex: 0x9FB0D9)
        case .ceramicTeal: Color(hex: 0x97CFCB)
        case .ceramicPink: Color(hex: 0xF0BFBB)
        }
    }

    /// Contrast-safe accent for light mode surfaces.
    var accentInk: Color {
        switch self {
        case .silver: Color(hex: 0x4F5D72)
        case .black: Color(hex: 0x2B2E35)
        case .stealth: Color(hex: 0x3A3D44)
        case .gold: Color(hex: 0x8C6A22)
        case .roseGold: Color(hex: 0x9C5442)
        case .titanium: Color(hex: 0x6C6456)
        case .ceramicWhite: Color(hex: 0x5E5A52)
        case .ceramicNavy: Color(hex: 0x2C3E6E)
        case .ceramicTeal: Color(hex: 0x2B6B6A)
        case .ceramicPink: Color(hex: 0x9C5550)
        }
    }

    /// Two colours mixed into the atmosphere behind each screen's hero.
    var glow: (Color, Color) {
        switch self {
        case .silver: (Color(hex: 0x6F86B5), Color(hex: 0x2B3550))
        case .black: (Color(hex: 0x4A5068), Color(hex: 0x1A1C26))
        case .stealth: (Color(hex: 0x3B3F4A), Color(hex: 0x15161B))
        case .gold: (Color(hex: 0xA98A4E), Color(hex: 0x3A2E1C))
        case .roseGold: (Color(hex: 0xA8707A), Color(hex: 0x3B2328))
        case .titanium: (Color(hex: 0x8A8172), Color(hex: 0x2E2A24))
        case .ceramicWhite: (Color(hex: 0x8D8A84), Color(hex: 0x2A2A2C))
        case .ceramicNavy: (Color(hex: 0x3D4D80), Color(hex: 0x141A30))
        case .ceramicTeal: (Color(hex: 0x3F7E7D), Color(hex: 0x132B2B))
        case .ceramicPink: (Color(hex: 0xA77470), Color(hex: 0x352022))
        }
    }
}

// MARK: - Environment

nonisolated private struct RingFinishKey: EnvironmentKey {
    static let defaultValue: RingFinish = .silver
}

nonisolated extension EnvironmentValues {
    var ringFinish: RingFinish {
        get { self[RingFinishKey.self] }
        set { self[RingFinishKey.self] = newValue }
    }
}

extension View {
    /// Applies a finish to a subtree: environment value + system tint.
    func ringFinish(_ finish: RingFinish) -> some View {
        modifier(RingFinishModifier(finish: finish))
    }
}

private struct RingFinishModifier: ViewModifier {
    let finish: RingFinish
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .environment(\.ringFinish, finish)
            .tint(scheme == .dark ? finish.accent : finish.accentInk)
    }
}
