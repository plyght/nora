import Foundation
import HealthKit

/// Steps from the Health app: the iPhone's own count (and an Apple Watch's), hour
/// by hour. The ring counts no steps, only how hard you moved each minute, so the
/// core uses these for every hour the phone or watch was carried and the ring's
/// estimate for the rest. Written to `phone_steps.json` beside the ring database.
enum HealthSteps {
    static let enabledKey = "health.stepsEnabled"
    /// How far back to share: enough for the trends Nora shows.
    private static let days = 35
    private static let store = HKHealthStore()
    private static var lastExport: Date?

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    static var fileURL: URL {
        RingService.databaseURL.deletingLastPathComponent().appendingPathComponent("phone_steps.json")
    }

    private static var stepType: HKQuantityType { HKQuantityType(.stepCount) }

    /// Asks for read access to steps (iOS never says whether it was granted: a
    /// refusal just reads as no steps, and the ring's estimate carries on).
    static func requestAccess() async {
        guard isAvailable else { return }
        do {
            try await store.requestAuthorization(toShare: [], read: [stepType])
        } catch {
            RingTrace.record("Health steps authorization failed error=\(RingTrace.error(error))")
        }
    }

    /// Turns sharing off and removes the exported counts.
    static func disable() {
        UserDefaults.standard.set(false, forKey: enabledKey)
        try? FileManager.default.removeItem(at: fileURL)
        lastExport = nil
    }

    /// Refreshes `phone_steps.json` (at most once a minute unless `force`).
    static func export(force: Bool = false) async {
        guard isEnabled, isAvailable else { return }
        if !force, let lastExport, Date.now.timeIntervalSince(lastExport) < 60 { return }
        lastExport = .now
        let calendar = Calendar.current
        let now = Date.now
        guard let start = calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now))
        else { return }
        let descriptor = HKStatisticsCollectionQueryDescriptor(
            predicate: .quantitySample(type: stepType, predicate: HKQuery.predicateForSamples(withStart: start, end: now)),
            options: .cumulativeSum,          // Health de-duplicates iPhone + Watch
            anchorDate: start,
            intervalComponents: DateComponents(hour: 1))
        do {
            let collection = try await descriptor.result(for: store)
            var hours: [[Double]] = []
            collection.enumerateStatistics(from: start, to: now) { stats, _ in
                guard let steps = stats.sumQuantity()?.doubleValue(for: .count()), steps > 0 else { return }
                hours.append([stats.startDate.timeIntervalSince1970.rounded(), steps.rounded()])
            }
            let data = try JSONSerialization.data(withJSONObject: ["hours": hours])
            try data.write(to: fileURL, options: .atomic)
            RingTrace.record("Health steps exported hours=\(hours.count)")
        } catch {
            RingTrace.record("Health steps export failed error=\(RingTrace.error(error))")
        }
    }
}
