import Foundation

/// The figures that open into a detail view: a bigger chart, a few stats and a
/// short written read of what the numbers are doing.
nonisolated enum Vital: String, CaseIterable, Identifiable, Sendable {
    case restingHR, hrv, temperature, spo2, respiratoryRate, totalSleep, steps

    var id: String { rawValue }

    var title: String {
        switch self {
        case .restingHR: "Resting heart rate"
        case .hrv: "Heart rate variability"
        case .temperature: "Temperature"
        case .spo2: "Blood oxygen"
        case .respiratoryRate: "Breathing rate"
        case .totalSleep: "Total sleep"
        case .steps: "Steps"
        }
    }

    /// The unit as shown after a figure.
    var unit: String {
        switch self {
        case .restingHR: "bpm"
        case .hrv: "ms"
        case .temperature: Preferences.temperature.symbol
        case .spo2: "%"
        case .respiratoryRate: "/min"
        case .totalSleep: "h"
        case .steps: ""
        }
    }

    var digits: Int {
        switch self {
        case .temperature, .respiratoryRate, .totalSleep: 1
        default: 0
        }
    }

    /// Which way is good; nil where neither is (temperature, breathing).
    var higherIsBetter: Bool? {
        switch self {
        case .restingHR: false
        case .hrv, .spo2, .totalSleep, .steps: true
        case .temperature, .respiratoryRate: nil
        }
    }

    var isBars: Bool { self == .steps }

    /// Markup icon for the written read.
    var icon: String {
        switch self {
        case .restingHR: "heart"
        case .hrv: "hrv"
        case .temperature: "temp"
        case .spo2: "oxygen"
        case .respiratoryRate: "oxygen"
        case .totalSleep: "sleep"
        case .steps: "steps"
        }
    }

    /// Each day's value, in display units.
    func value(_ day: DayRecord) -> Double? {
        switch self {
        case .restingHR: day.restingHR
        case .hrv: day.hrv
        case .temperature: day.temperatureDelta.map { Preferences.temperature.delta(fromCelsius: $0) }
        case .spo2: day.spo2
        case .respiratoryRate: day.respiratoryRate
        case .totalSleep: day.sleepHours
        case .steps: day.steps
        }
    }

    /// The wearer's usual value, where Nora keeps one.
    func usual(_ b: Baselines) -> Double? {
        switch self {
        case .restingHR: b.restingHR
        case .hrv: b.hrv
        case .temperature: 0
        case .respiratoryRate: b.respiratoryRate
        case .totalSleep: b.sleepHours
        case .steps: Double(Preferences.stepGoal)
        case .spo2: nil
        }
    }

    var usualName: String { self == .steps ? "Goal" : self == .temperature ? "Baseline" : "Usual" }

    func format(_ v: Double?) -> String {
        guard let v else { return "–" }
        switch self {
        case .temperature: return Format.signed(v, digits: 1)
        case .totalSleep: return Format.duration(v * 3600)
        case .steps: return Int(v.rounded()).formatted()
        default: return Format.number(v, digits: digits)
        }
    }

    /// With its unit, for sentences: "52 bpm", "7h 12m", "8,400 steps".
    func phrase(_ v: Double) -> String {
        switch self {
        case .totalSleep: format(v)
        case .steps: "\(format(v)) steps"
        case .spo2: "\(format(v))%"
        default: "\(format(v)) \(unit)"
        }
    }

    var about: String {
        switch self {
        case .restingHR:
            "Your lowest steady heart rate overnight. It drifts down as fitness builds, and rises with illness, alcohol, late meals or too little recovery."
        case .hrv:
            "The variation between heartbeats while you sleep. Higher usually means your body is recovered and ready; a dip is often the first sign of strain, stress or a cold."
        case .temperature:
            "How your skin temperature overnight compares with your usual. Small shifts are normal; a rise of half a degree or more can come before illness, and follows the menstrual cycle."
        case .spo2:
            "The average oxygen saturation of your blood overnight. Most people sit between 95 and 100%."
        case .respiratoryRate:
            "Breaths per minute while you sleep. It is very steady from night to night, so a change of one or two is worth noticing."
        case .totalSleep:
            "Time actually asleep, not just in bed. Most adults need seven to nine hours."
        case .steps:
            "Steps through the day, estimated from the ring's motion."
        }
    }

    /// A question for Ask Nora.
    var question: String {
        switch self {
        case .restingHR: "What's been happening with my resting heart rate?"
        case .hrv: "What's been affecting my HRV lately?"
        case .temperature: "Is anything unusual about my temperature?"
        case .spo2: "Is my blood oxygen normal?"
        case .respiratoryRate: "Is my breathing rate normal while I sleep?"
        case .totalSleep: "How can I get more sleep?"
        case .steps: "Am I moving enough?"
        }
    }

    // MARK: Reading the numbers

    struct Stats: Equatable, Sendable {
        let average: Double
        let low: Double
        let high: Double
        let count: Int
    }

    func stats(_ days: [DayRecord]) -> Stats? {
        let vs = days.compactMap(value)
        guard let lo = vs.min(), let hi = vs.max() else { return nil }
        return Stats(average: vs.reduce(0, +) / Double(vs.count), low: lo, high: hi, count: vs.count)
    }

    /// Two or three sentences in summary markup: today against the usual, the
    /// direction of the last week, and the range over the period shown.
    func insight(days: [DayRecord], baselines: Baselines, personal: Bool) -> String {
        let readings = days.compactMap { d in value(d).map { (d, $0) } }
        guard let (_, latest) = readings.last else {
            return "No readings yet. Wear the ring overnight and they will appear here."
        }
        var parts: [String] = []
        let icon = "{\(self.icon)} "

        // Today against the usual.
        if let usual = usual(baselines), personal || self == .steps {
            let diff = latest - usual
            let threshold = comparableThreshold(usual)
            if abs(diff) < threshold {
                parts.append("\(icon)**\(phrase(latest))**, right in line with your \(self == .steps ? "goal" : "usual").")
            } else {
                let amount = self == .temperature ? "\(Format.number(abs(diff), digits: 1)) \(unit)"
                    : self == .totalSleep ? Format.duration(abs(diff) * 3600)
                    : self == .steps ? "\(format(abs(diff))) steps"
                    : "\(format(abs(diff))) \(unit)"
                let dir = diff > 0 ? "above" : "below"
                parts.append("\(icon)**\(phrase(latest))**, **\(amount) \(dir)** your \(self == .steps ? "goal" : "usual").")
            }
        } else {
            parts.append("\(icon)**\(phrase(latest))** most recently.")
        }

        // The last week's direction.
        if readings.count >= 6 {
            let recent = readings.suffix(7).map(\.1)
            let half = recent.count / 2
            let first = recent.prefix(half).reduce(0, +) / Double(half)
            let second = recent.suffix(recent.count - half).reduce(0, +) / Double(recent.count - half)
            let change = second - first
            if abs(change) >= comparableThreshold(abs(first)) {
                let rising = change > 0
                var s = "Over the past week it has been **trending \(rising ? "up" : "down")**"
                if let good = higherIsBetter {
                    s += rising == good ? ", a good sign." : ", worth keeping an eye on."
                } else {
                    s += "."
                }
                parts.append(s)
            } else {
                parts.append("It has been **steady** this past week.")
            }
        }

        // The range.
        if readings.count >= 5, let st = stats(days) {
            parts.append("Over \(days.count) days it ranged from **\(format(st.low))** to **\(format(st.high))**.")
        } else if !personal, self != .steps {
            parts.append("A few more nights and Nora will know what's usual for you.")
        }
        return parts.joined(separator: " ")
    }

    /// The size of change worth mentioning.
    private func comparableThreshold(_ usual: Double) -> Double {
        switch self {
        case .restingHR: 2
        case .hrv: max(3, usual * 0.08)
        case .temperature: Preferences.temperature.delta(fromCelsius: 0.2)
        case .spo2: 1
        case .respiratoryRate: 0.8
        case .totalSleep: 0.4
        case .steps: max(500, usual * 0.1)
        }
    }
}
