import Foundation
import NoraCore
import Observation

/// Owns every conversation with the physical ring. Each operation opens a link,
/// runs one Rust `RingSession` over it, and always closes the link afterwards.
@Observable
final class RingService {
    enum Activity: Equatable {
        case idle
        case pairing
        case syncing(String)
        case live
    }

    private(set) var activity: Activity = .idle
    private(set) var lastError: String?

    private var liveSession: RingSession?
    private var liveLink: RingLink?

    static var databaseURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ring.sqlite")
    }

    private var peripheralID: UUID? {
        get { UserDefaults.standard.string(forKey: "ring.peripheral").flatMap(UUID.init) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "ring.peripheral") }
    }

    // MARK: Pair

    /// Pairs a factory-reset ring (minting a key) or verifies a supplied key.
    /// Returns the ring's serial; the key is saved to the Keychain before returning.
    func pair(existingKey: String?) async throws -> String {
        activity = .pairing
        defer { activity = .idle }
        return try await withSession { session in
            if let key = existingKey {
                // A key from the official app: prove it authenticates by syncing.
                _ = try await session.sync(dbPath: Self.databaseURL.path, keyHex: key,
                                           progress: ProgressBridge { _, _, _ in })
                try Keychain.saveKey(key)
                return "Ring"
            }
            let report = try await session.pair(existingKeyHex: nil)
            try Keychain.saveKey(report.keyHex)
            return report.serial
        }
    }

    // MARK: Sync

    @discardableResult
    func sync() async throws -> SyncReport {
        guard let key = Keychain.loadKey() else { throw ServiceError.notPaired }
        guard activity == .idle else { throw ServiceError.busy }
        activity = .syncing("Connecting")
        defer { activity = .idle }
        do {
            let report = try await withSession { session in
                try await session.sync(dbPath: Self.databaseURL.path, keyHex: key,
                                       progress: ProgressBridge { [weak self] stage, _, events in
                                           self?.activity = .syncing(Self.describe(stage: stage, events: events))
                                       })
            }
            lastError = nil
            UserDefaults.standard.set(Date.now, forKey: "ring.lastSync")
            return report
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    static var lastSync: Date? { UserDefaults.standard.object(forKey: "ring.lastSync") as? Date }

    private static func describe(stage: String, events: UInt32) -> String {
        switch stage {
        case "auth": "Authenticating"
        case "setup", "time": "Preparing"
        case "sync": events > 0 ? "Syncing \(events.formatted()) readings" : "Syncing"
        default: "Syncing"
        }
    }

    // MARK: Live

    func startLive(feed: LiveFeed, baseline: Baselines) {
        guard let key = Keychain.loadKey() else {
            feed.update(state: .failed("Pair a ring to go live"))
            return
        }
        guard activity == .idle else { return }
        activity = .live
        feed.begin(stop: { [weak self] in self?.stopLive() })
        let link = RingLink(preferredID: peripheralID)
        liveLink = link
        Task {
            defer { self.activity = .idle; self.liveSession = nil; self.liveLink = nil }
            do {
                let connected = try await link.connect()
                peripheralID = connected.id
                let session = RingSession(writer: LinkWriter(link))
                liveSession = session
                let pump = Task.detached { for await f in link.frames { session.pushFrame(data: f) } }
                defer { pump.cancel(); link.disconnect() }
                _ = try await session.live(
                    keyHex: key,
                    baseline: LiveBaseline(restingHr: baseline.restingHR, rmssdMs: baseline.hrv),
                    withMotion: false,
                    listener: LiveBridge(feed: feed)
                )
            } catch {
                if feed.isActive { feed.update(state: .failed(error.localizedDescription)) }
            }
        }
    }

    func stopLive() {
        liveSession?.cancel(reason: "closed")
    }

    // MARK: Plumbing

    private func withSession<T>(_ body: (RingSession) async throws -> T) async throws -> T {
        let link = RingLink(preferredID: peripheralID)
        let connected = try await link.connect()
        peripheralID = connected.id
        let session = RingSession(writer: LinkWriter(link))
        let pump = Task.detached { for await f in link.frames { session.pushFrame(data: f) } }
        defer {
            pump.cancel()
            link.disconnect()
        }
        return try await body(session)
    }

    func forget() {
        Keychain.deleteKey()
        peripheralID = nil
        try? FileManager.default.removeItem(at: Self.databaseURL)
        UserDefaults.standard.removeObject(forKey: "ring.lastSync")
    }

    enum ServiceError: LocalizedError {
        case notPaired, busy
        var errorDescription: String? {
            switch self {
            case .notPaired: "No ring is paired yet."
            case .busy: "The ring is busy — try again in a moment."
            }
        }
    }
}

// MARK: - Rust callback bridges (called on Rust worker threads)

nonisolated final class ProgressBridge: SyncProgressListener, @unchecked Sendable {
    private let handler: @MainActor (String, UInt64, UInt32) -> Void
    init(_ handler: @escaping @MainActor (String, UInt64, UInt32) -> Void) { self.handler = handler }

    func onProgress(stage: String, bytesLeft: UInt64, eventsSynced: UInt32) {
        let h = handler
        Task { @MainActor in h(stage, bytesLeft, eventsSynced) }
    }
}

nonisolated final class LiveBridge: LiveListener, @unchecked Sendable {
    private weak var feed: LiveFeed?
    init(feed: LiveFeed) { self.feed = feed }

    func onBeat(beat: LiveBeat) {
        let box = UncheckedBox(beat)
        Task { @MainActor [weak feed] in feed?.ingest(box.value) }
    }

    func onMotion(motion: LiveMotion) {}

    func onState(state: String) {
        Task { @MainActor [weak feed] in
            switch state {
            case "auth", "starting": feed?.update(state: .connecting)
            case "streaming": feed?.update(state: .streaming)
            case "no_signal": feed?.update(state: .noSignal)
            default: break
            }
        }
    }
}

/// Carries a value the generated (Swift 5) bindings didn't mark Sendable across to
/// the main actor. Only used for plain value records.
nonisolated struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
