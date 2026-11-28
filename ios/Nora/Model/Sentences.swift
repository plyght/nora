import Foundation

/// The sentences at the top of Today, Sleep and Activity: written by hand, a few
/// ways for each situation, chosen from the data and varied by day (stable within
/// a day). They use summary markup: **figures** shown bright, {icons} inline.
nonisolated enum Sentences {

    // MARK: Today

    /// "Good afternoon. A short night: {sleep} **5h 56m**, and {hrv} **HRV is down**. Take it gently today."
    static func today(_ day: DayRecord, baselines: Baselines?, now: Date = .now,
                      calendar: Calendar = .current) -> String {
        var parts = [greeting(now, calendar: calendar) + "."]
        if let night = day.night, let slept = night.totalSleep, slept >= 60 {
            parts.append(sleepClause(night, slept: slept, baselines: baselines, day: day))
        } else if let night = day.night, night.totalSleep == nil, night.timeInBed >= 30 * 60 {
            parts.append("You were in bed for {sleep} **\(Format.duration(night.timeInBed))**.")
        }
        if let readiness = day.readiness.value {
            // Never "push" in the same breath as a dip in HRV.
            let hrvDown = day.night?.averageHRV.flatMap { hrv in baselines.map { hrv / max($0.hrv, 1) <= 0.92 } } ?? false
            parts.append(advice(hrvDown ? min(readiness, 84) : readiness, day: day))
        }
        return parts.joined(separator: " ")
    }

    private static func sleepClause(_ night: SleepNight, slept: TimeInterval, baselines: Baselines?,
                                    day: DayRecord) -> String {
        let about = night.isEstimated ? "about " : ""
        let figure = "{sleep} **\(about)\(Format.duration(slept))**"
        let hours = slept / 3600
        let usual = baselines?.sleepHours ?? 7.5
        let options: [String]
        if hours < min(6, usual - 1) {
            options = ["A short night: \(figure)", "Only \(figure) of sleep last night", "You slept \(figure), a little short"]
        } else if hours >= max(7.5, usual) {
            options = ["A full night: \(figure)", "You slept a solid \(figure)", "\(figure) of sleep, nicely rested"]
        } else {
            options = ["You slept \(figure)", "\(figure) of sleep last night", "A steady night: \(figure)"]
        }
        var clause = pick(options, day.id, "sleep")
        if let hrv = night.averageHRV, let baselines {
            let ratio = hrv / max(baselines.hrv, 1)
            if ratio >= 1.08 {
                clause += pick([", and {hrv} **HRV is up**", ", with {hrv} **HRV above your usual**"], day.id, "hrv")
            } else if ratio <= 0.92 {
                clause += pick([", and {hrv} **HRV is down**", ", with {hrv} **HRV below your usual**"], day.id, "hrv")
            }
        }
        return clause.prefix(1).uppercased() + clause.dropFirst() + "."
    }

    private static func advice(_ readiness: Int, day: DayRecord) -> String {
        switch readiness {
        case 85...:
            pick(["A good day to push.", "You're primed, so make the most of it.", "Plenty in the tank today."], day.id, "advice")
        case 70..<85:
            pick(["A steady day ahead.", "Good for a normal day.", "Keep a comfortable pace."], day.id, "advice")
        default:
            pick(["Keep today easy.", "Take it gently today.", "An easy day will help you recover."], day.id, "advice")
        }
    }

    // MARK: Sleep

    /// "You slept {sleep} **7h 38m**, with **1h 42m deep**, and barely woke."
    static func sleep(_ night: SleepNight, day: DayRecord) -> String {
        guard let slept = night.totalSleep else {
            return "You were in bed for {sleep} **\(Format.duration(night.timeInBed))**."
        }
        let about = night.isEstimated ? "about " : ""
        let figure = "{sleep} **\(about)\(Format.duration(slept))**"
        let deep = night.duration(.deep)
        var s: String
        if deep >= 15 * 60 {
            let deepFigure = "**\(Format.duration(deep)) deep**"
            s = pick(["You slept \(figure), with \(deepFigure)",
                      "\(figure) asleep, \(deepFigure)",
                      "A night of \(figure), \(deepFigure)"], day.id, "sleep")
        } else {
            s = pick(["You slept \(figure)", "\(figure) asleep last night", "A night of \(figure)"], day.id, "sleep")
        }
        if let efficiency = night.efficiency {
            if efficiency >= 0.92 {
                s += pick([", and barely woke", ", sleeping straight through"], day.id, "eff")
            } else if efficiency < 0.8 {
                s += pick([", with a restless stretch", ", though you were up a while"], day.id, "eff")
            }
        }
        return s + "."
    }

    // MARK: Activity

    /// "{steps} **9,421 steps** and {activity} **365 active calories** so far, **66%** of your goal."
    static func activity(_ activity: ActivityDay, day: DayRecord, now: Date = .now,
                         calendar: Calendar = .current) -> String {
        let steps = "{steps} **\(activity.steps.formatted()) steps**"
        let energy = Preferences.energy
        let kcal = "{activity} **\(Int(energy.value(fromKcal: activity.activeKcal).rounded()).formatted()) active \(energy.phrase)**"
        let today = calendar.isDate(day.date, inSameDayAs: now)
        var s = pick(["\(steps) and \(kcal)",
                      "You've moved \(steps), burning \(kcal)",
                      "\(steps), \(kcal)"], day.id, "move")
        if today { s += " so far" }
        let goal = activity.goalProgress
        if goal >= 1 {
            s += pick([", goal reached", ", and your **goal is done**"], day.id, "goal")
        } else if goal > 0 {
            s += ", **\(Int((goal * 100).rounded()))%** of your goal"
        }
        if let workout = activity.workouts.first {
            s += ", with a \(workout.kind.lowercased())"
        }
        return s + "."
    }

    // MARK: Pieces

    static func greeting(_ now: Date, calendar: Calendar = .current) -> String {
        let h = calendar.component(.hour, from: now)
        return h < 5 ? "Good evening" : h < 12 ? "Good morning" : h < 18 ? "Good afternoon" : "Good evening"
    }

    /// One of `options`, the same all day for this slot, different across days.
    static func pick(_ options: [String], _ dayID: String, _ slot: String) -> String {
        guard !options.isEmpty else { return "" }
        var hash: UInt64 = 5381
        for byte in (dayID + slot).utf8 { hash = (hash &* 33) ^ UInt64(byte) }
        return options[Int(hash % UInt64(options.count))]
    }
}
