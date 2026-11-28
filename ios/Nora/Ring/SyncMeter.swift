import Foundation
import Observation

/// One place every sync reports into (pairing with a key, the always-on link,
/// manual syncs), so the loading visuals can show what the ring is doing.
/// Updates from Rust arrive in bursts; the readings count is published at most
/// ~10×/s so the number ticks smoothly instead of thrashing.
@Observable
final class SyncMeter {
    static let shared = SyncMeter()

    enum Stage: Equatable {
        case idle, connecting, authenticating, reading, building

        var label: String {
            switch self {
            case .idle: ""
            case .connecting: "Finding your ring"
            case .authenticating: "Saying hello"
            case .reading: "Reading your history"
            case .building: "Building your days"
            }
        }
    }

    private(set) var stage: Stage = .idle
    /// Readings pulled from the ring so far in this sync.
    private(set) var events: Int = 0
    /// When the count last went up: drives how lively the stream looks.
    private(set) var lastIncrease: Date = .distantPast

    var isActive: Bool { stage != .idle }

    private var pending: Int?
    private var flushScheduled = false

    func begin() {
        stage = .connecting
        events = 0
        pending = nil
    }

    /// Fed by `ProgressBridge` with the Rust core's stage names.
    func report(stage raw: String, events count: UInt32) {
        switch raw {
        case "auth": stage = .authenticating
        case "setup", "time": if stage == .connecting || stage == .idle { stage = .authenticating }
        default: stage = .reading
        }
        let n = Int(count)
        guard n > events else { return }
        pending = n
        guard !flushScheduled else { return }
        flushScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            flushScheduled = false
            if let p = pending, p > events {
                events = p
                lastIncrease = .now
            }
            pending = nil
        }
    }

    /// History is in; the summary is being built from it.
    func building() { if isActive { stage = .building } }

    func end() {
        stage = .idle
        pending = nil
    }
}
