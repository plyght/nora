import Foundation

/// Turns the Rust core's JSON (`summary_json` + `hourly_hr_json`) into Nora's model.
///
/// Deliberately tolerant: every field is optional, unknown keys are ignored, and a
/// missing section yields an empty part of the snapshot rather than an error — the
/// core grows fields over time and a partially synced ring is the normal case.
nonisolated enum SummaryAdapter {
    typealias JSON = [String: Any]

    static func snapshot(
        summary: Data, hourlyHR: Data?, liveHeartRate: [TimedValue] = [], device fallback: DeviceStatus
    ) throws -> HealthSnapshot {
        guard let root = try JSONSerialization.jsonObject(with: summary) as? JSON else {
            throw AdapterError.malformed
        }
        if let message = root["error"] as? String { throw AdapterError.core(message) }

        let nights = (root["nights"] as? [JSON] ?? []).compactMap(night)
        let dailies = root["activity_daily"] as? JSON ?? [:]
        let profiles = root["activity_profile"] as? JSON ?? [:]
        let hourly = hourlyHR.flatMap { try? JSONSerialization.jsonObject(with: $0) as? JSON }
        let hrBins = (hourly?["hours"] as? [JSON] ?? hourly?["bins"] as? [JSON] ?? []).compactMap { bin -> (String, TimedValue)? in
            guard let unix = num(bin["unix"]), let ymd = bin["ymd"] as? String,
                  let v = num(bin["median"]) ?? num(bin["mean"]) else { return nil }
            return (ymd, TimedValue(date: Date(timeIntervalSince1970: unix), value: v))
        }

        let publishedScores = root["nora_scores"].flatMap { raw -> [String: [String: Score]]? in
            guard let scores = raw as? JSON,
                  let data = try? JSONSerialization.data(withJSONObject: scores) else { return nil }
            return try? JSONDecoder().decode([String: [String: Score]].self, from: data)
        } ?? [:]
        let fmt = DateFormatter.ymd
        let workouts = Dictionary(grouping: (root["activity"] as? [JSON] ?? []).enumerated().compactMap(workout)) {
            fmt.string(from: $0.start)
        }
        let ringHeartRate = Dictionary(grouping: hrBins, by: \.0).mapValues { $0.map(\.1) }
        let recordedHeartRate = Dictionary(grouping: liveHeartRate) { fmt.string(from: $0.date) }
        // One record per wake day that has anything at all.
        var ymds = Set(nights.map(\.id)).union(dailies.keys).union(ringHeartRate.keys).union(recordedHeartRate.keys)
        ymds.formUnion(workouts.keys)
        ymds.formUnion(publishedScores.keys)
        ymds = ymds.filter { !$0.isEmpty }
        var days: [DayRecord] = ymds.sorted().compactMap { ymd in
            guard let date = fmt.date(from: ymd) else { return nil }
            // Prefer the night that has stages; among equals, the longest.
            let n = nights.filter { $0.id == ymd }.max {
                ($0.segments.isEmpty ? 0 : 1, $0.timeInBed) < ($1.segments.isEmpty ? 0 : 1, $1.timeInBed)
            }
            let sessions = workouts[ymd] ?? []
            let daily = dailies[ymd] as? JSON ?? [:]
            let act = daily.isEmpty && sessions.isEmpty ? nil :
                activity(daily, profile: profiles[ymd] as? [Any], day: date, workouts: sessions)
            let synced = ringHeartRate[ymd] ?? []
            let syncedDates = Set(synced.map(\.date))
            let recorded = (recordedHeartRate[ymd] ?? []).filter { !syncedDates.contains($0.date) }
            let hr = (synced + recorded).sorted { $0.date < $1.date }
            return DayRecord(id: ymd, date: date, night: n, activity: act, heartRate: hr, stress: [])
        }

        var baselines = Baselines.population
        if let vitals = root["vitals"] as? JSON {
            if let b = num((vitals["rhr"] as? JSON)?["baseline"]) { baselines.restingHR = b }
            if let b = num((vitals["hrv"] as? JSON)?["baseline"]) { baselines.hrv = b }
        }
        let sleepHours = nights.suffix(14).compactMap(\.totalSleep).map { $0 / 3600 }.filter { $0 > 3 }
        if !sleepHours.isEmpty { baselines.sleepHours = sleepHours.reduce(0, +) / Double(sleepHours.count) }

        days = Scoring.apply(to: days, baselines: baselines).map { day in
            guard let scores = publishedScores[day.id] else { return day }
            var updated = day
            updated.readiness = scores["readiness"] ?? day.readiness
            if day.night?.hasCompleteStaging == true {
                updated.sleepScore = scores["sleep"] ?? day.sleepScore
            }
            updated.activityScore = scores["activity"] ?? day.activityScore
            return updated
        }

        var device = fallback
        if let d = root["device"] as? JSON {
            device.serial = d["serial"] as? String ?? device.serial
            device.firmware = d["firmware"] as? String ?? device.firmware
            device.battery = num(d["battery_pct"]).map { Int($0) } ?? device.battery
            if let rows = d["battery_history"] as? [[Double]] {
                var readings: [Date: TimedValue] = [:]
                for row in rows where row.count == 2 && row[0].isFinite && row[0] > 0 && (0...100).contains(row[1]) {
                    let date = Date(timeIntervalSince1970: row[0])
                    readings[date] = TimedValue(date: date, value: row[1])
                }
                device.batteryHistory = readings.values.sorted { $0.date < $1.date }
            }
        }
        let sleepLiveEvidence = (root["sleep_live_evidence"] as? JSON)
            .flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .flatMap { try? JSONDecoder().decode(RingSleepEvidence.self, from: $0) }
        return HealthSnapshot(days: days, baselines: baselines, device: device, sleepLiveEvidence: sleepLiveEvidence)
    }

    // MARK: Pieces

    static func night(_ j: JSON) -> SleepNight? {
        guard let s = num(j["start_unix"]), let e = num(j["end_unix"]), e > s else { return nil }
        let start = Date(timeIntervalSince1970: s), end = Date(timeIntervalSince1970: e)
        let ymd = j["wake_ymd"] as? String ?? DateFormatter.ymd.string(from: end)

        // stages_full: one code per 30 s epoch; 0=unknown 1=deep 2=light 3=rem 4=wake.
        var segments: [StageSegment] = []
        if let codes = j["stages_full"] as? [Any] {
            let epoch = 30.0
            // Epochs count from the stager's own origin when it reports one.
            let origin = num(j["stages_t0_unix"]).map { Date(timeIntervalSince1970: $0) } ?? start
            var current: SleepStage?
            var runStart = origin
            for (i, raw) in codes.enumerated() {
                let stage = stage(code: Int(num(raw) ?? 0))
                let t = origin.addingTimeInterval(Double(i) * epoch)
                if stage != current {
                    if let c = current { segments.append(StageSegment(stage: c, start: runStart, end: t)) }
                    current = stage
                    runStart = t
                }
            }
            if let c = current {
                let t = min(end, origin.addingTimeInterval(Double(codes.count) * epoch))
                segments.append(StageSegment(stage: c, start: runStart, end: t))
            }
        }

        let series = j["series_t"] as? JSON
        let score = num((j["sleep_score"] as? JSON)?["score"])

        return SleepNight(
            id: ymd, start: start, end: end, segments: segments,
            heartRate: (series?["hr"] as? [Any]).map(timed) ?? [],
            hrv: (series?["hrv"] as? [Any]).map(timed) ?? [],
            restingHR: num(j["rhr"]), averageHRV: num(j["hrv_ms"]),
            temperatureDelta: num(j["temp_delta"]),
            respiratoryRate: num(j["breath_rate"]),
            temperatureBaselineNights: num(j["temp_baseline_nights"]).map { Int($0) },
            spo2: num(j["spo2_mean"]) ?? num(j["spo2_pct"]) ?? num(j["spo2"]),
            coreScore: score.map { Int($0) },
            stagingComplete: j["staging_complete"] as? Bool,
            heartRateSource: j["heart_rate_source"] as? String,
            stagingSource: j["staging_source"] as? String,
            asleepHint: num((j["metrics"] as? JSON)?["asleep_min"]).flatMap { $0 > 0 ? $0 * 60 : nil }
        )
    }

    static func activity(_ j: JSON, profile: [Any]?, day: Date, workouts: [Workout] = []) -> ActivityDay {
        let intensity = (profile ?? []).enumerated().compactMap { i, v -> TimedValue? in
            guard let met = num(v) else { return nil }
            return TimedValue(date: day.addingTimeInterval(Double(i) * 900), value: met + 1)
        }
        let steps = Int(num(j["steps"]) ?? 0)
        let active = num(j["active_kcal"]) ?? 0
        return ActivityDay(steps: steps, activeKcal: active, totalKcal: num(j["total_kcal"]) ?? active,
                           distanceMeters: num(j["distance_m"]) ?? 0, goalKcal: Preferences.activeCalorieGoal,
                           intensity: intensity, workouts: workouts)
    }

    private static func workout(index: Int, item: JSON) -> Workout? {
        guard let raw = item["start"] as? String,
              let minutes = num(item["duration_min"]), minutes.isFinite, minutes > 0,
              let start = DateFormatter.workoutStart.date(from: String(raw.prefix(16)).replacingOccurrences(of: "T", with: " ")) else { return nil }
        let kind = item["name"] as? String ?? item["label"] as? String ?? "Workout"
        return Workout(id: "\(raw)-\(index)", kind: kind, symbol: "figure.mixed.cardio",
                       start: start, end: start.addingTimeInterval(minutes * 60),
                       averageHR: num(item["avg_hr"]) ?? num(item["mean_hr"]), kcal: num(item["active_kcal"]))
    }

    private static func stage(code: Int) -> SleepStage? {
        switch code {
        case 1: .deep
        case 2: .light
        case 3: .rem
        case 4: .awake
        default: nil
        }
    }

    /// `[[unix, value], …]` → timed values (gaps arrive as null and are dropped).
    private static func timed(_ arr: [Any]) -> [TimedValue] {
        arr.compactMap { item in
            guard let pair = item as? [Any], pair.count >= 2,
                  let t = num(pair[0]), let v = num(pair[1]) else { return nil }
            return TimedValue(date: Date(timeIntervalSince1970: t), value: v)
        }
    }

    static func num(_ any: Any?) -> Double? {
        switch any {
        case let n as NSNumber: n.doubleValue
        case let d as Double: d
        case let i as Int: Double(i)
        case let s as String: Double(s)
        default: nil
        }
    }

    enum AdapterError: LocalizedError {
        case malformed
        case core(String)

        var errorDescription: String? {
            switch self {
            case .malformed: "The ring data could not be read."
            case .core(let m): m
            }
        }
    }
}

nonisolated extension DateFormatter {
    static let workoutStart: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static let ymd: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}
