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
    private var pendingStart: (() -> Void)?
    private var syncSession: RingSession?
    private var liveSession: RingSession?
    private var syncRequested = false
    private var syncWaiters: [CheckedContinuation<Void, Never>] = []

    // MARK: Control

    func start(feed: LiveFeed, baseline: @escaping () -> Baselines, onSynced: @escaping () async -> Void) {
        if let loop {
            if loop.isCancelled {
                pendingStart = { [weak self] in
                    self?.start(feed: feed, baseline: baseline, onSynced: onSynced)
                }
            }
            return
        }
        guard let key = Keychain.loadKey() else { return }
        lastSync = RingService.lastSync
        loop = Task {
            await run(key: key, feed: feed, baseline: baseline, onSynced: onSynced)
            loop = nil
            let restart = pendingStart
            pendingStart = nil
            restart?()
        }
    }

    func stop() {
        pendingStart = nil
        loop?.cancel()
        syncRequested = false
        syncSession?.cancel(reason: "app inactive")
        liveSession?.cancel(reason: "app inactive")
        finishWaiters()
    }

    private var hasFreshHistory: Bool {
        guard let lastSync = RingService.lastSync else { return false }
        return Date.now.timeIntervalSince(lastSync) < 120
    }

    func requestForegroundSync() -> Bool {
        if let lastSync = RingService.lastSync, Date.now.timeIntervalSince(lastSync) < 10 { return false }
        return requestSync()
    }

    @discardableResult
    private func requestSync() -> Bool {
        guard syncSession == nil, !syncRequested else { return false }
        syncRequested = true
        liveSession?.cancel(reason: "sync requested")
        return true
    }

    /// Sync now (pull-to-refresh). Interrupts live briefly; returns when done.
    func syncNow() async {
        guard let loop, !loop.isCancelled else { return }
        requestSync()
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
                var skipSync = hasFreshHistory

                while !Task.isCancelled {
                    // 1. Incremental history sync.
                    if !skipSync || syncRequested {
                        let sync = RingSession(writer: LinkWriter(link))
                        let meter = SyncMeter.shared
                        syncSession = sync
                        meter.begin()
                        RingTrace.record("History sync started")
                        defer {
                            syncSession = nil
                            meter.end()
                        }
                        slot.set(sync)
                        phase = .syncing("Syncing")
                        _ = try await sync.sync(
                            dbPath: RingService.databaseURL.path, keyHex: key,
                            progress: ProgressBridge { [weak self, weak sync] stage, _, events in
                                guard let self, let sync, self.syncSession === sync else { return }
                                meter.report(stage: stage, events: events)
                                guard stage == "sync", events > 0 else { return }
                                self.phase = .syncing("Syncing \(events.formatted())")
                            })
                        if Task.isCancelled { break }
                        meter.building()
                        RingTrace.record("History sync received")
                        lastSync = .now
                        lastError = nil
                        UserDefaults.standard.set(Date.now, forKey: "ring.lastSync")
                        syncRequested = false
                        locator?.ringStillConnected()
                        await onSynced()
                        finishWaiters()
                    }
                    skipSync = false
                    if Task.isCancelled { break }

                    // 2. Live until the next resync (or until asked to sync / stop).
                    if liveEnabled {
                        let live = RingSession(writer: LinkWriter(link))
                        slot.set(live)
                        liveSession = live
                        phase = .live
                        let feedSession = feed.attach(stop: { [weak self] in self?.liveEnabled = false })
                        let timer = Task {
                            try? await Task.sleep(for: Self.resyncInterval)
                            live.cancel(reason: "resync")
                        }
                        defer {
                            timer.cancel()
                            liveSession = nil
                            feed.detach()
                        }
                        let base = baseline()
                        do {
                            _ = try await live.live(
                                keyHex: key,
                                baseline: LiveBaseline(restingHr: base.restingHR, rmssdMs: base.hrv),
                                withMotion: false, listener: LiveBridge(feed: feed, sessionID: feedSession))
                        } catch SyncError.Interrupted {
                            // resync / stop / live toggled off — all expected
                        }
                        skipSync = !liveEnabled && hasFreshHistory
                    } else {
                        phase = .paused
                        // Idle on the open link until it's time to sync again.
                        let until = ContinuousClock.now + Self.resyncInterval
                        while !Task.isCancelled, !syncRequested, !liveEnabled, ContinuousClock.now < until {
                            try? await Task.sleep(for: .seconds(1))
                        }
                        skipSync = liveEnabled && hasFreshHistory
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
