import SwiftUI

// Nora's own health model. Both data sources produce it: the demo generator
// directly, and the ring source by adapting the Rust core's summary JSON. Screens
// only ever see these types.

nonisolated struct TimedValue: Codable, Identifiable, Hashable, Sendable {
    let date: Date
    let value: Double
    var id: Date { date }
}

// MARK: - Sleep

nonisolated enum SleepStage: Int, CaseIterable, Codable, Sendable {
    case awake = 0, rem, light, deep

    /// Hypnogram lane, top to bottom.
    var lane: Int { rawValue }

    static let displayOrder: [SleepStage] = [.deep, .light, .rem, .awake]

    var title: String {
        switch self {
        case .awake: "Awake"
        case .rem: "REM"
        case .light: "Light"
        case .deep: "Deep"
        }
    }

    var color: Color {
        switch self {
        case .awake: Palette.stageAwake
        case .rem: Palette.stageREM
        case .light: Palette.stageLight
        case .deep: Palette.stageDeep
        }
    }
}

nonisolated struct StageSegment: Codable, Hashable, Sendable {
    let stage: SleepStage
    let start: Date
    let end: Date
    var duration: TimeInterval { end.timeIntervalSince(start) }
}

nonisolated struct SleepNight: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let start: Date
    let end: Date
    let segments: [StageSegment]
    let heartRate: [TimedValue]
    let hrv: [TimedValue]
    let restingHR: Double?
    let averageHRV: Double?
    let temperatureDelta: Double?
    let respiratoryRate: Double?
    /// Nights the temperature baseline rests on; under 3 it is an early reading.
    var temperatureBaselineNights: Int? = nil
    let spo2: Double?
    /// Score straight from the core when it computed one.
    let coreScore: Int?
    var stagingComplete: Bool? = nil
    var heartRateSource: String? = nil
    /// Where the stages came from: "ring" (the ring's own analysis) or "signals"
    /// (estimated by Nora from heart rate, HRV and motion). Nil in older caches.
    var stagingSource: String? = nil
    /// The core's asleep time (s), used only when there are no stage segments.
    var asleepHint: TimeInterval? = nil

    /// Stages were estimated from signals rather than scored by the ring.
    var isEstimated: Bool { stagingSource == "signals" }
    /// Whether there's anything to say about sleep time at all (vs. only a bed window).
    var hasSleepData: Bool { totalSleep != nil }

    var timeInBed: TimeInterval { end.timeIntervalSince(start) }

    var hasCompleteStaging: Bool {
        guard timeInBed > 0, !segments.isEmpty else { return false }
        if let stagingComplete { return stagingComplete }
        var cursor = start
        for segment in segments {
            guard abs(segment.start.timeIntervalSince(cursor)) <= 1,
                  segment.end > segment.start else { return false }
            cursor = segment.end
        }
        return abs(end.timeIntervalSince(cursor)) <= 1
    }

    var heartRateIsInBedPulse: Bool { heartRateSource == "in_bed_pulse" }

    func duration(_ stage: SleepStage) -> TimeInterval {
        segments.filter { $0.stage == stage }.reduce(0) { $0 + $1.duration }
    }

    /// Asleep time: from complete staging, else the core's own estimate when there
    /// are no stages at all; nil (shown as "–") rather than a misleading 0.
    var totalSleep: TimeInterval? {
        guard hasCompleteStaging else {
            guard segments.isEmpty, let asleepHint, asleepHint > 0 else { return nil }
            return asleepHint
        }
        return segments.filter { $0.stage != .awake }.reduce(0) { $0 + $1.duration }
    }

    func fraction(_ stage: SleepStage) -> Double {
        let total = segments.reduce(0) { $0 + $1.duration }
        return total > 0 ? duration(stage) / total : 0
    }

    var efficiency: Double? { totalSleep.map { $0 / timeInBed } }

    /// Time from lights-out to the first non-awake segment.
    var latency: TimeInterval? {
        guard hasCompleteStaging, let first = segments.first(where: { $0.stage != .awake }) else { return nil }
        return first.start.timeIntervalSince(start)
    }

    var lowestHR: Double? { heartRate.map(\.value).min() }
}

// MARK: - Activity

nonisolated struct Workout: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let kind: String
    let symbol: String
    let start: Date
    let end: Date
    let averageHR: Double?
    let kcal: Double?
    var duration: TimeInterval { end.timeIntervalSince(start) }
}

nonisolated struct ActivityDay: Codable, Hashable, Sendable {
    let steps: Int
    let activeKcal: Double
    let totalKcal: Double
    let distanceMeters: Double
    let goalKcal: Double
    /// MET intensity through the day (15-minute buckets).
    let intensity: [TimedValue]
    let workouts: [Workout]

    var goalProgress: Double { goalKcal > 0 ? activeKcal / goalKcal : 0 }
}

// MARK: - Scores

nonisolated struct Contributor: Codable, Identifiable, Hashable, Sendable {
    let title: String
    let value: String
    /// 0…1 — how well this factor is doing.
    let fraction: Double
    var id: String { title }

    var status: (String, Color) {
        switch fraction {
        case 0.85...: ("Optimal", Palette.good)
        case 0.65..<0.85: ("Good", Palette.textSecondary)
        case 0.45..<0.65: ("Fair", Palette.caution)
        default: ("Pay attention", Palette.attention)
        }
    }
}

nonisolated struct Score: Codable, Hashable, Sendable {
    let value: Int?
    let contributors: [Contributor]

    static let empty = Score(value: nil, contributors: [])

    var verdict: String {
        guard let value else { return "Not enough data" }
        switch value {
        case 85...: return "Optimal"
        case 70..<85: return "Good"
        case 60..<70: return "Fair"
        default: return "Pay attention"
        }
    }
}

// MARK: - Day

nonisolated struct DayRecord: Codable, Identifiable, Hashable, Sendable {
    /// yyyy-MM-dd of the (wake) day.
    let id: String
    let date: Date
    let night: SleepNight?
    let activity: ActivityDay?
    /// Daytime heart rate, ~5-minute resolution.
    let heartRate: [TimedValue]
    /// Daytime stress 0–100, ~15-minute resolution.
    let stress: [TimedValue]
    var readiness: Score = .empty
    var sleepScore: Score = .empty
    var activityScore: Score = .empty
}

nonisolated struct Baselines: Codable, Hashable, Sendable {
    var restingHR: Double
    var hrv: Double
    var respiratoryRate: Double
    var sleepHours: Double

    static let population = Baselines(restingHR: 60, hrv: 45, respiratoryRate: 14.5, sleepHours: 7.5)
}

nonisolated struct DeviceStatus: Codable, Hashable, Sendable {
    var name: String
    var serial: String?
    var firmware: String?
    var battery: Int?
    var charging: Bool = false
    var lastSync: Date?
    var batteryHistory: [TimedValue]?
}

nonisolated struct BatteryTrend: Sendable {
    let charging: Bool
    let remaining: TimeInterval

    static func chargingSegment(from earlier: TimedValue, to later: TimedValue) -> Bool {
        let span = later.date.timeIntervalSince(earlier.date)
        return span > 0 && span <= 6 * 3_600 && later.value >= earlier.value + 1
    }

    static func estimate(_ readings: [TimedValue], at now: Date = .now) -> BatteryTrend? {
        guard readings.count >= 3, let latest = readings.last,
              now.timeIntervalSince(latest.date) >= -300,
              let previous = readings.dropLast().last(where: { abs(latest.value - $0.value) >= 1 })
        else { return nil }
        let charging = latest.value > previous.value
        let age = max(0, now.timeIntervalSince(latest.date))
        let minimumSpan: TimeInterval = charging ? 600 : 7_200
        let maximumSpan: TimeInterval = charging ? 10_800 : 172_800
        guard age <= (charging ? 3_600 : 21_600), charging ? latest.value < 100 : latest.value > 0 else {
            return nil
        }

        var newer = latest
        for (index, earlier) in readings.dropLast().reversed().enumerated() {
            let span = latest.date.timeIntervalSince(earlier.date)
            if span > maximumSpan || newer.date.timeIntervalSince(earlier.date) > 21_600 { break }
            let step = newer.value - earlier.value
            if charging ? step < -1 : step > 1 { break }
            newer = earlier
            let change = charging ? latest.value - earlier.value : earlier.value - latest.value
            guard index >= 1, span >= minimumSpan, change >= 5 else { continue }
            let percentRemaining = charging ? 100 - latest.value : latest.value
            let remaining = span * percentRemaining / change - age
            guard remaining >= 60, remaining <= 14 * 86_400 else { return nil }
            return BatteryTrend(charging: charging, remaining: remaining)
        }
        return nil
    }
}

nonisolated struct RingSleepEvidence: Codable, Hashable, Sendable {
    let evaluatedUnix: Double
    let motion: Motion
    let ringState: RingState
    let nocturnalTemperature: Bool

    enum Motion: String, Codable, Hashable, Sendable { case quiet, active, unknown }
    enum RingState: String, Codable, Hashable, Sendable { case asleep, unknown }

    enum CodingKeys: String, CodingKey {
        case evaluatedUnix = "evaluated_unix"
        case motion
        case ringState = "ring_state"
        case nocturnalTemperature = "nocturnal_temperature"
    }
}

/// Everything the app shows, in one value.
nonisolated struct HealthSnapshot: Codable, Hashable, Sendable {
    /// Ascending by date; the last is today.
    var days: [DayRecord]
    var baselines: Baselines
    var device: DeviceStatus
    var sleepLiveEvidence: RingSleepEvidence? = nil

    var today: DayRecord? { days.last }

    /// Whether `baselines` can honestly be called the wearer's own: until there
    /// are four nights with data they are mostly population defaults, so copy
    /// should not say "your usual" yet.
    var hasPersonalBaseline: Bool { days.count(where: { $0.night != nil }) >= 4 }

    func trend(_ keyPath: KeyPath<DayRecord, Double?>, last n: Int = 14) -> [Double] {
        days.suffix(n).compactMap { $0[keyPath: keyPath] }
    }
}

nonisolated extension DayRecord {
    var readinessValue: Double? { readiness.value.map(Double.init) }
    var availableSleepScore: Score { night?.hasCompleteStaging == true ? sleepScore : .empty }
    var sleepValue: Double? { availableSleepScore.value.map(Double.init) }
    var activityValue: Double? { activityScore.value.map(Double.init) }
    var restingHR: Double? { night?.restingHR }
    var hrv: Double? { night?.averageHRV }
    var temperatureDelta: Double? { night?.temperatureDelta }
    var spo2: Double? { night?.spo2 }
    var respiratoryRate: Double? { night?.respiratoryRate }
    var sleepHours: Double? { night?.totalSleep.map { $0 / 3600 } }
    var steps: Double? { activity.map { Double($0.steps) } }
    var averageStress: Double? {
        stress.isEmpty ? nil : stress.map(\.value).reduce(0, +) / Double(stress.count)
    }
}

// MARK: - Formatting

nonisolated enum Format {
    static func duration(_ t: TimeInterval?) -> String {
        guard let t, t.isFinite else { return "–" }
        let minutes = Int((t / 60).rounded())
        let h = minutes / 60, m = minutes % 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    static func number(_ v: Double?, digits: Int = 0) -> String {
        guard let v, v.isFinite else { return "–" }
        return v.formatted(.number.precision(.fractionLength(digits)))
    }

    static func signed(_ v: Double?, digits: Int = 1) -> String {
        guard let v, v.isFinite else { return "–" }
        return v.formatted(.number.precision(.fractionLength(digits)).sign(strategy: .always()))
    }

    static func relative(_ date: Date?, now: Date = .now) -> String {
        guard let date else { return "Never" }
        if now.timeIntervalSince(date) < 60 { return "Just now" }
        return date.formatted(.relative(presentation: .named))
    }
}

// MARK: - Snapshot cache

/// The last snapshot on disk, so a cold launch renders real data on the first frame —
/// before Bluetooth, the database or the Rust core do anything.
nonisolated enum SnapshotCache {
    private static func url(_ name: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
    }
    private static var url: URL { url("snapshot.json") }
    /// The last few days alone: small enough to decode before the first frame
    /// without holding up the launch. The full history follows off the main thread.
    private static var recentURL: URL { url("snapshot-recent.json") }
    static let recentDays = 8

    static func load() -> HealthSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HealthSnapshot.self, from: data)
    }

    static var hasRecent: Bool { FileManager.default.fileExists(atPath: recentURL.path) }

    static func loadRecent() -> HealthSnapshot? {
        guard let data = try? Data(contentsOf: recentURL) else { return nil }
        return try? JSONDecoder().decode(HealthSnapshot.self, from: data)
    }

    static func save(_ snapshot: HealthSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
        var recent = snapshot
        recent.days = Array(snapshot.days.suffix(recentDays))
        if let small = try? JSONEncoder().encode(recent) { try? small.write(to: recentURL, options: .atomic) }
    }

    static func clear() {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: recentURL)
    }
}
