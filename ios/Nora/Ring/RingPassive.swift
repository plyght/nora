import Foundation
import NoraCore

/// Passive mode: the link stays open but the ring keeps its own automatic
/// heart-rate mode (it measures, and records nights, exactly as without Nora); the
/// core only subscribes to the ring's own DAYTIME_HR readings (subscription LATEST)
/// and hands each one over as it arrives.
///
/// This is the single seam to the core's passive API. Until `NoraCore` exports it,
/// `RingPassiveSeam.run` returns at once and the connection simply idles on the open
/// link between history syncs, as before.
extension RingConnection {
    func runPassive(_ session: RingSession, key: String, feed: LiveFeed) async {
        guard RingPassiveSeam.isAvailable else { return }
        RingTrace.record("Passive session started")
        do {
            try await RingPassiveSeam.run(session, keyHex: key, listener: PassiveBridge(feed: feed))
        } catch SyncError.Interrupted {
            RingTrace.record("Passive session ended")
        } catch {
            RingTrace.record("Passive session failed error=\(RingTrace.error(error))")
        }
    }
}

nonisolated enum RingPassiveSeam {
    /// Flip to true together with the call below once the core exports it.
    static let isAvailable = false

    /// Expected core API (UniFFI), mirroring `live`:
    ///
    ///     impl RingSession {
    ///         pub async fn passive(&self, key_hex: String,
    ///                              listener: Box<dyn PassiveListener>) -> Result<(), SyncError>
    ///     }
    ///     pub trait PassiveListener: Send + Sync {
    ///         fn on_reading(&self, bpm: f64, unix_ms: f64);
    ///         fn on_state(&self, state: String);
    ///     }
    ///
    /// It must leave DAYTIME_HR's mode untouched (normally AUTOMATIC), set only the
    /// subscription to LATEST, restore the original subscription on cancel, and
    /// return `SyncError.Interrupted` when `RingSession.cancel` is called.
    static func run(_ session: RingSession, keyHex: String, listener: PassiveBridge) async throws {
        // try await session.passive(keyHex: keyHex, listener: listener)
    }
}

/// Receives the ring's own readings on a Rust worker thread. Once the core exports
/// `PassiveListener`, add `extension PassiveBridge: PassiveListener {}`.
nonisolated final class PassiveBridge: @unchecked Sendable {
    private weak var feed: LiveFeed?

    init(feed: LiveFeed) { self.feed = feed }

    func onReading(bpm: Double, unixMs: Double) {
        let at = Date(timeIntervalSince1970: unixMs / 1000)
        // Logged so on-device testing can confirm the ring's cadence.
        RingTrace.record("Passive reading bpm=\(Int(bpm.rounded())) age=\(Int(Date.now.timeIntervalSince(at)))s")
        Task { @MainActor [weak feed] in feed?.ingestPassiveReading(bpm: bpm, at: at) }
    }

    func onState(state: String) {
        RingTrace.record("Passive state=\(state)")
    }
}
