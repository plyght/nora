import Foundation
import NoraCore
import Observation
import SwiftUI

/// App-wide state. One instance, injected through the environment.
@Observable
final class AppModel {
    enum Mode: String { case demo, ring }

    var snapshot: HealthSnapshot?
    var selectedDayID: String?
    var isRefreshing = false
    var banner: String?
    /// Bumped when the user imports/removes a custom 3D ring model.
    var modelRevision = 0
    /// True from pairing (or a cold launch with nothing cached) until the first data
    /// is in: the loading curtain covers the app meanwhile, so it never reveals an
    /// empty screen. Set in the same update as `mode`, so there's no frame without it.
    private(set) var awaitingFirstData = false
    /// True while the curtain is lifting away (about 1.3 s).
    private(set) var revealing = false
    private var coveredAt = Date.now
    private var hasRingSnapshot = false

    let ring = RingService()
    let accessories = AccessoryManager()
    let locator = RingLocator()
    let updates = UpdateChecker()
    let connection = RingConnection()
    let live = LiveFeed()

    // Persisted preferences.
    var finish: RingFinish {
        didSet {
            UserDefaults.standard.set(finish.rawValue, forKey: "finish")
            live.finish = finish
        }
    }
    var shape: RingModel {
        didSet { UserDefaults.standard.set(shape.rawValue, forKey: "shape") }
    }
    /// US ring size; sets the 3D ring's true inner diameter.
    var ringSize: Int {
        didSet { UserDefaults.standard.set(ringSize, forKey: "ringSize") }
    }
    var mode: Mode? {
        didSet { UserDefaults.standard.set(mode?.rawValue, forKey: "mode") }
    }
    var hasOnboarded: Bool { mode != nil }

    init() {
        RingTrace.record("Nora startup build=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?") iOS=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        let defaults = UserDefaults.standard
        let args = ProcessInfo.processInfo.arguments
        finish = RingFinish(rawValue: defaults.string(forKey: "finish") ?? "") ?? .silver
        shape = RingModel(rawValue: defaults.string(forKey: "shape") ?? "") ?? .ring4
        ringSize = defaults.object(forKey: "ringSize") as? Int ?? 9
        mode = Mode(rawValue: defaults.string(forKey: "mode") ?? "")

        // Launch arguments used by CI screenshots and demos:
        //   -NoraDemo YES            skip onboarding, demo data
        //   -NoraFinish gold         pick a finish
        //   -NoraOnboarding YES      force onboarding
        if args.contains("-NoraOnboarding") { mode = nil }
        else if defaults.bool(forKey: "NoraDemo") { mode = .demo }
        if let f = defaults.string(forKey: "NoraFinish").flatMap(RingFinish.init) { finish = f }
        live.finish = finish
        connection.locator = locator
        // Last-known data on the very first frame.
        if mode == .ring, let cached = SnapshotCache.load() {
            snapshot = cached
            hasRingSnapshot = !cached.days.isEmpty
        }
        if mode != nil && (snapshot == nil || args.contains("-NoraHoldCurtain")) { cover() }
    }

    var selectedDay: DayRecord? {
        guard let snapshot else { return nil }
        return snapshot.days.first { $0.id == selectedDayID } ?? snapshot.today
    }

    // MARK: Loading curtain

    private var coverID = 0
    private var restoredLiveHistory = false

    private func cover() {
        awaitingFirstData = true
        revealing = false
        coveredAt = .now
        coverID += 1
        let id = coverID
        // Never leave it up: after a while, reveal whatever is there — but not while
        // the ring is still visibly streaming history (a first sync can take a while).
        Task {
            try? await Task.sleep(for: .seconds(8))
            while id == coverID, awaitingFirstData,
                  SyncMeter.shared.isActive, SyncMeter.shared.stage != .building,
                  Date.now.timeIntervalSince(coveredAt) < 180 {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard id == coverID else { return }
            firstDataArrived()
        }
    }

    /// Pairing has started (after the system sheet): bring the curtain down over
    /// onboarding, ring in place, so the first sync plays out on it.
    func beginPairing() { cover() }

    /// Pairing failed: lift the curtain straight back off onboarding.
    func pairingFailed() {
        coverID += 1
        awaitingFirstData = false
        revealing = false
        SyncMeter.shared.end()
    }

    private func firstDataArrived() {
        guard hasOnboarded, awaitingFirstData, !revealing,
              !ProcessInfo.processInfo.arguments.contains("-NoraHoldCurtain") else { return }
        // Hold briefly so a fast load still reads as a deliberate reveal, not a flash.
        let wait = max(0, 0.6 - Date.now.timeIntervalSince(coveredAt))
        let id = coverID
        Task {
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard id == coverID, awaitingFirstData, !revealing else { return }
            revealing = true
            try? await Task.sleep(for: RevealCurtain.duration)
            guard id == coverID else { return }
            awaitingFirstData = false
            revealing = false
            if !connection.isRunning || connection.phase == .live { SyncMeter.shared.end() }
        }
    }

    // MARK: Loading

    func load() async {
        Task { await updates.checkIfDue() }
        switch mode {
        case .demo, .none:
            snapshot = DemoData.snapshot()
            // Demo behaves like a connected ring: live from the moment it opens.
            if mode == .demo && !live.isActive { live.startDemo(baseline: snapshot?.baselines ?? .population) }
            if mode == .demo { firstDataArrived() }
        case .ring:
            if !restoredLiveHistory {
                restoredLiveHistory = true
                let recent = await LiveHeartRateStore.shared.recent()
                if mode == .ring {
                    live.restoreRecent(recent)
                    RingTrace.record("Restored saved live heart-rate samples: \(recent.count)")
                }
            }
            await loadFromDatabase()
            // Also covers a background relaunch by CoreBluetooth state restoration,
            // where the scene never becomes active.
            ensureRingConnection()
        }
    }

    func refresh() async {
        guard mode == .ring else {
            snapshot = DemoData.snapshot()
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        if connection.isRunning {
            await connection.syncNow()          // reloads via onSynced
        } else if accessories.isRegistered {
            do { try await ring.sync() } catch { banner = error.localizedDescription }
            await loadFromDatabase()
        }
    }

    private func loadFromDatabase() async {
        guard mode == .ring else { return }
        let path = RingService.databaseURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            if !hasRingSnapshot {
                snapshot = HealthSnapshot(days: [], baselines: .population,
                                          device: DeviceStatus(name: "Your ring", lastSync: nil))
            }
            return
        }
        let tz = Int64(TimeZone.current.secondsFromGMT() / 3600)
        let device = DeviceStatus(name: "Your ring", lastSync: RingService.lastSync)
        do {
            let built = try await Self.buildSnapshot(path: path, tz: tz, device: device)
            let fresh = built.snapshot
            guard mode == .ring, !fresh.days.isEmpty || !hasRingSnapshot else { return }
            snapshot = fresh
            if !fresh.days.isEmpty {
                hasRingSnapshot = true
                firstDataArrived()
                Task.detached(priority: .utility) { SnapshotCache.save(fresh) }
                // Uploads only when the history actually changed.
                Task { await RelayPublisher.shared.offerHistory(summary: built.summary, hourlyHR: built.hourly, days: fresh.days) }
            }
        } catch {
            if mode == .ring { banner = error.localizedDescription }
        }
    }

    /// Summary building walks the whole database — keep it off the main actor.
    @concurrent
    nonisolated private static func buildSnapshot(path: String, tz: Int64, device: DeviceStatus) async throws
        -> (snapshot: HealthSnapshot, summary: Data, hourly: Data) {
        let summary = Data(summaryJson(dbPath: path, tzOffset: tz).utf8)
        let hourly = Data(hourlyHrJson(dbPath: path, tzOffset: tz, days: 30).utf8)
        let liveHeartRate = await LiveHeartRateStore.shared.history()
        let snapshot = try SummaryAdapter.snapshot(summary: summary, hourlyHR: hourly, liveHeartRate: liveHeartRate, device: device)
        return (snapshot, summary, hourly)
    }

    // MARK: Live

    var isShowingLiveHeartRate: Bool {
        live.state == .streaming && (mode != .ring || (connection.liveEnabled && connection.isConnected && !connection.sleepThrottled))
    }

    var liveStatusLabel: String {
        if mode == .ring {
            guard connection.liveEnabled else { return "Live paused" }
            if connection.sleepThrottled { return "Sleep check-ins" }
            switch connection.phase {
            case .retrying: return "Reconnecting"
            case .off, .connecting: return live.lastReadingAt == nil ? "Connecting to ring" : "Reconnecting"
            case .live, .paused, .syncing: break
            }
        }
        switch live.state {
        case .idle, .connecting: return mode == .ring ? "Starting live" : live.state.label
        case .noSignal: return "No pulse signal"
        default: return live.state.label
        }
    }

    func toggleLive() {
        if mode == .ring {
            if connection.sleepThrottled {
                connection.resumeLiveFromSleep()
                ensureRingConnection()
                return
            }
            connection.liveEnabled = !live.isActive
            if connection.liveEnabled { ensureRingConnection() }
        } else if live.isActive {
            live.stop()
        } else {
            live.startDemo(baseline: snapshot?.baselines ?? .population)
        }
    }

    /// Make sure live is on (used when the Live screen opens).
    func ensureLive() {
        if mode == .ring {
            if connection.sleepThrottled { connection.resumeLiveFromSleep() }
            connection.liveEnabled = true
            ensureRingConnection()
        } else if !live.isActive {
            live.startDemo(baseline: snapshot?.baselines ?? .population)
        }
    }

    // MARK: Lifecycle — zero-tap sync

    /// Foreground: show cached data instantly, then connect, sync and go live.
    func appBecameActive() {
        guard mode == .ring else { return }
        connection.setForeground(true)
        live.refreshSignalState()
        let reusedLink = connection.isConnected
        let queuedRefresh = connection.requestForegroundSync()
        ensureRingConnection()
        RingTrace.record("Foreground ring reusedLink=\(reusedLink) queuedRefresh=\(queuedRefresh)")
    }

    func prepareRingAtLaunch() {
        guard mode == .ring, connection.backgroundMode == .stayLive, RingService.peripheralID != nil else { return }
        RingTrace.record("App launch preparing restorable ring connection")
        ensureRingConnection()
    }

    private func ensureRingConnection() {
        guard mode == .ring, Keychain.loadKey() != nil else { return }
        // Default on: register the ring with AccessorySetupKit (one system sheet, once)
        // so iOS can bring Nora back for the ring even after a swipe-away.
        accessories.onNeedsRegistration = { [weak self] in
            guard let self, !UserDefaults.standard.bool(forKey: "ask.prompted") else { return }
            Task {
                guard (try? await self.accessories.register(knownPeripheral: RingService.peripheralID,
                                                             name: "Oura \(self.shape.name)")) != nil else { return }
                UserDefaults.standard.set(true, forKey: "ask.prompted")
                // Reconnect under the new registration.
                self.connection.stop()
                self.ensureRingConnection()
            }
        }
        accessories.onActivated = { [weak self] in self?.ensureRingConnection() }
        accessories.activate()
        guard accessories.isRegistered else { return }
        connection.start(
            feed: live,
            baseline: { [weak self] in self?.snapshot?.baselines ?? .population },
            onSynced: { [weak self] in await self?.reloadAfterSync() })
    }

    /// Background: release the ring so it goes back to normal background logging.
    func appWentBackground() {
        // "Stay live" keeps the link: iOS keeps BLE apps running and wakes Nora for
        // every beat the ring sends, so live data and syncs continue in the background.
        guard mode == .ring else { return }
        connection.setForeground(false)
        let keepLink = connection.backgroundMode == .stayLive
        RingTrace.record("Background ring keepLink=\(keepLink) connected=\(connection.isConnected)")
        if keepLink {
            if connection.liveEnabled, accessories.isRegistered { ensureRingConnection() }
            return
        }
        connection.stop()
        live.detach()
    }

    /// Opportunistic background refresh (BGAppRefreshTask): one quick sync.
    func backgroundSync() async {
        guard mode == .ring, accessories.isRegistered else { return }
        if connection.isRunning {
            if connection.sleepThrottled && connection.isConnected { await connection.syncNow() }
            return
        }
        _ = try? await ring.sync()
        await loadFromDatabase()
    }

    private func reloadAfterSync() async {
        await loadFromDatabase()
        connection.updateSleepThrottle(snapshot?.sleepLiveEvidence, feed: live)
        firstDataArrived()
    }

    // MARK: Onboarding

    func completeOnboarding(mode: Mode) {
        if !awaitingFirstData { cover() }
        self.mode = mode
        Task { await load() }
    }

    func resetApp() {
        connection.stop()
        live.stop()
        live.clearRingHistory()
        RelayPublisher.shared.disable()
        restoredLiveHistory = false
        ring.forget()
        SnapshotCache.clear()
        mode = nil
        snapshot = nil
        hasRingSnapshot = false
        awaitingFirstData = false
        revealing = false
    }
}
