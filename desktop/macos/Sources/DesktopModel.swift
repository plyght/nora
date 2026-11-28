import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class DesktopModel {
    let ring = RingService()
    let connection = RingConnection()
    /// Ask Nora (ChatGPT sign-in and chat), shared with the iPhone.
    let intelligence = Intelligence()
    private let pushListener = DesktopPushListener()
    let locator = RingLocator()
    let discovery = RingDiscovery()
    private let directFeed = LiveFeed(staleAfter: .seconds(8))
    private let relayFeed = LiveFeed(store: DesktopPaths.relayLive)
    private(set) var source: DesktopSource
    private(set) var relayURL = UserDefaults.standard.string(forKey: "desktop.relay.url") ?? ""
    private(set) var relayStatus = "Not connected"
    /// Plain-language reason the relay is unreachable, for Settings and the Ring page.
    private(set) var relayProblem: String?
    /// Inline feedback for relay setup in Settings (bad URL, missing token…).
    var relaySetupError: String?
    private(set) var relayConnected = false
    private(set) var relayHistoryDate: Date?
    private(set) var findingRelays = false
    private(set) var connectingPhone = false
    private(set) var discoveredRelays: [DiscoveredRelay] = []
    private(set) var relaySearchMessage: String?
    private var relayReadToken: String?
    private var relayTask: Task<Void, Never>?
    /// Set to cut the poll loop's current wait short (window shown, app activated).
    private var relayWake = false
    private var relayRevision = 0
    private var relayLiveDate: Date?
    private var activeWindows = 0
    private var activeMenus = 0
    private var foreground = false
    var snapshot: HealthSnapshot?
    var archive: URL?
    var error: String?
    var notice: String?
    var signal: Double?
    var selectedDay: String?
    private(set) var paired = false
    private(set) var busy = false
    private var started = false
    private var refreshRevision = 0
    @ObservationIgnored private var activationObservers: [NSObjectProtocol] = []

    init() {
        source = UserDefaults.standard.string(forKey: "desktop.source") == DesktopSource.relay.rawValue &&
            UserDefaults.standard.string(forKey: "desktop.relay.url")?.isEmpty == false ? .relay : .bluetooth
        connection.locator = locator
        snapshot = DesktopPaths.cachedSnapshot(at: source == .relay ? DesktopPaths.relaySnapshot : DesktopPaths.snapshot)
    }

    var feed: LiveFeed {
        source == .relay ? relayFeed : directFeed
    }

    var isConnected: Bool {
        source == .relay ? relayConnected : connection.isConnected
    }

    var canSync: Bool {
        archive == nil && !busy && (source == .relay ? !relayURL.isEmpty : paired)
    }

    var canToggleLive: Bool {
        source == .bluetooth && paired && archive == nil
    }

    var needsSetup: Bool {
        source == .relay ? relayURL.isEmpty : !paired
    }

    /// A relay URL and read token are saved, so Connect can reuse them.
    var hasSavedRelay: Bool {
        !relayURL.isEmpty && relayReadToken != nil
    }

    private var relayVisible: Bool {
        (NSApp.isActive && activeWindows > 0) || activeMenus > 0
    }

    var record: DayRecord? {
        snapshot?.days.first(where: { $0.id == selectedDay }) ?? snapshot?.today
    }

    var hasHistory: Bool {
        FileManager.default.fileExists(atPath: sourceDatabase.path)
    }

    var sourceDatabase: URL {
        archive ?? RingService.databaseURL
    }

    var status: String {
        if archive != nil { return "History file" }
        if source == .relay { return relayStatus }
        if busy { return SyncMeter.shared.isActive ? SyncMeter.shared.stage.label : "Connecting" }
        if !paired { return "Ring not connected" }
        if case .syncing = connection.phase, feed.state == .streaming { return "Live · Syncing history" }
        if connection.phase == .live {
            switch feed.state {
            case .streaming: return "Live"
            case .noSignal: return "No pulse signal"
            case .connecting, .waitingForSignal, .idle: return "Finding your pulse"
            }
        }
        return connection.phase.label
    }

    func launch() async {
        guard !started else { return }
        started = true
        foreground = NSApp.isActive
        // Observed here rather than on a window, so activation is tracked once even
        // while the main window is closed and Nora lives in the menu bar.
        let center = NotificationCenter.default
        activationObservers = [
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appDidActivate() }
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appDidDeactivate() }
            },
        ]
        let hasSavedRelay = !relayURL.isEmpty
        let hasStoredRing = RingService.peripheralID != nil
        let saved = await Task.detached(priority: .userInitiated) {
            (
                relayToken: hasSavedRelay ? Keychain.loadKey("relay-read-token") : nil,
                paired: hasStoredRing && Keychain.loadKey() != nil
            )
        }.value
        if relayReadToken == nil { relayReadToken = saved.relayToken }
        do {
            if let setup = try DesktopRelaySetup.read(), configureRelay(url: setup.url, token: setup.readToken) {
                try FileManager.default.removeItem(at: DesktopRelaySetup.file)
            }
        } catch {
            self.error = "Nora couldn't use the saved iPhone relay settings. Connect again from Settings."
        }
        paired = paired || saved.paired
        foreground = NSApp.isActive
        await feed.restore()
        if source == .relay {
            relayHistoryDate = snapshot?.device.lastSync
            if relayReadToken == nil, !relayURL.isEmpty {
                relayStatus = "Reconnect your iPhone in Settings"
            } else {
                startRelayPolling()
            }
        } else {
            await loadHistory()
            resume()
        }
    }

    func appDidActivate() {
        foreground = true
        if source == .relay {
            startRelayPolling()
            return
        }
        connection.setForeground(true)
        resume()
        if paired, archive == nil { _ = connection.requestForegroundSync() }
    }

    func appDidDeactivate() {
        foreground = false
        guard source == .bluetooth else { return }
        connection.setForeground(false)
        if connection.backgroundMode == .saveBattery { connection.stop() }
    }

    func resume() {
        guard source == .bluetooth, paired, archive == nil, !busy,
              foreground || connection.backgroundMode == .stayLive else { return }
        connection.start(feed: directFeed, baseline: { [weak self] in self?.snapshot?.baselines ?? .population }) { [weak self] in
            await self?.loadHistory()
        }
    }

    func pair(_ candidate: RingDiscovery.Candidate, key: String?) async {
        guard source == .bluetooth, !busy, !paired else { return }
        busy = true
        error = nil
        discovery.stop()
        defer {
            busy = false
            if paired { resume() }
        }
        do {
            _ = try await ring.pair(existingKey: key, peripheralID: candidate.id)
            paired = true
            archive = nil
            await loadHistory()
            SyncMeter.shared.end()
        } catch {
            RingService.peripheralID = nil
            self.error = error.localizedDescription
        }
    }

    func sync() async {
        guard canSync else { return }
        if source == .relay {
            busy = true
            defer { busy = false }
            await refreshRelayHistory(revision: relayRevision, showErrors: true)
            return
        }
        resume()
        await connection.syncNow()
        if let message = connection.lastError { error = message }
    }

    func toggleLive() {
        guard canToggleLive else { return }
        if connection.liveEnabled {
            connection.liveEnabled = false
        } else {
            connection.liveEnabled = true
            resume()
        }
    }

    func sampleSignal() async {
        guard source == .bluetooth, archive == nil else { return }
        signal = await connection.rssi()
    }

    /// Goals or units changed in Settings: rebuild the snapshot so scores and every
    /// figure pick them up.
    func preferencesChanged() {
        Task {
            if source == .relay {
                relayHistoryDate = nil
                await refreshRelayHistory(revision: relayRevision, showErrors: false)
            } else {
                await loadHistory()
            }
        }
    }

    func loadHistory() async {
        guard source == .bluetooth || archive != nil else { return }
        refreshRevision += 1
        let revision = refreshRevision
        let path = sourceDatabase.path
        let usingArchive = archive != nil
        guard FileManager.default.fileExists(atPath: path) else { return }
        // Minutes, not whole hours: half-hour zones (India, Adelaide, Newfoundland…)
        let offset = Int32(TimeZone.current.secondsFromGMT() / 60)
        let lastSync = usingArchive ? nil : RingService.lastSync
        do {
            let liveHistory = usingArchive ? [] : await DesktopPaths.live.history()
            let result = try await Task.detached(priority: .utility) {
                try SummaryAdapter.snapshot(
                    summary: Data(summaryJsonMinutes(dbPath: path, tzOffsetMinutes: offset).utf8),
                    hourlyHR: Data(hourlyHrJsonMinutes(dbPath: path, tzOffsetMinutes: offset, days: 30).utf8),
                    liveHeartRate: liveHistory,
                    device: DeviceStatus(name: "Your ring", lastSync: lastSync)
                )
            }.value
            guard revision == refreshRevision else { return }
            snapshot = result
            if !usingArchive { DesktopPaths.save(result) }
        } catch {
            if revision == refreshRevision { self.error = error.localizedDescription }
        }
    }

    func chooseArchive() {
        let picker = NSOpenPanel()
        picker.message = "Open a Nora history database or backup."
        picker.allowedContentTypes = [.data]
        guard picker.runModal() == .OK, let url = picker.url else { return }
        Task { await openArchive(url) }
    }

    func openArchive(_ url: URL) async {
        guard !busy else { return }
        do {
            let integrity = try await Task.detached(priority: .utility) { try databaseIntegrity(dbPath: url.path) }.value
            guard integrity == "ok" else { throw DesktopError.invalidHistory }
            connection.stop()
            stopRelayPolling()
            archive = url
            snapshot = nil
            selectedDay = nil
            await loadHistory()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func openRingHistory() async {
        archive = nil
        snapshot = DesktopPaths.cachedSnapshot(at: source == .relay ? DesktopPaths.relaySnapshot : DesktopPaths.snapshot)
        selectedDay = nil
        if source == .relay { startRelayPolling() }
        else {
            await loadHistory()
            resume()
        }
    }

    func backup() {
        guard hasHistory else { return }
        let picker = NSSavePanel()
        picker.nameFieldStringValue = "Nora backup.sqlite"
        picker.canCreateDirectories = true
        guard picker.runModal() == .OK, let url = picker.url else { return }
        let source = sourceDatabase.standardizedFileURL
        guard source != url.standardizedFileURL else {
            error = "Choose a different location for the backup."
            return
        }
        let sourcePath = source.path
        let targetPath = url.path
        Task {
            await fileOperation {
                let bytes = try backupDatabase(dbPath: sourcePath, destPath: targetPath)
                return "Saved a \(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)) backup."
            }
        }
    }

    func exportResearch() {
        guard hasHistory else { return }
        let picker = NSOpenPanel()
        picker.message = "Choose a folder for the research export."
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        guard picker.runModal() == .OK, let folder = picker.url else { return }
        let end = Date.now
        let start = Calendar.current.date(byAdding: .day, value: -30, to: end) ?? end.addingTimeInterval(-2_592_000)
        let sourcePath = sourceDatabase.path
        let path = folder.path
        let offset = Double(TimeZone.current.secondsFromGMT()) / 3600
        Task {
            await fileOperation {
                let file = try researchExport(dbPath: sourcePath, startUnix: start.timeIntervalSince1970,
                                              endUnix: end.timeIntervalSince1970,
                                              streams: ["rr_intervals", "rr_quality", "sleep_movement_30s", "motion_30s",
                                                        "spo2_raw", "skin_temperature"],
                                              tzOffsetHours: offset, outDir: path)
                return "Exported \(URL(fileURLWithPath: file).lastPathComponent)."
            }
        }
    }

    func checkHistory() {
        guard hasHistory else { return }
        let path = sourceDatabase.path
        Task {
            await fileOperation {
                let result = try databaseIntegrity(dbPath: path)
                guard result == "ok" else { throw DesktopError.invalidHistory }
                return "History database passed its integrity check."
            }
        }
    }

    func forgetRing() {
        guard source == .bluetooth else { return }
        connection.stop()
        Keychain.deleteKey()
        RingService.peripheralID = nil
        UserDefaults.standard.removeObject(forKey: "ring.lastSync")
        paired = false
        signal = nil
        feed.detach()
    }

    func setSource(_ newSource: DesktopSource) {
        guard source != newSource, !busy, newSource != .relay || hasSavedRelay else { return }
        discovery.stop()
        connection.stop()
        stopRelayPolling()
        refreshRevision += 1
        source = newSource
        UserDefaults.standard.set(newSource.rawValue, forKey: "desktop.source")
        archive = nil
        selectedDay = nil
        snapshot = DesktopPaths.cachedSnapshot(at: newSource == .relay ? DesktopPaths.relaySnapshot : DesktopPaths.snapshot)
        relayHistoryDate = newSource == .relay ? snapshot?.device.lastSync : nil
        Task {
            await feed.restore()
            guard source == newSource else { return }
            if newSource == .relay { startRelayPolling() }
            else {
                await loadHistory()
                resume()
            }
        }
    }

    func findRelay() async {
        guard !busy, !findingRelays else { return }
        findingRelays = true
        relaySearchMessage = nil
        relaySetupError = nil
        discoveredRelays = []
        defer { findingRelays = false }
        do {
            let candidates = try await DesktopRelayDiscovery.find()
            switch candidates.count {
            case 0: relaySearchMessage = "No separate relay is open for pairing."
            case 1: connectRelay(candidates[0])
            default: discoveredRelays = candidates
            }
        } catch {
            relaySearchMessage = error.localizedDescription
        }
    }

    func findPhone() async {
        guard !busy, !connectingPhone, !findingRelays else { return }
        findingRelays = true
        relaySearchMessage = nil
        relaySetupError = nil
        discoveredRelays = []
        defer { findingRelays = false }
        do {
            let phones = try await DesktopRelayDiscovery.findPhones()
            if phones.isEmpty {
                relaySearchMessage = "No iPhone found. Open Nora on your iPhone and turn on sharing in Desktop."
            } else {
                let names = phones.formatted(.list(type: .and))
                relaySearchMessage = "Found \(names). Paste the pairing link from Nora on your iPhone."
            }
        } catch {
            relaySearchMessage = Self.relayMessage(error)
        }
    }

    func connectPhone(_ link: String) async -> Bool {
        guard !busy, !connectingPhone, !findingRelays else { return false }
        relaySetupError = nil
        relaySearchMessage = nil
        guard let setup = DesktopRelaySetup.phoneLink(link),
              let endpoint = DesktopRelayEndpoint(setup.url), endpoint.isPhone else {
            relaySetupError = DesktopRelayError.invalidPhoneLink.localizedDescription
            return false
        }
        connectingPhone = true
        defer { connectingPhone = false }
        do {
            _ = try await DesktopRelayClient.shared.fetch("live", endpoint: endpoint, token: setup.readToken)
            guard !Task.isCancelled, !busy else { return false }
            return configureRelay(url: setup.url, token: setup.readToken)
        } catch is CancellationError {
            return false
        } catch {
            relaySetupError = Self.relayMessage(error)
            return false
        }
    }

    func connectRelay(_ candidate: DiscoveredRelay) {
        guard !busy else { return }
        if configureRelay(url: candidate.setup.url, token: candidate.setup.readToken) {
            discoveredRelays = []
            relaySearchMessage = nil
        }
    }

    /// Use the saved relay again after a disconnect.
    func connectSavedRelay() {
        relaySetupError = nil
        setSource(.relay)
    }

    /// Stop using the iPhone and go back to this Mac's own Bluetooth connection.
    /// The relay stays saved so Connect is one click.
    func disconnectRelay() {
        setSource(.bluetooth)
    }

    /// Remove the saved relay, its read token and everything received from it.
    func forgetRelay() {
        guard !busy else { return }
        if source == .relay { setSource(.bluetooth) }
        stopRelayPolling()
        Keychain.deleteKey("relay-read-token")
        relayReadToken = nil
        relayURL = ""
        UserDefaults.standard.removeObject(forKey: "desktop.relay.url")
        relayFeed.reset()
        DesktopPaths.relayLive.clear()
        try? FileManager.default.removeItem(at: DesktopPaths.relaySnapshot)
        relayHistoryDate = nil
        relayLiveDate = nil
        relayStatus = "Not connected"
        relaySetupError = nil
        relaySearchMessage = nil
        discoveredRelays = []
    }

    func importRelaySettings() {
        let picker = NSOpenPanel()
        picker.message = "Choose your private Nora relay settings file."
        picker.allowedContentTypes = [.json]
        guard picker.runModal() == .OK, let url = picker.url else { return }
        do {
            guard let setup = try DesktopRelaySetup.read(at: url) else { throw DesktopRelayError.setupFile }
            _ = configureRelay(url: setup.url, token: setup.readToken)
        } catch {
            relaySetupError = "That file couldn't be used. It must be a private relay settings file from your iPhone."
        }
    }

    func configureRelay(url: String, token: String) -> Bool {
        relaySetupError = nil
        guard let endpoint = DesktopRelayEndpoint(url) else {
            relaySetupError = "Enter the separate relay's HTTPS address."
            return false
        }
        let readToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let changed = relayURL != endpoint.url.absoluteString
        guard !readToken.isEmpty || (!changed && relayReadToken != nil),
              !readToken.contains(where: \.isWhitespace)
        else {
            relaySetupError = "Enter the relay's read token."
            return false
        }
        if endpoint.isPhone, !DesktopRelayEndpoint.isPhoneToken(readToken.isEmpty ? relayReadToken ?? "" : readToken) {
            relaySetupError = DesktopRelayError.invalidPhoneLink.localizedDescription
            return false
        }
        do {
            if !readToken.isEmpty { try Keychain.saveKey(readToken, account: "relay-read-token") }
        } catch {
            relaySetupError = "Nora couldn't save the token to your keychain."
            return false
        }
        stopRelayPolling()
        if changed {
            relayFeed.reset()
            DesktopPaths.relayLive.clear()
            try? FileManager.default.removeItem(at: DesktopPaths.relaySnapshot)
            if archive == nil, source == .relay { snapshot = nil }
            relayHistoryDate = nil
            relayLiveDate = nil
        }
        relayURL = endpoint.url.absoluteString
        if !readToken.isEmpty { relayReadToken = readToken }
        UserDefaults.standard.set(relayURL, forKey: "desktop.relay.url")
        if source != .relay { setSource(.relay) }
        else { startRelayPolling() }
        return true
    }

    func changeVisibility(window: Bool, appeared: Bool) {
        let delta = appeared ? 1 : -1
        if window { activeWindows = max(0, activeWindows + delta) }
        else { activeMenus = max(0, activeMenus + delta) }
        guard appeared, source == .relay, started else { return }
        startRelayPolling()
    }

    /// Starts the relay poll loop or, if it is already running, wakes it so the next
    /// reading arrives now. Activating the app or opening a window therefore never
    /// tears down a healthy loop or re-downloads history it fetched moments ago.
    private func startRelayPolling() {
        guard source == .relay, archive == nil, DesktopRelayEndpoint(relayURL) != nil, relayReadToken != nil else { return }
        if relayTask != nil {
            relayWake = true
            return
        }
        stopRelayPolling()
        relayStatus = "Connecting to your iPhone"
        let revision = relayRevision
        // Pushes from the iPhone on every wake keep this current while the iPhone
        // app is in the background; polling below stays as the fallback.
        if let endpoint = DesktopRelayEndpoint(relayURL), endpoint.isPhone, let phone = endpoint.url.host(),
           let relayReadToken {
            pushListener.start(phone: phone, token: relayReadToken, onLive: { [weak self] data in
                guard let self, self.relayRevision == revision else { return }
                self.relayConnected = true
                self.relayProblem = nil
                try? self.applyRelayLive(data)
            }, onHistory: { [weak self] data in
                guard let self else { return }
                Task { try? await self.applyRelayHistory(data, revision: revision) }
            })
        }
        relayTask = Task { [weak self] in
            var lastHistory = Date.distantPast
            while !Task.isCancelled {
                guard let self, self.relayRevision == revision else { return }
                let visible = self.relayVisible
                if Date.now.timeIntervalSince(lastHistory) >= (visible ? 30 : 120) {
                    lastHistory = .now
                    Task { await self.refreshRelayHistory(revision: revision, showErrors: false) }
                }
                await self.refreshRelayLive(revision: revision)
                self.relayWake = false
                // A live reading every second while Nora is on screen, every 15 s otherwise.
                for _ in 0 ..< (visible ? 1 : 15) {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    if self.relayWake || self.relayRevision != revision { break }
                }
            }
        }
    }

    private func stopRelayPolling() {
        pushListener.stop()
        relayTask?.cancel()
        relayTask = nil
        relayRevision += 1
        relayConnected = false
        relayProblem = nil
    }

    private func refreshRelayLive(revision: Int) async {
        guard revision == relayRevision, let endpoint = DesktopRelayEndpoint(relayURL), let relayReadToken else { return }
        do {
            let data = try await DesktopRelayClient.shared.fetch("live", endpoint: endpoint, token: relayReadToken)
            guard revision == relayRevision, !Task.isCancelled else { return }
            relayConnected = true
            relayProblem = nil
            guard let data else {
                relayStatus = "Waiting for iPhone readings"
                relayFeed.update(state: .waitingForSignal)
                return
            }
            try applyRelayLive(data)
        } catch {
            guard revision == relayRevision, !Task.isCancelled else { return }
            relayConnected = false
            relayStatus = "iPhone not reachable"
            relayProblem = Self.relayMessage(error)
            relayFeed.update(state: .waitingForSignal)
        }
    }

    /// A live reading from the iPhone, polled or pushed.
    private func applyRelayLive(_ data: Data) throws {
        do {
            let payload = try JSONDecoder().decode(DesktopRelayLive.self, from: data)
            let age = Date.now.timeIntervalSince(payload.date)
            let fresh = age >= -30 && age < 12
            if let bpm = payload.bpm, bpm.isFinite, bpm > 0, relayLiveDate != payload.date {
                relayLiveDate = payload.date
                relayFeed.ingest(LiveHeartRateReading(date: payload.date, bpm: bpm, hrv: payload.hrv, stress: payload.stress))
            }
            if fresh, payload.bpm != nil, ["live", "streaming"].contains(payload.state.lowercased()) {
                relayStatus = "Live from iPhone"
                relayFeed.update(state: .streaming)
            } else {
                relayStatus = fresh ? "Waiting for iPhone readings" : "Showing last iPhone reading"
                relayFeed.update(state: .waitingForSignal)
            }
        }
    }

    private func refreshRelayHistory(revision: Int, showErrors: Bool) async {
        guard source == .relay, archive == nil, revision == relayRevision,
              let endpoint = DesktopRelayEndpoint(relayURL), let relayReadToken else { return }
        do {
            guard let data = try await DesktopRelayClient.shared.fetch("history", endpoint: endpoint, token: relayReadToken),
                  revision == relayRevision, archive == nil else { return }
            try await applyRelayHistory(data, revision: revision)
        } catch {
            if showErrors, revision == relayRevision { self.error = Self.relayMessage(error) }
        }
    }

    /// The iPhone's history, polled or pushed: newer than what's shown, it replaces it.
    private func applyRelayHistory(_ data: Data, revision: Int) async throws {
        do {
            let payload = try DesktopRelayHistory(data)
            guard relayHistoryDate.map({ $0 < payload.date }) ?? true else { return }
            // The iPhone's goals and units, before scoring and formatting.
            if let summary = try? JSONSerialization.jsonObject(with: payload.summary) as? [String: Any] {
                Preferences.apply(shared: summary)
            }
            let history = await DesktopPaths.relayLive.history()
            let result = try await Task.detached(priority: .utility) {
                try SummaryAdapter.snapshot(summary: payload.summary, hourlyHR: payload.hourlyHR, liveHeartRate: history,
                                            device: DeviceStatus(name: "Your ring", lastSync: payload.date))
            }.value
            guard revision == relayRevision, archive == nil, relayHistoryDate.map({ $0 < payload.date }) ?? true else { return }
            snapshot = result
            relayHistoryDate = payload.date
            DesktopPaths.save(result, at: DesktopPaths.relaySnapshot)
        }
    }

    /// Turns network and relay failures into one plain sentence: never a status code
    /// or a raw URL error.
    private static func relayMessage(_ error: Error) -> String {
        if let relay = error as? DesktopRelayError { return relay.localizedDescription }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "This Mac is offline."
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot, .secureConnectionFailed:
                return "Nora couldn't make a secure connection to your iPhone."
            default:
                break
            }
        }
        return "Your iPhone isn't reachable. Check that Tailscale is on and Nora is open on your iPhone."
    }

    private func fileOperation(_ action: @escaping @Sendable () throws -> String) async {
        do { notice = try await Task.detached(priority: .utility, operation: action).value }
        catch { self.error = error.localizedDescription }
    }
}

private enum DesktopError: LocalizedError {
    case invalidHistory

    var errorDescription: String? {
        "This history database did not pass its integrity check."
    }
}
