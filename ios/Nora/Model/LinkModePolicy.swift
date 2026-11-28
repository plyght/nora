import Foundation

/// What the ring link should be doing right now.
nonisolated enum LinkMode: String, Equatable, Sendable {
    /// Live heart rate (the ring's CONNECTED_LIVE mode). Only while Nora is on screen.
    case live
    /// Link open, ring left in its own automatic mode; its readings stream to the
    /// phone and history syncs keep running. The ring is free to record nights.
    case passive
    /// Let go of the ring entirely (background refresh syncs only).
    case released
}

/// The foreground/background state machine for the ring link, as a pure reducer.
///
/// Rules: live only while the scene is active, the user hasn't turned live off, and
/// someone has touched Nora in the last 30 minutes (a phone left open on the
/// nightstand drops to passive until the next touch). Anything else (inactive,
/// background, locked, a background relaunch) never runs live.
nonisolated struct LinkModeState: Equatable, Sendable {
    enum Scene: Equatable, Sendable { case active, inactive, background }

    enum Event: Equatable, Sendable {
        case scene(Scene, at: Date)
        case interaction(at: Date)
        case liveEnabled(Bool)
        /// Background behaviour: keep the link open ("Stay connected") or not.
        case stayConnected(Bool)
    }

    static let idleTimeout: TimeInterval = 30 * 60

    /// A fresh process starts in the background: a CoreBluetooth / AccessorySetupKit
    /// relaunch must never start live by itself. The scene reports `.active` when
    /// Nora is actually on screen.
    var scene: Scene = .background
    var lastInteraction: Date?
    var liveEnabled = true
    var stayConnected = true

    mutating func reduce(_ event: Event) {
        switch event {
        case .scene(let new, let at):
            // Opening Nora counts as a touch.
            if new == .active && scene != .active { lastInteraction = at }
            scene = new
        case .interaction(let at):
            if scene == .active { lastInteraction = max(lastInteraction ?? at, at) }
        case .liveEnabled(let on):
            liveEnabled = on
        case .stayConnected(let on):
            stayConnected = on
        }
    }

    func reducing(_ event: Event) -> LinkModeState {
        var copy = self
        copy.reduce(event)
        return copy
    }

    func mode(at now: Date) -> LinkMode {
        guard scene == .active else { return stayConnected ? .passive : .released }
        guard liveEnabled, let touched = lastInteraction,
              now.timeIntervalSince(touched) < Self.idleTimeout else { return .passive }
        return .live
    }

    /// When the current live lease runs out for lack of a touch (nil if not live).
    func idleDeadline(at now: Date) -> Date? {
        guard mode(at: now) == .live, let touched = lastInteraction else { return nil }
        return touched.addingTimeInterval(Self.idleTimeout)
    }
}
