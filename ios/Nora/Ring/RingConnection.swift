import Foundation
import NoraCore
import Observation

/// The always-on link while Nora is open. No buttons: it connects on its own,
/// pulls whatever is new, then streams live heart rate, and every few minutes
/// folds in a fresh incremental sync so steps/HRV/SpO₂/temperature stay current.
/// It reconnects with backoff if the ring wanders off, and lets go entirely when
/// the app leaves the foreground (the ring goes back to background logging).
///
/// One BLE link carries a sequence of short-lived Rust `RingSession`s — sync, live,
/// sync, live… — and the link's frame pump forwards to whichever is current.
@Observable
final class RingConnection {
    enum Phase: Equatable {
        case off
        case connecting
        case syncing(String)
        case live
        case paused
        case retrying(String)

        var label: String {
            switch self {
            case .off: "Not connected"
            case .connecting: "Connecting"
            case .syncing(let s): s
            case .live: "Live"
            case .paused: "Connected"
            case .retrying: "Looking for your ring"
            }
        }
    }

    private(set) var phase: Phase = .off
    private(set) var lastSync: Date? = RingService.lastSync
    private(set) var lastError: String?

    /// Whether live heart rate streams between syncs. On by default — that's the point.
    var liveEnabled = UserDefaults.standard.object(forKey: "live.enabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(liveEnabled, forKey: "live.enabled")
            if !liveEnabled { liveSession?.cancel(reason: "live off") }
        }
    }

    var isRunning: Bool { loop != nil }

    /// What happens when Nora leaves the screen.
    enum BackgroundMode: String, CaseIterable, Identifiable {
        /// Keep the link: live heart rate and periodic syncs continue in the background.
        case stayLive
        /// Release the ring; rely on background refresh syncs.
        case saveBattery
        var id: String { rawValue }
        var title: String { self == .stayLive ? "Stay live" : "Save battery" }
        var detail: String {
            self == .stayLive
                ? "Keeps streaming and syncing when Nora is closed. Uses more ring and phone battery."
                : "Lets the ring rest when Nora is closed and syncs every so often."
        }
    }

    var backgroundMode = BackgroundMode(rawValue: UserDefaults.standard.string(forKey: "background.mode") ?? "") ?? .stayLive {
        didSet { UserDefaults.standard.set(backgroundMode.rawValue, forKey: "background.mode") }
    }

    /// How often the live stream pauses for an incremental history sync.
    static let resyncInterval: Duration = .seconds(300)

    /// Notified of link up/down so the last-seen location stays right.
    var locator: RingLocator?
    /// The live BLE link, for RSSI reads by the ring finder.
    private(set) var activeLink: RingLink?

    var isConnected: Bool {
        switch phase {
        case .syncing, .live, .paused: true
        default: false
        }
    }

    /// RSSI of the connected link, if any.
    func rssi() async -> Double? { await activeLink?.readRSSI() }

    private var loop: Task<Void, Never>?
    private var liveSession: RingSession?
    private var syncRequested = false
    private var syncWaiters: [CheckedContinuation<Void, Never>] = []

    // MARK: Control

    func start(feed: LiveFeed, baseline: @escaping () -> Baselines, onSynced: @escaping () async -> Void) {
        guard loop == nil, let key = Keychain.loadKey() else { return }
        loop = Task { await run(key: key, feed: feed, baseline: baseline, onSynced: onSynced) }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        liveSession?.cancel(reason: "app inactive")
        finishWaiters()
    }

    /// Sync now (pull-to-refresh). Interrupts live briefly; returns when done.
    func syncNow() async {
        guard loop != nil else { return }
        syncRequested = true
        liveSession?.cancel(reason: "sync requested")
        await withCheckedContinuation { syncWaiters.append($0) }
    }

    // MARK: Loop

    private func run(key: String, feed: LiveFeed, baseline: @escaping () -> Baselines,
                     onSynced: @escaping () async -> Void) async {
        var backoff = 2.0
        var wasConnected = false
        while !Task.isCancelled {
            phase = .connecting
            let link = RingLink(preferredID: RingService.peripheralID, restorable: true)
            let slot = SessionSlot()
            do {
                // Known ring: wait for it indefinitely (pending connect survives suspension).
                let connected = try await link.connect(timeout: RingService.peripheralID == nil ? 20 : nil)
                wasConnected = true
                RingService.peripheralID = connected.id
                activeLink = link
                locator?.ringConnected()
                let pump = Task.detached { for await f in link.frames { slot.push(f) } }
                defer {
                    pump.cancel()
                    link.disconnect()
                    activeLink = nil
                    locator?.ringDisconnected()
                }
                backoff = 2
                // Reopening shortly after a sync? Go live immediately; history can wait
                // for the next resync tick.
                var skipSync = lastSync.map { Date.now.timeIntervalSince($0) < 120 } ?? false

                while !Task.isCancelled {
                    // 1. Incremental history sync.
                    if skipSync && !syncRequested {
                        skipSync = false
                    } else {
                    skipSync = false
                    let sync = RingSession(writer: LinkWriter(link))
                    slot.set(sync)
                    phase = .syncing("Syncing")
                    SyncMeter.shared.begin()
                    _ = try await sync.sync(
                        dbPath: RingService.databaseURL.path, keyHex: key,
                        progress: ProgressBridge { [weak self] stage, _, events in
                            SyncMeter.shared.report(stage: stage, events: events)
                            guard stage == "sync", events > 0 else { return }
                            self?.phase = .syncing("Syncing \(events.formatted())")
                        })
                    SyncMeter.shared.building()
                    lastSync = .now
                    lastError = nil
                    UserDefaults.standard.set(Date.now, forKey: "ring.lastSync")
                    syncRequested = false
                    locator?.ringStillConnected()
                    await onSynced()
                    SyncMeter.shared.end()
                    finishWaiters()
                    }
                    if Task.isCancelled { break }

                    // 2. Live until the next resync (or until asked to sync / stop).
                    if liveEnabled {
                        let live = RingSession(writer: LinkWriter(link))
                        slot.set(live)
                        liveSession = live
                        phase = .live
                        feed.attach(stop: { [weak self] in self?.liveEnabled = false })
                        let timer = Task {
                            try? await Task.sleep(for: Self.resyncInterval)
                            live.cancel(reason: "resync")
                        }
                        let base = baseline()
                        do {
                            _ = try await live.live(
                                keyHex: key,
                                baseline: LiveBaseline(restingHr: base.restingHR, rmssdMs: base.hrv),
                                withMotion: false, listener: LiveBridge(feed: feed))
                        } catch SyncError.Interrupted {
                            // resync / stop / live toggled off — all expected
                        }
                        timer.cancel()
                        liveSession = nil
                        feed.detach()
                    } else {
                        phase = .paused
                        // Idle on the open link until it's time to sync again.
                        let until = ContinuousClock.now + Self.resyncInterval
                        while !Task.isCancelled, !syncRequested, !liveEnabled, ContinuousClock.now < until {
                            try? await Task.sleep(for: .seconds(1))
                        }
                    }
                }
            } catch {
                if Task.isCancelled { break }
                lastError = error.localizedDescription
                phase = .retrying(error.localizedDescription)
                SyncMeter.shared.end()
                finishWaiters()
                // A link that was up just dropped: retry immediately (iOS may already
                // be auto-reconnecting). Only back off when connecting itself fails.
                if wasConnected {
                    wasConnected = false
                    try? await Task.sleep(for: .milliseconds(300))
                } else {
                    try? await Task.sleep(for: .seconds(backoff))
                    backoff = min(backoff * 2, 60)
                }
            }
        }
        phase = .off
        SyncMeter.shared.end()
        finishWaiters()
    }

    private func finishWaiters() {
        let waiters = syncWaiters
        syncWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

/// Routes inbound BLE frames to whichever Rust session currently owns the link.
nonisolated final class SessionSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var session: RingSession?

    func set(_ s: RingSession) { lock.withLock { session = s } }

    func push(_ frame: Data) {
        let s = lock.withLock { session }
        s?.pushFrame(data: frame)
    }
}
