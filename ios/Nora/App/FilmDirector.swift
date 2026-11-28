import Foundation

/// A scripted tour of the app for recording a launch film in one take: launched
/// with `-NoraDemo YES -NoraFilm YES`, the app performs a fixed timeline of real
/// interactions (switching scores, opening a vital, changing tabs, Live, Ask Nora,
/// the 3D ring) so a screen recorder (Matte, or `simctl io recordVideo`) captures
/// the native UI as it really moves. Each cue is posted as a notification that the
/// screen owning that state acts on.
enum FilmCue: Equatable {
    case focus(Metric)
    case openVital(Vital)
    case vitalRange(Int)
    case closeVital
    case tab(AppTab)
    case live(Bool)
    case chat(Bool)
    case ring(Bool)
}

enum FilmDirector {
    static let notification = Notification.Name("NoraFilmCue")
    static var isActive: Bool { ProcessInfo.processInfo.arguments.contains("-NoraFilm") }

    /// Seconds from launch, and what happens.
    static let timeline: [(TimeInterval, FilmCue)] = [
        (3.0, .focus(.sleep)),
        (4.6, .focus(.activity)),
        (6.2, .focus(.readiness)),
        (8.0, .openVital(.hrv)),
        (10.2, .vitalRange(7)),
        (11.8, .vitalRange(90)),
        (13.6, .closeVital),
        (15.0, .tab(.sleep)),
        (19.5, .tab(.activity)),
        (23.0, .tab(.trends)),
        (26.5, .tab(.today)),
        (27.5, .live(true)),
        (32.0, .live(false)),
        (33.0, .chat(true)),
        (39.0, .chat(false)),
        (40.0, .ring(true)),
    ]

    @MainActor
    static func run() {
        guard isActive else { return }
        let start = Date.now
        Task { @MainActor in
            for (at, cue) in timeline {
                let wait = at - Date.now.timeIntervalSince(start)
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                NotificationCenter.default.post(name: notification, object: nil, userInfo: ["cue": cue])
            }
        }
    }
}

extension Notification {
    var filmCue: FilmCue? { userInfo?["cue"] as? FilmCue }
}
