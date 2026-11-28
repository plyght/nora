import Foundation
import NoraCore

/// Passive mode: the link stays open but the ring keeps its own automatic
/// heart-rate mode (it measures, and records nights, exactly as without Nora); the
/// core only adds the LATEST bit to the DAYTIME_HR subscription, forwards each
/// reading the ring takes on its own, and restores the subscription on the way out.
extension RingConnection {
    /// Runs until `RingSession.stopPassive()` (or the session is cancelled / the link
    /// drops). Returns false when passive couldn't run, so the caller can make sure
    /// the ring is rested some other way.
    func runPassive(_ session: RingSession, key: String, feed: LiveFeed) async -> Bool {
        RingTrace.record("Passive session started")
        do {
            let summary = try await session.passive(keyHex: key, dbPath: RingService.databaseURL.path,
                                                    listener: PassiveBridge(feed: feed))
            RingTrace.record("Passive session ended readings=\(summary.readings) beats=\(summary.beats) mode=\(summary.mode) subscriptionChanged=\(summary.subscriptionChanged)")
            return true
        } catch SyncError.Interrupted {
            RingTrace.record("Passive session interrupted")
            return true
        } catch {
            RingTrace.record("Passive session failed error=\(RingTrace.error(error))")
            return false
        }
    }

    /// The "lost night" watchdog: puts a leftover live mode (or a crashed passive
    /// subscription) back to the ring's own rest state. For when live isn't intended
    /// and neither live nor passive runs on `session`.
    func ensureRested(_ session: RingSession, key: String) async {
        do {
            let features = try await session.ensureRested(keyHex: key, dbPath: RingService.databaseURL.path)
            RingTrace.record("Ring rest check " + Self.describe(features))
        } catch {
            RingTrace.record("Ring rest check failed error=\(RingTrace.error(error))")
        }
    }
}

/// Receives the ring's own readings on a Rust worker thread.
nonisolated final class PassiveBridge: PassiveListener, @unchecked Sendable {
    private weak var feed: LiveFeed?

    init(feed: LiveFeed) { self.feed = feed }

    func onReading(reading: PassiveReading) {
        let at = Date(timeIntervalSince1970: reading.unixMs / 1000)
        // Logged so on-device testing can confirm the ring's cadence.
        RingTrace.record("Passive reading bpm=\(reading.bpm.map(String.init) ?? "-") ibi=\(reading.ibiMs.map(String.init) ?? "-") status=\(reading.ringStatus) state=\(reading.ringState) timeSince=\(reading.timeSince)")
        guard let bpm = reading.bpm, bpm > 0 else { return }
        let value = Double(bpm)
        Task { @MainActor [weak feed] in feed?.ingestPassiveReading(bpm: value, at: at) }
    }

    func onState(state: String) {
        RingTrace.record("Passive state=\(state)")
    }
}
