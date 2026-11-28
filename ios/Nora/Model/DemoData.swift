import Foundation

/// Deterministic, physiologically plausible data for demo mode, previews and CI
/// screenshots. Same seed → same month, so screenshots are stable run to run.
nonisolated enum DemoData {
    static func snapshot(days count: Int = 30, now: Date = .now, seed: UInt64 = 0x5EED_2026) -> HealthSnapshot {
        var rng = SplitMix64(seed: seed)
        let cal = Calendar.current
        // Before mid-morning "today" barely exists yet; anchor the demo on yesterday
        // evening so every screen shows a complete night and day.
        var now = now
        if cal.component(.hour, from: now) < 10 {
            now = cal.date(bySettingHour: 21, minute: 30, second: 0,
                           of: cal.date(byAdding: .day, value: -1, to: now)!)!
        }
        let today = cal.startOfDay(for: now)
        let baselines = Baselines(restingHR: 54, hrv: 58, respiratoryRate: 14.2, sleepHours: 7.6)

        var days: [DayRecord] = []
        for offset in stride(from: count - 1, through: 0, by: -1) {
            let day = cal.date(byAdding: .day, value: -offset, to: today)!
            let isToday = offset == 0
            // A rough patch a week ago makes the trends worth looking at.
            let strain = (offset >= 6 && offset <= 8) ? 1.0 : 0.0
            let night = makeNight(wakeDay: day, strain: strain, baselines: baselines, rng: &rng)
            let wake = night.end
            let dayEnd = isToday ? now : cal.date(bySettingHour: 23, minute: 0, second: 0, of: day)!
            let (hr, stress) = makeDaytime(from: wake, to: dayEnd, resting: night.restingHR ?? 55, rng: &rng)
            let activity = makeActivity(day: day, from: wake, to: dayEnd, partial: isToday, rng: &rng)
            days.append(DayRecord(
                id: day.formatted(.iso8601.year().month().day()),
                date: day, night: night, activity: activity, heartRate: hr, stress: stress
            ))
        }
        days = Scoring.apply(to: days, baselines: baselines)
        let device = DeviceStatus(name: "Nora Demo Ring", serial: "DEMO-0001", firmware: "2.1.3",
                                  battery: 72, lastSync: now.addingTimeInterval(-6 * 60))
        return HealthSnapshot(days: days, baselines: baselines, device: device)
    }

    // MARK: Night

    private static func makeNight(wakeDay: Date, strain: Double, baselines: Baselines,
                                  rng: inout SplitMix64) -> SleepNight {
        let cal = Calendar.current
        let prev = cal.date(byAdding: .day, value: -1, to: wakeDay)!
        let bedMinutes = 23 * 60 + 5 + rng.int(-35...45) + Int(strain * 50)
        let start = cal.startOfDay(for: prev).addingTimeInterval(Double(bedMinutes) * 60)
        let length = (7.7 + rng.double(-0.7...0.6) - strain * 1.1) * 3600
        let end = start.addingTimeInterval(length)

        // Stages: ~90-minute cycles, deep front-loaded, REM back-loaded.
        var segments: [StageSegment] = []
        var t = start
        let latency = Double(rng.int(4...18)) * 60
        segments.append(StageSegment(stage: .awake, start: t, end: t + latency)); t += latency
        var cycle = 0
        while t < end {
            let progress = t.timeIntervalSince(start) / length
            let deepMin = max(2, (26 - 24 * progress) * (1 - strain * 0.4) + rng.double(-5...5))
            let remMin = max(6, 10 + 30 * progress + rng.double(-5...6))
            let plan: [(SleepStage, Double)] = [
                (.light, 30 + rng.double(-6...10)),
                (.deep, deepMin),
                (.light, 14 + rng.double(-4...6)),
                (.rem, remMin),
            ] + (rng.double(0...1) < 0.55 + strain * 0.3 ? [(.awake, rng.double(2...9))] : [])
            for (stage, minutes) in plan {
                let e = min(end, t + minutes * 60)
                if e > t { segments.append(StageSegment(stage: stage, start: t, end: e)) }
                t = e
                if t >= end { break }
            }
            cycle += 1
        }

        // Physiology every 5 minutes: HR dips to the nadir mid-night, HRV mirrors it.
        let rhr = baselines.restingHR + rng.double(-2...2) + strain * 6
        let hrvMean = baselines.hrv * (1 + rng.double(-0.12...0.12) - strain * 0.3)
        var hr: [TimedValue] = [], hrv: [TimedValue] = []
        var s = start
        while s <= end {
            let p = s.timeIntervalSince(start) / length
            let dip = sin(.pi * min(p * 1.4, 1))
            hr.append(TimedValue(date: s, value: (rhr + 9 - 9 * dip + rng.double(-1.5...1.5)).rounded()))
            hrv.append(TimedValue(date: s, value: max(12, hrvMean * (0.75 + 0.4 * dip) + rng.double(-6...6)).rounded()))
            s += 300
        }
        let temp = strain > 0 ? 0.55 + rng.double(-0.1...0.15) : rng.double(-0.3...0.3)
        return SleepNight(
            id: wakeDay.formatted(.iso8601.year().month().day()),
            start: start, end: end, segments: segments, heartRate: hr, hrv: hrv,
            restingHR: hr.map(\.value).min(), averageHRV: hrvMean.rounded(),
            temperatureDelta: (temp * 10).rounded() / 10,
            respiratoryRate: ((baselines.respiratoryRate + rng.double(-0.5...0.5) + strain) * 10).rounded() / 10,
            spo2: (96.5 + rng.double(-1.2...1.2)).rounded(), coreScore: nil
        )
    }

    // MARK: Daytime

    private static func makeDaytime(from wake: Date, to end: Date, resting: Double,
                                    rng: inout SplitMix64) -> ([TimedValue], [TimedValue]) {
        guard end > wake else { return ([], []) }
        var hr: [TimedValue] = [], stress: [TimedValue] = []
        var t = wake
        var level = resting + 14
        var load = 25.0
        let workoutHour = Double(rng.int(7...18))
        while t <= end {
            let hour = Double(Calendar.current.component(.hour, from: t))
                + Double(Calendar.current.component(.minute, from: t)) / 60
            let workout = abs(hour - workoutHour) < 0.6
            let target = workout ? resting + 85 : resting + 14 + 8 * sin((hour - 9) / 24 * 2 * .pi)
            level += (target - level) * 0.35 + rng.double(-3...3)
            hr.append(TimedValue(date: t, value: level.rounded()))
            if Int(t.timeIntervalSince(wake)) % 900 == 0 {
                let meeting = (10...16).contains(Int(hour)) ? 18.0 : 0
                load += ((workout ? 30 : 22 + meeting) - load) * 0.4 + rng.double(-8...8)
                stress.append(TimedValue(date: t, value: load.clamped(to: 0...100).rounded()))
            }
            t += 300
        }
        return (hr, stress)
    }

    // MARK: Activity

    private static func makeActivity(day: Date, from wake: Date, to end: Date, partial: Bool,
                                     rng: inout SplitMix64) -> ActivityDay {
        let cal = Calendar.current
        var intensity: [TimedValue] = []
        var t = cal.startOfDay(for: day)
        let workoutStart = cal.date(bySettingHour: rng.int(7...18), minute: rng.int(0...3) * 15, second: 0, of: day)!
        let hasWorkout = rng.double(0...1) < 0.65
        while t < min(end, cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: day))!) {
            let awake = t >= wake
            let inWorkout = hasWorkout && t >= workoutStart && t < workoutStart + 45 * 60
            let met = !awake ? 0.95 : inWorkout ? rng.double(6...9) : rng.double(1.2...2.8)
            intensity.append(TimedValue(date: t, value: (met * 10).rounded() / 10))
            t += 900
        }
        let fullDay = partial ? min(1, max(0, end.timeIntervalSince(wake)) / (16 * 3600)) : 1
        let steps = Int((Double(rng.int(5200...11800)) * fullDay).rounded())
        let active = (Double(steps) * 0.045 + (hasWorkout ? 320 : 0)) * (partial ? fullDay : 1)
        let workouts = hasWorkout && workoutStart < end ? [
            Workout(id: "w-\(day.timeIntervalSince1970)", kind: ["Run", "Cycling", "Strength", "Walk"][rng.int(0...3)],
                    symbol: "figure.run", start: workoutStart, end: workoutStart + 45 * 60,
                    averageHR: Double(rng.int(128...152)), kcal: Double(rng.int(280...420)))
        ] : []
        return ActivityDay(steps: steps, activeKcal: active.rounded(), totalKcal: (active + 1750).rounded(),
                           distanceMeters: Double(steps) * 0.76, goalKcal: Preferences.activeCalorieGoal,
                           intensity: intensity, workouts: workouts)
    }
}

/// Small, fast, seedable RNG (SplitMix64).
nonisolated struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func double(_ range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &self) }
    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
}
