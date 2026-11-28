import UIKit

/// Keeps the home-screen icon matching the user's ring: one icon per finish, each
/// pre-rendered from the 3D model (silver is the primary icon). iOS shows its own
/// "You have changed the icon" notice whenever an app switches icons.
enum AppIconMatcher {
    static func iconName(for finish: RingFinish) -> String? {
        finish == .silver ? nil : "AppIcon-\(finish.rawValue)"
    }

    static func apply(_ finish: RingFinish) {
        let app = UIApplication.shared
        let target = iconName(for: finish)
        guard app.supportsAlternateIcons, app.alternateIconName != target else { return }
        Task { try? await app.setAlternateIconName(target) }
    }
}
