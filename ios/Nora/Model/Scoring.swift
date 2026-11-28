import Foundation

/// Nora's scores. Transparent by design: every score is a weighted mean of
/// contributors the user can see, each mapped to 0…1 by a simple curve against the
/// wearer's own baseline. When the core supplies a ported sleep score, it wins.
///
/// These are Nora's own scores — they are not Oura's and won't match them exactly.
nonisolated enum Scoring {
    static func apply(to days: [DayRecord], baselines: Baselines) -> [DayRecord] {
        days.enumerated().map { i, day in
            var d = day
            let history = Array(days[..<i].suffix(14))
            d.sleepScore = sleep(day.night, baselines: baselines)
            d.activityScore = activity(day.activity, previous: history.last?.activity)
            d.readiness = readiness(day, history: history, baselines: baselines)
            return d
        }
    }

    // MARK: Sleep

    static func sleep(_ night: SleepNight?, baselines: Baselines) -> Score {
        guard let n = night, let totalSleep = n.totalSleep, let efficiency = n.efficiency, let latency = n.latency,
              totalSleep > 3600 || n.coreScore != nil else { return .empty }
        let hours = totalSleep / 3600
        let contributors = [
            Contributor(title: "Total sleep", value: Format.duration(totalSleep),
                        fraction: ramp(hours, from: 5, to: max(8.2, baselines.sleepHours + 0.4))),
            Contributor(title: "Efficiency", value: "\(Int(efficiency * 100))%",
                        fraction: ramp(efficiency, from: 0.75, to: 0.96)),
            Contributor(title: "Deep sleep", value: Format.duration(n.duration(.deep)),
                        fraction: ramp(n.fraction(.deep), from: 0.08, to: 0.21)),
            Contributor(title: "REM sleep", value: Format.duration(n.duration(.rem)),
                        fraction: ramp(n.fraction(.rem), from: 0.12, to: 0.25)),
            Contributor(title: "Latency", value: Format.duration(latency),
                        fraction: latency < 60 * 5 ? 0.75 : 1 - ramp(latency / 60, from: 20, to: 60)),
            Contributor(title: "Timing", value: n.start.formatted(.dateTime.hour().minute()),
                        fraction: timing(n.start)),
        ]
        let weights = [0.35, 0.15, 0.15, 0.15, 0.10, 0.10]
        let computed = weighted(contributors, weights)
        return Score(value: n.coreScore ?? computed, contributors: contributors)
    }

    // MARK: Readiness

    static func readiness(_ day: DayRecord, history: [DayRecord], baselines: Baselines) -> Score {
        guard let n = day.night else { return .empty }
        var contributors: [Contributor] = []
        var weights: [Double] = []

        if let rhr = n.restingHR {
            // Lower is better; 0 at +8 bpm over baseline, 1 at/below baseline.
            contributors.append(Contributor(title: "Resting heart rate", value: "\(Int(rhr)) bpm",
                                            fraction: 1 - ramp(rhr - baselines.restingHR, from: 0, to: 8)))
            weights.append(0.25)
        }
        if let hrv = n.averageHRV {
            contributors.append(Contributor(title: "HRV balance", value: "\(Int(hrv)) ms",
                                            fraction: ramp(hrv / baselines.hrv, from: 0.7, to: 1.15)))
            weights.append(0.25)
        }
        if let t = n.temperatureDelta {
            contributors.append(Contributor(title: "Body temperature", value: "\(Format.signed(t))°",
                                            fraction: 1 - ramp(abs(t), from: 0.2, to: 1.0)))
            weights.append(0.15)
        }
        let s = sleep(n, baselines: baselines)
        if let sv = s.value {
            contributors.append(Contributor(title: "Last night's sleep", value: "\(sv)",
                                            fraction: Double(sv) / 100))
            weights.append(0.2)
        }
        let recent = history.suffix(7).compactMap(\.sleepHours)
        if !recent.isEmpty {
            let avg = recent.reduce(0, +) / Double(recent.count)
            contributors.append(Contributor(title: "Sleep balance", value: Format.duration(avg * 3600) + " avg",
                                            fraction: ramp(avg, from: 5.5, to: baselines.sleepHours)))
            weights.append(0.15)
        }
        guard !contributors.isEmpty else { return .empty }
        return Score(value: weighted(contributors, weights), contributors: contributors)
    }

    // MARK: Activity

    static func activity(_ a: ActivityDay?, previous: ActivityDay?) -> Score {
        guard let a else { return .empty }
        let contributors = [
            Contributor(title: "Daily goal", value: "\(Int(Preferences.energy.value(fromKcal: a.activeKcal).rounded()).formatted()) / \(Format.energy(a.goalKcal))",
                        fraction: ramp(a.goalProgress, from: 0.2, to: 1.0)),
            Contributor(title: "Steps", value: a.steps.formatted(),
                        fraction: ramp(Double(a.steps), from: 2000, to: 9000)),
            Contributor(title: "Training", value: a.workouts.isEmpty ? "Rest" : "\(a.workouts.count) session\(a.workouts.count == 1 ? "" : "s")",
                        fraction: a.workouts.isEmpty ? 0.6 : 1),
            Contributor(title: "Recovery time", value: (previous?.goalProgress ?? 0) > 1.3 ? "Needed" : "Balanced",
                        fraction: (previous?.goalProgress ?? 0) > 1.3 ? 0.55 : 1),
        ]
        return Score(value: weighted(contributors, [0.4, 0.3, 0.15, 0.15]), contributors: contributors)
    }

    // MARK: Helpers

    /// Linear 0→1 between `from` and `to`, clamped. Works for descending ranges too.
    static func ramp(_ x: Double, from a: Double, to b: Double) -> Double {
        guard a != b else { return x >= b ? 1 : 0 }
        return ((x - a) / (b - a)).clamped(to: 0...1)
    }

    /// Bedtime between 21:30 and 00:30 is ideal; falls off over the next 2 h.
    static func timing(_ start: Date) -> Double {
        let c = Calendar.current.dateComponents([.hour, .minute], from: start)
        var h = Double(c.hour ?? 0) + Double(c.minute ?? 0) / 60
        if h < 12 { h += 24 }
        if (21.5...24.5).contains(h) { return 1 }
        let off = h < 21.5 ? 21.5 - h : h - 24.5
        return 1 - ramp(off, from: 0, to: 2)
    }

    private static func weighted(_ cs: [Contributor], _ ws: [Double]) -> Int {
        let total = ws.reduce(0, +)
        let sum = zip(cs, ws).reduce(0) { $0 + $1.0.fraction * $1.1 }
        // Map 0…1 onto 40…98: a terrible night still isn't zero, and a perfect
        // score should feel earned rather than routine.
        return Int((40 + 58 * sum / total).rounded())
    }
}
