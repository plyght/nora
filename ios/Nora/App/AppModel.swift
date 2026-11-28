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

    let ring = RingService()
    let live = LiveFeed()

    // Persisted preferences.
    var finish: RingFinish {
        didSet { UserDefaults.standard.set(finish.rawValue, forKey: "finish") }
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
    }

    var selectedDay: DayRecord? {
        guard let snapshot else { return nil }
        return snapshot.days.first { $0.id == selectedDayID } ?? snapshot.today
    }

    // MARK: Loading

    func load() async {
        switch mode {
        case .demo, .none:
            snapshot = DemoData.snapshot()
        case .ring:
            await loadFromDatabase()
        }
    }

    func refresh() async {
        guard mode == .ring else {
            snapshot = DemoData.snapshot()
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            try await ring.sync()
        } catch {
            banner = error.localizedDescription
        }
        await loadFromDatabase()
    }

    private func loadFromDatabase() async {
        let path = RingService.databaseURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            snapshot = HealthSnapshot(days: [], baselines: .population,
                                      device: DeviceStatus(name: "Your ring", lastSync: nil))
            return
        }
        let tz = Int64(TimeZone.current.secondsFromGMT() / 3600)
        let device = DeviceStatus(name: "Your ring", lastSync: RingService.lastSync)
        do {
            snapshot = try await Self.buildSnapshot(path: path, tz: tz, device: device)
        } catch {
            banner = error.localizedDescription
        }
    }

    /// Summary building walks the whole database — keep it off the main actor.
    @concurrent
    nonisolated private static func buildSnapshot(path: String, tz: Int64, device: DeviceStatus) async throws -> HealthSnapshot {
        let summary = Data(summaryJson(dbPath: path, tzOffset: tz).utf8)
        let hourly = Data(hourlyHrJson(dbPath: path, tzOffset: tz, days: 30).utf8)
        return try SummaryAdapter.snapshot(summary: summary, hourlyHR: hourly, device: device)
    }

    // MARK: Live

    func toggleLive() {
        if live.isActive {
            live.stop()
        } else if mode == .ring {
            ring.startLive(feed: live, baseline: snapshot?.baselines ?? .population)
        } else {
            live.startDemo(baseline: snapshot?.baselines ?? .population)
        }
    }

    // MARK: Onboarding

    func completeOnboarding(mode: Mode) {
        self.mode = mode
        Task { await load() }
    }

    func resetApp() {
        live.stop()
        ring.forget()
        mode = nil
        snapshot = nil
    }
}
