import ActivityKit
import Foundation

/// Shared between the app and the widget extension: the live heart-rate Live Activity.
nonisolated struct LiveHeartAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        var bpm: Int
        var stress: Int?
        var hrv: Int?
        var streaming: Bool
        var updated: Date
    }

    /// Accent from the ring's finish, as hex, so the activity matches the app.
    var accentHex: UInt32
    var startedAt: Date
}
