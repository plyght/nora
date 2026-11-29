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
///
/// Handover between sessions on one link (live → passive, passive → live,
/// live → fallback sync, …):
/// 1. The old session's call returns only after its teardown is confirmed: the
///    core awaits the ring's ack for every restore write (≤ 3 s each).
/// 2. All sessions on a link share ONE `LinkWriter`, and `RingLink.write` is a FIFO,
///    so writes never overlap; `LinkHandover.begin` awaits `writer.idle()` (every
///    queued write acknowledged), then settles ~300 ms so late replies still reach
///    the old session.
/// 3. Only then does the slot route inbound frames to the new session.
/// A live session that ends on its own while live is still wanted (setup error) is
/// retried once on the same link; a second failure rests the ring on the open link
/// and holds live for `liveRetryHold`. Only a real link loss rebuilds the link, and
/// any session that worked resets the reconnect backoff.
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

    /// Whether live heart rate streams while Nora is on screen. On by default.
    var liveEnabled = UserDefaults.standard.object(forKey: "live.enabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(liveEnabled, forKey: "live.enabled")
            if liveEnabled { if liveIntended { wakeIdleWait() } }
            else { endLive(reason: "live off") }
        }
    }

    /// Whether live may run right now: set from `LinkModeState` (Nora's scene is
    /// active and someone touched it recently). Off, the link stays passive: the ring
    /// keeps its own automatic mode and is free to record the night. A fresh process
    /// (e.g. a background relaunch) starts without it on iOS.
    #if os(iOS)
    private(set) var liveIntended = false
    #else
    private(set) var liveIntended = true
    #endif

    func setLiveIntended(_ intended: Bool) {
        guard intended != liveIntended else { return }
        liveIntended = intended
        RingTrace.record("Live intended=\(intended)")
        #if os(iOS)
        RelayPublisher.shared.setLiveSuspended(!intended)
        #endif
        if intended {
            // Back on screen: a fresh attempt, even if live was being held.
            liveHeldUntil = nil
            // Leave the passive wait right away: open → live in one round-trip.
            wakeIdleWait()
        } else {
            endLive(reason: "not on screen")
        }
    }

    /// Live streams only while both the user and the app state allow it.
    private var liveAllowed: Bool { liveEnabled && liveIntended }
    private var livePauseRequested = false
    /// After live failed twice in a row on an open link, it waits until this
    /// instant (the link stays passive meanwhile) instead of hammering the ring.
    private var liveHeldUntil: ContinuousClock.Instant?
    /// Whether the loop should run live now: allowed and not being held.
    private var liveWanted: Bool {
        guard liveAllowed else { return false }
        guard let liveHeldUntil else { return true }
        return ContinuousClock.now >= liveHeldUntil
    }
    /// Set once the current live session reported "ready".
    private var liveWasReady = false
    static let liveRetryHold: Duration = .seconds(30)

    var isRunning: Bool { loop != nil }

    /// What happens when Nora leaves the screen. (Raw values kept for stored settings.)
    enum BackgroundMode: String, CaseIterable, Identifiable {
        /// Keep the link open: the ring's own readings and periodic syncs continue.
        case stayLive
        /// Release the ring; rely on background refresh syncs.
        case saveBattery
        var id: String { rawValue }
        var title: String { self == .stayLive ? "Stay connected" : "Save battery" }
        var detail: String {
            self == .stayLive
                ? "Stays connected when Nora is closed: the ring's own heart-rate readings and syncs keep arriving."
                : "Lets the ring go when Nora is closed and syncs every so often."
        }
    }

    var backgroundMode = BackgroundMode(rawValue: UserDefaults.standard.string(forKey: "background.mode") ?? "") ?? .stayLive {
        didSet { UserDefaults.standard.set(backgroundMode.rawValue, forKey: "background.mode") }
    }

    /// How often the live stream pauses for an incremental history sync.
    /// While live, history is re-synced this often (each one pauses live briefly).
    static let resyncInterval: Duration = .seconds(900)
    /// How often history syncs while passive (in the background, mostly).
    static let passiveResyncInterval: Duration = .seconds(600)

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
    private var passiveSession: RingSession?
    private var startLiveHistory: (() -> Void)?
    private var syncRequested = false {
        didSet {
            if !syncRequested { syncRequestedAt = nil }
            else if syncRequestedAt == nil { syncRequestedAt = .now }
        }
    }
    /// When the pending sync was first asked for; drives the live-not-ready fallback.
    private var syncRequestedAt: ContinuousClock.Instant?
    /// When a plain sync was last tried before going live.
    private var lastPlainSyncAttempt: ContinuousClock.Instant?
    /// After a failed sync, live isn't held up by another try for this long.
    static let plainSyncRetryAfter: Duration = .seconds(300)
    /// When the running history sync last made progress (started, or a progress
    /// report). A sync riding on live that stops moving is abandoned (see
    /// `historyStallTimeout`).
    private var syncProgressAt: ContinuousClock.Instant?
    /// A history sync alongside live with no progress for this long has stalled
    /// (the ring answers live but not the history fetch): live is dropped and the
    /// sync runs the plain way, as when live never comes up.
    static let historyStallTimeout: Duration = .seconds(40)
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
        connectingLink?.setForegroundRecoveryEnabled(foreground)
    }

    func stop() {
        pendingStart = nil
        loop?.cancel()
        idleWait?.cancel()
        syncRequested = false
        syncTask?.cancel()
        if let syncSession, syncSession !== liveSession {
            syncSession.cancel(reason: "app inactive")
        }
        liveSession?.cancel(reason: "app inactive")
        passiveSession?.stopPassive()       // graceful: teardown restores the subscription
        finishWaiters()
    }

    /// Ends the live session now (its teardown puts the ring back in its own
    /// automatic heart-rate mode); the loop carries on passively on the same link.
    private func endLive(reason: String) {
        guard let liveSession else { return }
        livePauseRequested = true
        liveSession.cancel(reason: reason)
    }

    private func wakeIdleWait() {
        idleWait?.cancel()
        // The core keeps a stop sent before passive has started, so once is enough.
        passiveSession?.stopPassive()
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
        wakeIdleWait()
        // Never alongside live: pause live, sync the plain way, then live resumes.
        if let live = liveSession {
            RingTrace.record("Sync requested while live: pausing live to sync")
            liveFallbackToSync = true
            live.cancel(reason: "sync")
        }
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
            liveHeldUntil = nil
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
                // One writer for every session on this link (see the handover notes).
                let sessions = LinkHandover(slot: slot, writer: LinkWriter(link))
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
                    locator?.ringDisconnected()
                }
                // Reopening shortly after a sync? Go live immediately; history can wait
                // for the next resync tick.
                var historyDue = !hasFreshHistory
                var liveFailures = 0

                while !Task.isCancelled, !slot.isClosed {
                    if liveWanted {
                        // History first, on its own: syncing alongside live stalls on
                        // some rings (it gets as far as the feature check and no
                        // further), so a due or requested sync runs plain, then live
                        // starts. A due sync that failed recently doesn't hold live up.
                        let recentlyTried = lastPlainSyncAttempt.map { ContinuousClock.now - $0 < Self.plainSyncRetryAfter } ?? false
                        if syncRequested || (historyDue && !recentlyTried) {
                            lastPlainSyncAttempt = .now
                            let session = RingSession(writer: sessions.writer)
                            await sessions.begin(session)
                            syncSession = session
                            let stallWatch = watchForStall(session)
                            defer {
                                stallWatch.cancel()
                                syncSession = nil
                                finishWaiters()
                            }
                            try await syncHistory(session, key: key, onSynced: onSynced)
                            historyDue = !hasFreshHistory
                            continue
                        }

                        // 2. Live until the next resync (or until asked to sync / stop).
                        let session = RingSession(writer: sessions.writer)
                        await sessions.begin(session)
                        var liveError: Error?
                        do {
                            try await runLive(session, key: key, feed: feed, baseline: baseline,
                                              onSynced: onSynced)
                        } catch {
                            liveError = error
                        }
                        if Task.isCancelled || slot.isClosed { break }
                        if liveWasReady { liveFailures = 0 }
                        if liveFallbackToSync {
                            // Live never came up, so the requested sync couldn't ride on
                            // it: run it the plain way so history (and syncNow) move on.
                            liveFallbackToSync = false
                            let session = RingSession(writer: sessions.writer)
                            await sessions.begin(session)
                            syncSession = session
                            let stallWatch = watchForStall(session)
                            defer {
                                stallWatch.cancel()
                                syncSession = nil
                                finishWaiters()
                            }
                            try await syncHistory(session, key: key, onSynced: onSynced)
                            historyDue = !hasFreshHistory
                            continue
                        }
                        liveFallbackToSync = false
                        if liveAllowed, !livePauseRequested {
                            // Live ended on its own while still wanted (setup failed, or the
                            // ring stopped answering it), but the link is still open: don't
                            // tear down a healthy link. Retry once; then rest the ring here
                            // and hold live for a while.
                            liveFailures += 1
                            if let liveError { lastError = liveError.localizedDescription }
                            RingTrace.record("Live ended while wanted error=\(RingTrace.error(liveError)) attempt=\(liveFailures)")
                            if liveFailures >= 2 {
                                liveFailures = 0
                                liveHeldUntil = .now + Self.liveRetryHold
                                RingTrace.record("Live held \(Self.liveRetryHold); resting the ring on the open link")
                                // A due sync (next pass) runs the same rest check.
                                if !historyDue, !syncRequested {
                                    let rest = RingSession(writer: sessions.writer)
                                    await sessions.begin(rest)
                                    if await ensureRested(rest, key: key) { reconnectBackoff = 2 }
                                }
                            }
                        }
                        historyDue = !hasFreshHistory
                    } else {
                        // 1. Incremental history sync.
                        if historyDue || syncRequested {
                            let session = RingSession(writer: sessions.writer)
                            await sessions.begin(session)
                            syncSession = session
                            let stallWatch = watchForStall(session)
                            defer {
                                stallWatch.cancel()
                                syncSession = nil
                                finishWaiters()
                            }
                            try await syncHistory(session, key: key, onSynced: onSynced)
                        }
                        if Task.isCancelled { break }
                        phase = .paused
                        var until = ContinuousClock.now + Self.passiveResyncInterval
                        if liveAllowed, let liveHeldUntil { until = min(until, liveHeldUntil) }
                        #if os(iOS)
                        // Passive until it's time to sync again: the ring stays in its own
                        // automatic mode and its readings come to the phone.
                        if !Task.isCancelled, !slot.isClosed, !syncRequested, !liveWanted {
                            let session = RingSession(writer: sessions.writer)
                            await sessions.begin(session)
                            // The handover waited: look again so a request that came in
                            // meanwhile isn't missed. From here on a stop is kept by the
                            // core even before passive subscribes.
                            if !Task.isCancelled, !slot.isClosed, !syncRequested, !liveWanted {
                                passiveSession = session
                                let deadline = Task { [weak session] in
                                    do { try await Task.sleep(until: until, tolerance: .seconds(5), clock: .continuous) }
                                    catch { return }
                                    session?.stopPassive()
                                }
                                let outcome = await runPassive(session, key: key, feed: feed)
                                if outcome == .ran { reconnectBackoff = 2 }
                                if outcome == .failed, !slot.isClosed, !Task.isCancelled {
                                    if await ensureRested(session, key: key) { reconnectBackoff = 2 }
                                }
                                deadline.cancel()
                                passiveSession = nil
                            }
                        }
                        #endif
                        // Idle on the open link until it's time to sync again (also covers
                        // a passive session that ended early or isn't available).
                        while !Task.isCancelled, !slot.isClosed, !syncRequested,
                              !liveWanted, ContinuousClock.now < until {
                            let waiting = Task<Void, Never> {
                                try? await Task.sleep(until: until, tolerance: .seconds(1), clock: .continuous)
                            }
                            idleWait = waiting
                            await waiting.value
                            idleWait = nil
                        }
                        historyDue = !liveAllowed || !hasFreshHistory
                    }
                }
                if slot.isClosed, !Task.isCancelled { throw RingLinkError.disconnected }
            } catch {
                if Task.isCancelled { break }
                RingTrace.record("Ring loop error: \(RingTrace.detail(error))")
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
        livePauseRequested = false
        liveFallbackToSync = false
        liveWasReady = false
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
            // Live works on this link: a later drop is a fresh failure, not a streak.
            self.liveWasReady = true
            self.reconnectBackoff = 2
            // History no longer rides on live (see requestSync).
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
        guard let loop, !loop.isCancelled, liveAllowed, liveSession === session,
              syncRequested, syncSession == nil else { return }
        syncSession = session
        // If it stops moving, give up on syncing alongside live: drop live and sync
        // the plain way.
        let stallWatch = watchForStall(session) { [weak self] in
            RingTrace.record("History sync stalled alongside live; syncing without live")
            self?.syncRequested = true
            self?.liveFallbackToSync = true
        }
        syncTask = Task {
            defer {
                stallWatch.cancel()
                syncTask = nil
                syncSession = nil
                finishWaiters()
                if !Task.isCancelled {
                    phase = .live
                    if !liveAllowed { endLive(reason: liveEnabled ? "not on screen" : "live off") }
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
        syncProgressAt = .now
        meter.begin()
        RingTrace.record("History sync started")
        RingTrace.tracesFrames = true
        let started = ContinuousClock.now
        defer {
            RingTrace.tracesFrames = false
            meter.end()
        }
        phase = .syncing("Syncing")
        let report: SyncReport
        do {
            report = try await session.sync(
            dbPath: RingService.databaseURL.path, keyHex: key,
            progress: ProgressBridge { [weak self, weak session] stage, _, events in
                guard let self, let session, self.syncSession === session else { return }
                self.syncProgressAt = .now
                meter.report(stage: stage, events: events)
                guard stage == "sync", events > 0 else { return }
                self.phase = .syncing("Syncing \(events.formatted())")
            })
        } catch {
            let ms = (ContinuousClock.now - started) / .milliseconds(1)
            RingTrace.record("History sync failed after \(Int(ms))ms: \(RingTrace.detail(error))")
            throw error
        }
        RingTrace.record("History sync features " + Self.describe(report.features))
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

    /// "feature:mode/subscription" per measurement feature, for the trace.
    static func describe(_ features: [RingFeatureStatus]) -> String {
        features.map { f in
            "\(f.feature):\(f.mode)/\(f.subscription)\(f.enabledByNora ? "+enabled" : "")\(f.restedByNora ? "+rested" : "")"
        }.joined(separator: " ")
    }

    /// Cancels `session` when its history sync makes no progress for
    /// `historyStallTimeout`, after `onStall`. A cancelled plain sync throws, so the
    /// loop reconnects and tries again rather than spinning forever.
    private func watchForStall(_ session: RingSession, onStall: @escaping () -> Void = {}) -> Task<Void, Never> {
        syncProgressAt = .now
        return Task { [weak self, weak session] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5), tolerance: .seconds(1)) } catch { return }
                guard let self, let session, self.syncSession === session,
                      let at = self.syncProgressAt else { return }
                if ContinuousClock.now - at >= Self.historyStallTimeout {
                    RingTrace.record("History sync made no progress for \(Self.historyStallTimeout)")
                    onStall()
                    session.cancel(reason: "history stalled")
                    return
                }
            }
        }
    }

    private func finishWaiters() {
        let waiters = syncWaiters.values
        syncWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

/// The sessions of one link: the single writer they all share, and the handover
/// that makes sure one session's traffic is over before the next one takes the slot.
final class LinkHandover {
    let slot: SessionSlot
    let writer: LinkWriter
    private var used = false
    /// Quiet time after the last write was acknowledged, so replies still in
    /// flight reach the old session rather than the new one.
    static let settle: Duration = .milliseconds(300)

    init(slot: SessionSlot, writer: LinkWriter) {
        self.slot = slot
        self.writer = writer
    }

    /// Routes the link to `session` once the previous session's writes are done.
    func begin(_ session: RingSession) async {
        if used {
            let started = ContinuousClock.now
            await writer.idle()
            try? await Task.sleep(for: Self.settle)
            RingTrace.record("Session handover after \(Int((ContinuousClock.now - started) / .milliseconds(1)))ms")
        }
        used = true
        // The ring has hung up just after a session switch: log its setup frames.
        RingTrace.traceFrames(for: 4)
        slot.set(session)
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
