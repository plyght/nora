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
            idleWait?.cancel()
            if !liveEnabled {
                resumeLiveFromSleep()
                if syncSession == nil { liveSession?.cancel(reason: "live off") }
            }
        }
    }

    /// Slow live to brief check-ins while the wearer is likely asleep. On by default:
    /// continuous overnight streaming may keep the ring from recording its own sleep
    /// analysis. An explicit stored choice still wins.
    var sleepAwareLiveEnabled = UserDefaults.standard.object(forKey: "live.sleepAware") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(sleepAwareLiveEnabled, forKey: "live.sleepAware")
            if !sleepAwareLiveEnabled { resumeLiveFromSleep() }
        }
    }

    private(set) var sleepThrottled = false {
        didSet {
            #if os(iOS)
            if sleepThrottled != oldValue { RelayPublisher.shared.setLiveSuspended(sleepThrottled) }
            #endif
        }
    }
    private var sleepLease: ContinuousClock.Instant?
    private var sleepProbeDue: ContinuousClock.Instant?
    private var sleepRetryAfter: ContinuousClock.Instant?
    private var lastSleepEvidenceUnix: Double?
    private var sleepPauseRequested = false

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
        didSet {
            UserDefaults.standard.set(backgroundMode.rawValue, forKey: "background.mode")
            if backgroundMode != .stayLive { resumeLiveFromSleep() }
        }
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

    private var isForeground = false
    private var connectingLink: RingLink?
    private var loop: Task<Void, Never>?
    private var idleWait: Task<Void, Never>?
    private var pendingStart: (() -> Void)?
    private var syncSession: RingSession?
    private var syncTask: Task<Void, Never>?
    private var liveSession: RingSession?
    private var startLiveHistory: (() -> Void)?
    private var syncRequested = false {
        didSet {
            if !syncRequested { syncRequestedAt = nil }
            else if syncRequestedAt == nil { syncRequestedAt = .now }
        }
    }
    /// When the pending sync was first asked for; drives the live-not-ready fallback.
    private var syncRequestedAt: ContinuousClock.Instant?
    /// Set when live never reached "ready" in time for a requested sync: the live
    /// session is cancelled and the loop runs a plain sync on the open link instead.
    private var liveFallbackToSync = false
    private var syncWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// Reconnect backoff in seconds. Reset only once the link proved useful (live
    /// delivered beats, or a history sync completed), not merely on connect.
    private var reconnectBackoff = 2.0

    /// How long a requested sync waits for live to become ready before falling back.
    static let liveReadyTimeout: Duration = .seconds(15)
    /// Upper bound on how long `syncNow()` keeps its caller waiting.
    static let syncNowTimeout: Duration = .seconds(60)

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

    func setForeground(_ foreground: Bool) {
        isForeground = foreground
        if foreground { resumeLiveFromSleep() }
        connectingLink?.setForegroundRecoveryEnabled(foreground)
    }

    func stop() {
        resumeLiveFromSleep()
        pendingStart = nil
        loop?.cancel()
        idleWait?.cancel()
        syncRequested = false
        syncTask?.cancel()
        if let syncSession, syncSession !== liveSession {
            syncSession.cancel(reason: "app inactive")
        }
        liveSession?.cancel(reason: "app inactive")
        finishWaiters()
    }

    func resumeLiveFromSleep() {
        if sleepThrottled {
            idleWait?.cancel()
            RingTrace.record("Sleep check-ins ended")
        }
        sleepThrottled = false
        sleepLease = nil
        sleepProbeDue = nil
        sleepRetryAfter = ContinuousClock.now + .seconds(300)
    }

    func updateSleepThrottle(_ evidence: RingSleepEvidence?, feed: LiveFeed) {
        guard sleepAwareLiveEnabled, liveEnabled, backgroundMode == .stayLive, !isForeground else { return }
        let now = Date.now
        let clock = ContinuousClock.now
        guard let evidence, lastSleepEvidenceUnix != evidence.evaluatedUnix else { return }
        lastSleepEvidenceUnix = evidence.evaluatedUnix
        if sleepThrottled {
            guard SleepLivePolicy.canStayAsleep(evidence, now: now),
                  let probe = sleepProbeDue, clock < probe else {
                resumeLiveFromSleep()
                return
            }
            sleepLease = clock + .seconds(360)
            return
        }
        guard sleepRetryAfter.map({ clock >= $0 }) ?? true,
              SleepLivePolicy.shouldSlow(evidence, now: now, hour: Calendar.current.component(.hour, from: now),
                                         recentPulse: feed.lastReadingAt, trace: feed.trace) else { return }
        sleepThrottled = true
        RingTrace.record("Sleep check-ins started motion=\(evidence.motion.rawValue) ringState=\(evidence.ringState.rawValue) sleepTemperature=\(evidence.nocturnalTemperature)")
        sleepLease = clock + .seconds(360)
        sleepProbeDue = clock + .seconds(1200)
        if syncSession == nil { interruptLiveForSleep() }
    }

    private func interruptLiveForSleep() {
        guard let liveSession else { return }
        sleepPauseRequested = true
        liveSession.cancel(reason: "sleep check-in")
    }

    private func wakeIdleWait() {
        idleWait?.cancel()
    }

    private func expireSleepThrottle() {
        guard sleepThrottled else { return }
        let now = ContinuousClock.now
        if sleepLease.map({ now >= $0 }) == true || sleepProbeDue.map({ now >= $0 }) == true {
            resumeLiveFromSleep()
        }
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
        idleWait?.cancel()
        startLiveHistory?()
        return true
    }

    /// Sync now (pull-to-refresh). Interrupts live briefly; returns when done.
    /// Always returns: at the latest after `syncNowTimeout`, even if the ring never answers.
    func syncNow() async {
        guard let loop, !loop.isCancelled else { return }
        requestSync()
        let id = UUID()
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: Self.syncNowTimeout) } catch { return }
            guard let self, let waiter = self.syncWaiters.removeValue(forKey: id) else { return }
            RingTrace.record("Sync request timed out")
            waiter.resume()
        }
        await withCheckedContinuation { syncWaiters[id] = $0 }
        timeout.cancel()
    }

    // MARK: Loop

    private func run(key: String, feed: LiveFeed, baseline: @escaping () -> Baselines,
                     onSynced: @escaping () async -> Void) async {
        var connectedAt: ContinuousClock.Instant?
        while !Task.isCancelled {
            phase = .connecting
            let link = RingLink(preferredID: RingService.peripheralID, restorable: true)
            let slot = SessionSlot()
            connectingLink = link
            link.setForegroundRecoveryEnabled(isForeground)
            defer { connectingLink = nil }
            do {
                // Known ring: wait for it indefinitely (pending connect survives suspension).
                let connected = try await link.connect(timeout: RingService.peripheralID == nil ? 20 : nil)
                connectingLink = nil
                connectedAt = .now
                RingService.peripheralID = connected.id
                activeLink = link
                locator?.ringConnected()
                let pump = Task.detached { [weak self] in
                    for await frame in link.frames { slot.push(frame) }
                    if !Task.isCancelled {
                        slot.close()
                        await self?.wakeIdleWait()
                    }
                }
                defer {
                    pump.cancel()
                    link.disconnect()
                    activeLink = nil
                    if sleepThrottled { resumeLiveFromSleep() }
                    locator?.ringDisconnected()
                }
                // Reopening shortly after a sync? Go live immediately; history can wait
                // for the next resync tick.
                var historyDue = !hasFreshHistory

                while !Task.isCancelled, !slot.isClosed {
                    expireSleepThrottle()
                    if liveEnabled && !sleepThrottled {
                        if historyDue { syncRequested = true }

                        // 2. Live until the next resync (or until asked to sync / stop).
                        let session = RingSession(writer: LinkWriter(link))
                        slot.set(session)
                        try await runLive(session, key: key, feed: feed, baseline: baseline,
                                          onSynced: onSynced)
                        if liveFallbackToSync, !Task.isCancelled, !slot.isClosed {
                            // Live never came up, so the requested sync couldn't ride on
                            // it: run it the plain way so history (and syncNow) move on.
                            liveFallbackToSync = false
                            let session = RingSession(writer: LinkWriter(link))
                            slot.set(session)
                            syncSession = session
                            defer {
                                syncSession = nil
                                finishWaiters()
                            }
                            try await syncHistory(session, key: key, onSynced: onSynced)
                            historyDue = !hasFreshHistory
                            continue
                        }
                        liveFallbackToSync = false
                        if liveEnabled, !sleepThrottled, !sleepPauseRequested, !Task.isCancelled {
                            throw RingLinkError.disconnected
                        }
                        historyDue = !hasFreshHistory
                    } else {
                        // 1. Incremental history sync.
                        if historyDue || syncRequested {
                            let session = RingSession(writer: LinkWriter(link))
                            slot.set(session)
                            syncSession = session
                            defer {
                                syncSession = nil
                                finishWaiters()
                            }
                            try await syncHistory(session, key: key, onSynced: onSynced)
                        }
                        if Task.isCancelled { break }
                        phase = .paused
                        // Idle on the open link until it's time to sync again.
                        let until = ContinuousClock.now + Self.resyncInterval
                        while !Task.isCancelled, !slot.isClosed, !syncRequested,
                              (!liveEnabled || sleepThrottled), ContinuousClock.now < until {
                            let deadline = min(until, sleepLease ?? until, sleepProbeDue ?? until)
                            let waiting = Task<Void, Never> {
                                try? await Task.sleep(until: deadline, tolerance: .seconds(1), clock: .continuous)
                            }
                            idleWait = waiting
                            await waiting.value
                            idleWait = nil
                            expireSleepThrottle()
                        }
                        historyDue = !liveEnabled || sleepThrottled || !hasFreshHistory
                    }
                }
                if slot.isClosed, !Task.isCancelled { throw RingLinkError.disconnected }
            } catch {
                if Task.isCancelled { break }
                lastError = error.localizedDescription
                phase = .retrying(error.localizedDescription)
                SyncMeter.shared.end()
                finishWaiters()
                // A link that stayed up a while just dropped: retry immediately (iOS
                // may already be auto-reconnecting). One that fails right after
                // connecting keeps backing off, so a failing ring can't loop all night.
                let upFor = connectedAt.map { ContinuousClock.now - $0 }
                connectedAt = nil
                if let upFor, upFor >= .seconds(30) {
                    try? await Task.sleep(for: .milliseconds(300))
                } else {
                    RingTrace.record("Ring retry in \(Int(reconnectBackoff))s")
                    try? await Task.sleep(for: .seconds(reconnectBackoff))
                    reconnectBackoff = min(reconnectBackoff * 2, 60)
                }
            }
        }
        phase = .off
        SyncMeter.shared.end()
        finishWaiters()
    }

    private func runLive(_ session: RingSession, key: String, feed: LiveFeed,
                         baseline: () -> Baselines, onSynced: @escaping () async -> Void) async throws {
        liveSession = session
        sleepPauseRequested = false
        liveFallbackToSync = false
        phase = .live
        let startingBeats = feed.beatCount
        let feedSession = feed.attach(stop: { [weak self] in self?.liveEnabled = false })
        // A requested sync rides on live only once live reports "ready" (which sets
        // `startLiveHistory`). If that doesn't happen in time, drop live and let the
        // loop sync the plain way, so pull-to-refresh and history never stall.
        let readyWatchdog = Task { [weak self, weak session] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2), tolerance: .seconds(1)) }
                catch { return }
                guard let self, let session, self.liveSession === session,
                      self.startLiveHistory == nil else { return }
                if let at = self.syncRequestedAt, ContinuousClock.now - at >= Self.liveReadyTimeout {
                    RingTrace.record("Live not ready for requested sync; syncing without live")
                    self.liveFallbackToSync = true
                    session.cancel(reason: "sync fallback")
                    return
                }
            }
        }
        let timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.resyncInterval) }
                catch { return }
                guard !Task.isCancelled else { return }
                self?.requestSync()
            }
        }
        let listener = LiveBridge(feed: feed, sessionID: feedSession, traceLink: activeLink) { [weak self, weak session] in
            guard let self, let session, self.liveSession === session else { return }
            self.startLiveHistory = { [weak self, weak session] in
                guard let self, let session else { return }
                self.startHistoryWhileLive(session, key: key, feed: feed, onSynced: onSynced)
            }
            self.startLiveHistory?()
        }
        let base = baseline()
        let result: Result<Void, Error>
        do {
            _ = try await session.live(
                keyHex: key,
                baseline: LiveBaseline(restingHr: base.restingHR, rmssdMs: base.hrv),
                withMotion: false, listener: listener)
            result = .success(())
        } catch SyncError.Interrupted {
            // resync / stop / live toggled off — all expected
            result = .success(())
        } catch {
            result = .failure(error)
        }
        timer.cancel()
        readyWatchdog.cancel()
        startLiveHistory = nil
        liveSession = nil
        if let syncTask {
            syncTask.cancel()
            session.cancel(reason: "live ended")
            await syncTask.value
        }
        feed.detach()
        if feed.beatCount > startingBeats { reconnectBackoff = 2 }
        try result.get()
    }

    private func startHistoryWhileLive(_ session: RingSession, key: String, feed: LiveFeed,
                                       onSynced: @escaping () async -> Void) {
        guard let loop, !loop.isCancelled, liveEnabled, liveSession === session,
              syncRequested, syncSession == nil else { return }
        syncSession = session
        syncTask = Task {
            defer {
                syncTask = nil
                syncSession = nil
                finishWaiters()
                if !Task.isCancelled {
                    phase = .live
                    if !liveEnabled { session.cancel(reason: "live off") }
                    else if sleepThrottled { interruptLiveForSleep() }
                }
            }
            do { try await syncHistory(session, key: key, feed: feed, onSynced: onSynced) }
            catch {
                if !Task.isCancelled { lastError = error.localizedDescription }
            }
        }
    }

    private func syncHistory(_ session: RingSession, key: String, feed: LiveFeed? = nil,
                             onSynced: () async -> Void) async throws {
        try Task.checkCancellation()
        let meter = SyncMeter.shared
        let startingBeats = feed?.beatCount
        syncRequested = false
        meter.begin()
        RingTrace.record("History sync started")
        defer { meter.end() }
        phase = .syncing("Syncing")
        _ = try await session.sync(
            dbPath: RingService.databaseURL.path, keyHex: key,
            progress: ProgressBridge { [weak self, weak session] stage, _, events in
                guard let self, let session, self.syncSession === session else { return }
                meter.report(stage: stage, events: events)
                guard stage == "sync", events > 0 else { return }
                self.phase = .syncing("Syncing \(events.formatted())")
            })
        try Task.checkCancellation()
        meter.building()
        if let feed, let startingBeats {
            RingTrace.record("History sync received liveBeats=\(max(0, feed.beatCount - startingBeats))")
        } else {
            RingTrace.record("History sync received")
        }
        let syncedAt = Date.now
        lastSync = syncedAt
        lastError = nil
        reconnectBackoff = 2
        UserDefaults.standard.set(syncedAt, forKey: "ring.lastSync")
        locator?.ringStillConnected()
        await onSynced()
    }

    private func finishWaiters() {
        let waiters = syncWaiters.values
        syncWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

/// Routes inbound BLE frames to whichever Rust session currently owns the link.
nonisolated final class SessionSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var session: RingSession?
    private var closed = false

    var isClosed: Bool { lock.withLock { closed } }

    func set(_ s: RingSession) {
        let accepted = lock.withLock {
            guard !closed else { return false }
            session = s
            return true
        }
        if !accepted { s.cancel(reason: "Bluetooth link closed") }
    }

    func close() {
        let current = lock.withLock {
            closed = true
            let current = session
            session = nil
            return current
        }
        current?.cancel(reason: "Bluetooth link closed")
    }

    func push(_ frame: Data) {
        let s = lock.withLock { session }
        s?.pushFrame(data: frame)
    }
}
