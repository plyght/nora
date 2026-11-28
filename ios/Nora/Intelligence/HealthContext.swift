import Foundation

// What the model gets to know: a compact, plain-text digest of the snapshot.
// Privacy-minded by construction: scores, durations, vitals and their baselines,
// activity, stress, live heart rate and ring battery. Never serials, firmware,
// keys, device names, locations or raw series.

/// An area the user can ask about. Seeds a chat and its suggestions.
nonisolated enum AskTopic: String, CaseIterable, Codable, Identifiable, Sendable {
    case general, sleep, readiness, activity, heart

    var id: String { rawValue }

    /// "Ask Nora about sleep".
    var subject: String {
        switch self {
        case .general: "your day"
        case .sleep: "sleep"
        case .readiness: "recovery"
        case .activity: "activity"
        case .heart: "your heart"
        }
    }

    /// The screen a tab summary sits on.
    var screenName: String {
        switch self {
        case .general: "Today"
        case .sleep: "Sleep"
        case .readiness: "Readiness"
        case .activity: "Activity"
        case .heart: "Heart"
        }
    }

    /// What a tab summary is about.
    var summaryFocus: String {
        switch self {
        case .sleep: "About the night only: how long and how well they slept, timing, stages, and overnight heart rate or HRV if notable."
        case .activity: "About movement only: steps, active calories, workouts and how the day's activity compares with their usual."
        case .readiness: "About recovery only: resting heart rate, HRV, temperature and what they mean for today."
        case .heart: "About heart only: resting and recent heart rate, HRV and stress."
        case .general: "About the day overall."
        }
    }

    /// "Ask about sleep".
    var buttonTitle: String {
        switch self {
        case .general: "Ask Nora"
        case .sleep: "Ask about sleep"
        case .readiness: "Ask about readiness"
        case .activity: "Ask about activity"
        case .heart: "Ask about heart"
        }
    }

    var suggestions: [String] {
        switch self {
        case .general: ["How am I doing today?", "What should I focus on?", "How was this week?"]
        case .sleep: ["How deep did I sleep last night?", "Why did I wake up tired?", "How can I sleep better tonight?"]
        case .readiness: ["Why is my readiness this score?", "Should I train today?", "What's dragging it down?"]
        case .activity: ["How active was I today?", "Am I moving enough this week?", "What's a good goal for today?"]
        case .heart: ["Is my resting heart rate normal for me?", "What does my HRV say?", "How's my heart trending?"]
        }
    }

    /// A line for the model about what the user opened the chat from.
    var focusNote: String? {
        switch self {
        case .general: nil
        case .sleep: "The user opened this chat from the Sleep screen; lead with sleep."
        case .readiness: "The user opened this chat from Readiness; lead with readiness and recovery."
        case .activity: "The user opened this chat from Activity; lead with movement and workouts."
        case .heart: "The user opened this chat from heart data; lead with resting HR, HRV and live heart rate."
        }
    }
}

nonisolated struct LiveReading: Hashable, Sendable {
    var bpm: Double
    var at: Date
    var isLive: Bool
}

nonisolated enum HealthContext {
    /// Nights of HRV needed before the core's baseline is the wearer's own.
    static let personalBaselineNights = 4

    static func isPersonalBaseline(_ snapshot: HealthSnapshot) -> Bool {
        // The core only publishes RHR/HRV baselines once it has enough nights;
        // until then SummaryAdapter keeps the population values.
        let b = snapshot.baselines, p = Baselines.population
        return snapshot.days.compactMap(\.hrv).count >= personalBaselineNights
            && (b.restingHR != p.restingHR || b.hrv != p.hrv)
    }

    /// The digest. `day` is the day being looked at (usually today).
    static func build(snapshot: HealthSnapshot, day: DayRecord? = nil, live: LiveReading? = nil,
                      now: Date = .now, calendar: Calendar = .current, historyDays: Int = 14) -> String {
        let f = Formatters(calendar: calendar)
        let day = day ?? snapshot.today
        var lines: [String] = []

        lines.append("Now: \(f.dateTime(now)) (\(NoraPrompt.partOfDay(now, calendar: calendar))).")
        if let day {
            let isToday = calendar.isDate(day.date, inSameDayAs: now)
            lines.append("Day in view: \(day.id)\(isToday ? " (today)" : "").")
        }

        let b = snapshot.baselines
        let nights = snapshot.days.compactMap(\.hrv).count
        if isPersonalBaseline(snapshot) {
            lines.append("Baselines (personal, from \(nights) nights): resting HR \(f.int(b.restingHR)) bpm, HRV \(f.int(b.hrv)) ms, sleep \(f.hours(b.sleepHours)).")
        } else {
            lines.append("Baselines (population defaults; only \(nights) nights of data so far, so comparisons are rough): resting HR \(f.int(b.restingHR)) bpm, HRV \(f.int(b.hrv)) ms, sleep \(f.hours(b.sleepHours)).")
        }

        var ring: [String] = []
        if let battery = snapshot.device.battery {
            ring.append("battery \(battery)%\(snapshot.device.charging ? " (charging)" : "")")
        }
        if let sync = snapshot.device.lastSync { ring.append("last synced \(f.ago(sync, now: now))") }
        if !ring.isEmpty { lines.append("Ring: \(ring.joined(separator: ", ")).") }

        if let live, now.timeIntervalSince(live.at) < 30 * 60 {
            lines.append("Heart rate right now: \(f.int(live.bpm)) bpm (\(live.isLive ? "live" : "ring reading"), \(f.ago(live.at, now: now))).")
        }

        if let day {
            lines.append("")
            lines.append("Day \(day.id) in detail:")
            lines += detail(day, baselines: b, f: f).map { "- " + $0 }
        }

        let history = snapshot.days.suffix(historyDays)
        if history.count > 1 {
            lines.append("")
            lines.append("Last \(history.count) days, oldest first (– = no data):")
            lines.append("date | readiness | sleep score | asleep | resting HR | HRV | steps | active kcal | stress")
            for d in history {
                lines.append([
                    d.id, f.opt(d.readiness.value), f.opt(d.availableSleepScore.value),
                    d.night?.totalSleep.map { f.duration($0) + (d.night?.isEstimated == true ? "~" : "") } ?? "–",
                    f.opt(d.restingHR), f.opt(d.hrv), f.opt(d.activity?.steps), f.opt(d.activity?.activeKcal),
                    f.opt(d.averageStress),
                ].joined(separator: " | "))
            }
            lines.append("(~ = sleep estimated from signals, not staged by the ring.)")
        }
        return lines.joined(separator: "\n")
    }

    private static func detail(_ day: DayRecord, baselines b: Baselines, f: Formatters) -> [String] {
        var out: [String] = []
        if let r = day.readiness.value {
            out.append("Readiness \(r) (\(day.readiness.verdict))\(contributors(day.readiness))")
        }
        if let n = day.night {
            var s: [String] = []
            if let asleep = n.totalSleep {
                s.append("\(n.isEstimated ? "about " : "")\(f.duration(asleep)) asleep of \(f.duration(n.timeInBed)) in bed")
                if let e = n.efficiency { s.append("efficiency \(f.int(e * 100))%") }
            } else {
                s.append("\(f.duration(n.timeInBed)) in bed, asleep time unknown")
            }
            s.append("\(f.clock(n.start))–\(f.clock(n.end))")
            if n.isEstimated { s.append("stages estimated from heart rate and motion, not scored by the ring") }
            if n.hasCompleteStaging {
                s.append(SleepStage.displayOrder.map { "\($0.title.lowercased()) \(f.duration(n.duration($0)))" }.joined(separator: ", "))
            }
            if let l = n.latency { s.append("fell asleep in \(f.duration(l))") }
            out.append("Sleep: " + s.joined(separator: "; "))
            if let v = day.availableSleepScore.value {
                out.append("Sleep score \(v) (\(day.availableSleepScore.verdict))\(contributors(day.availableSleepScore))")
            }
            var v: [String] = []
            if let rhr = n.restingHR { v.append("resting HR \(f.int(rhr)) bpm (usual \(f.int(b.restingHR)), \(f.signedInt(rhr - b.restingHR)))") }
            if let hrv = n.averageHRV { v.append("HRV \(f.int(hrv)) ms (usual \(f.int(b.hrv)), \(f.signedInt((hrv / b.hrv - 1) * 100))%)") }
            if let low = n.lowestHR { v.append("lowest HR \(f.int(low))") }
            if let t = n.temperatureDelta { v.append("temperature \(f.signed1(t)) °C vs baseline") }
            if let rr = n.respiratoryRate { v.append("breathing \(f.one(rr))/min") }
            if let o = n.spo2 { v.append("SpO2 \(f.int(o))%") }
            if !v.isEmpty { out.append("Overnight: " + v.joined(separator: ", ")) }
        } else {
            out.append("Sleep: no night recorded")
        }
        if let a = day.activity {
            var s = ["\(a.steps) steps", "\(f.int(a.activeKcal)) active kcal"]
            if a.goalKcal > 0 { s.append("goal \(f.int(a.goalKcal)) (\(f.int(a.goalProgress * 100))%)") }
            if a.distanceMeters > 0 { s.append("\(f.one(a.distanceMeters / 1000)) km") }
            out.append("Activity: " + s.joined(separator: ", "))
            for w in a.workouts {
                out.append("Workout: \(w.kind), \(f.duration(w.duration)) at \(f.clock(w.start))\(w.averageHR.map { ", avg HR \(f.int($0))" } ?? "")")
            }
            if let v = day.activityScore.value {
                out.append("Activity score \(v) (\(day.activityScore.verdict))\(contributors(day.activityScore))")
            }
        }
        if let stress = day.averageStress, let peak = day.stress.map(\.value).max() {
            out.append("Daytime stress: average \(f.int(stress)), peak \(f.int(peak)) (0–100)")
        }
        let hr = day.heartRate.map(\.value)
        if let lo = hr.min(), let hi = hr.max(), let last = day.heartRate.last {
            out.append("Daytime heart rate: \(f.int(lo))–\(f.int(hi)) bpm, latest \(f.int(last.value)) at \(f.clock(last.date))")
        }
        return out
    }

    private static func contributors(_ score: Score) -> String {
        guard !score.contributors.isEmpty else { return "" }
        return ". Contributors: " + score.contributors.map {
            "\($0.title) \($0.value) (\($0.status.0.lowercased()))"
        }.joined(separator: ", ")
    }

    /// A stable fingerprint of what a summary of `day` depends on: if it changes,
    /// there's new data worth a new summary. (Not `Hasher`: that's seeded per launch.)
    static func fingerprint(_ day: DayRecord) -> String {
        func r(_ v: Double?) -> String { v.map { String(Int($0.rounded())) } ?? "-" }
        return [
            day.id, r(day.readinessValue), r(day.sleepValue), r(day.activityValue),
            r(day.night?.totalSleep.map { $0 / 300 }), r(day.restingHR), r(day.hrv),
            r(day.activity.map { Double($0.steps) / 500 }), r(day.activity.map { Double($0.workouts.count) }),
            r(day.averageStress.map { $0 / 5 }),
        ].joined(separator: "|")
    }
}

/// Deterministic, locale-free formatting (the model reads it, and tests pin it).
nonisolated struct Formatters {
    let calendar: Calendar

    func int(_ v: Double) -> String { v.isFinite ? String(Int(v.rounded())) : "–" }
    func one(_ v: Double) -> String { v.isFinite ? String(format: "%.1f", v) : "–" }
    func signed1(_ v: Double) -> String { v.isFinite ? String(format: "%+.1f", v) : "–" }
    func signedInt(_ v: Double) -> String {
        guard v.isFinite else { return "–" }
        let i = Int(v.rounded())
        return i > 0 ? "+\(i)" : "\(i)"
    }
    func opt(_ v: Int?) -> String { v.map(String.init) ?? "–" }
    func opt(_ v: Double?) -> String { v.map(int) ?? "–" }
    func hours(_ h: Double) -> String { duration(h * 3600) }

    func duration(_ t: TimeInterval) -> String {
        let minutes = Int((t / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    func clock(_ d: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    func dateTime(_ d: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .weekday], from: d)
        let weekday = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"][((c.weekday ?? 1) - 1) % 7]
        return "\(weekday) " + String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0) + " \(clock(d))"
    }

    func ago(_ d: Date, now: Date) -> String {
        let m = Int(now.timeIntervalSince(d) / 60)
        if m < 1 { return "just now" }
        if m < 60 { return "\(m) min ago" }
        if m < 48 * 60 { return "\(m / 60) h ago" }
        return "\(m / 1440) days ago"
    }
}
