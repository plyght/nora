@preconcurrency import ActivityKit
import Foundation

/// Mirrors the live feed onto a Live Activity (Lock Screen + Dynamic Island).
/// Updates are throttled to keep well inside ActivityKit's update budget: a push
/// when BPM moves by 2+ (at most every 5 s), right away when streaming or staleness
/// flips, and a 45 s heartbeat otherwise.
final class LiveActivityController {
    var enabled = UserDefaults.standard.object(forKey: "liveActivity.enabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "liveActivity.enabled")
            if !enabled { end() }
        }
    }

    private var activity: Activity<LiveHeartAttributes>?
    private var lastPush = Date.distantPast
    private var lastState: LiveHeartAttributes.ContentState?
    private var lastStale = false

    func update(bpm: Double?, stress: Double?, hrv: Double?, readingAt: Date?, streaming: Bool, finish: RingFinish) {
        guard enabled, let bpm, let readingAt, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = LiveHeartAttributes.ContentState(
            bpm: Int(bpm.rounded()), stress: stress.map { Int($0.rounded()) },
            hrv: hrv.map { Int($0.rounded()) }, streaming: streaming, updated: readingAt)

        guard let activity else {
            guard streaming else { return }
            let attrs = LiveHeartAttributes(accentHex: finish.accentHex, startedAt: .now)
            self.activity = try? Activity.request(
                attributes: attrs, content: .init(state: state, staleDate: .now.addingTimeInterval(120)))
            lastPush = .now
            lastState = state
            lastStale = Self.isStale(readingAt, now: .now)
            return
        }
        // HRV, stress and the reading time change on every beat; they ride along
        // with a push but never trigger one on their own.
        let now = Date.now
        let sincePush = now.timeIntervalSince(lastPush)
        let stale = Self.isStale(readingAt, now: now)
        let flipped = state.streaming != lastState?.streaming || stale != lastStale
        let bpmMoved = lastState.map { abs(state.bpm - $0.bpm) >= Self.bpmStep } ?? true
        guard flipped || (bpmMoved && sincePush >= Self.minInterval) || sincePush >= Self.heartbeat else { return }
        push(state, stale: stale, to: activity)
    }

    /// Smallest BPM change worth a push.
    private static let bpmStep = 2
    /// No more than one number update every this many seconds.
    private static let minInterval: TimeInterval = 5
    /// Refresh at least this often while updates keep arriving, so the time stays current.
    private static let heartbeat: TimeInterval = 45

    private static func isStale(_ readingAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(readingAt) > 30
    }

    private func push(_ state: LiveHeartAttributes.ContentState, stale: Bool, to activity: Activity<LiveHeartAttributes>) {
        lastPush = .now
        lastState = state
        lastStale = stale
        Task { await activity.update(.init(state: state, staleDate: .now.addingTimeInterval(120))) }
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        lastState = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
}

extension RingFinish {
    var accentHex: UInt32 {
        switch self {
        case .silver: 0xC7D2E0
        case .black: 0xB9BEC8
        case .stealth: 0x9EA3AC
        case .gold: 0xE9CD8F
        case .roseGold: 0xEDB7A7
        case .titanium: 0xCFC7BB
        case .ceramicWhite: 0xE9E6DF
        case .ceramicNavy: 0x9FB0D9
        case .ceramicTeal: 0x97CFCB
        case .ceramicPink: 0xF0BFBB
        }
    }
}
