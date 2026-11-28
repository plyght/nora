@preconcurrency import ActivityKit
import Foundation

/// Mirrors the live feed onto a Live Activity (Lock Screen + Dynamic Island).
/// Updates are throttled: at most every 5 s, or sooner when the displayed number
/// changes, which keeps well inside ActivityKit's update budget.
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
            return
        }
        let changed = state.bpm != lastState?.bpm || state.hrv != lastState?.hrv
            || state.stress != lastState?.stress || state.streaming != lastState?.streaming
        guard changed, Date.now.timeIntervalSince(lastPush) >= (state.streaming ? 1 : 0) else {
            if Date.now.timeIntervalSince(lastPush) < 5 { return }
            return push(state, to: activity)
        }
        push(state, to: activity)
    }

    private func push(_ state: LiveHeartAttributes.ContentState, to activity: Activity<LiveHeartAttributes>) {
        lastPush = .now
        lastState = state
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
