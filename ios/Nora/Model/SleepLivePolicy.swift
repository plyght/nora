import Foundation

/// When live streaming can ease off because the wearer is most likely asleep.
/// Pure logic, so it is unit-tested on its own.
nonisolated enum SleepLivePolicy {
    static func shouldSlow(_ evidence: RingSleepEvidence, now: Date, hour: Int,
                           recentPulse: Date?, trace: [(Date, Double)]) -> Bool {
        guard isFresh(evidence, now: now), evidence.motion != .active else { return false }
        if evidence.ringState == .asleep { return true }
        guard hour >= 21 || hour < 11, evidence.motion == .quiet else { return false }
        if evidence.nocturnalTemperature { return true }
        guard let recentPulse, (0...90).contains(now.timeIntervalSince(recentPulse)) else { return false }
        return hasSustainedPulseDrop(trace, now: now)
    }

    static func canStayAsleep(_ evidence: RingSleepEvidence, now: Date) -> Bool {
        isFresh(evidence, now: now) && evidence.motion != .active
            && (evidence.ringState == .asleep || evidence.motion == .quiet)
    }

    private static func isFresh(_ evidence: RingSleepEvidence, now: Date) -> Bool {
        (-5...120).contains(now.timeIntervalSince1970 - evidence.evaluatedUnix)
    }

    private static func hasSustainedPulseDrop(_ trace: [(Date, Double)], now: Date) -> Bool {
        var minutes: [Int: (sum: Double, count: Int)] = [:]
        for (date, bpm) in trace {
            let age = now.timeIntervalSince(date)
            guard (0..<720).contains(age), bpm.isFinite, bpm > 0 else { continue }
            let minute = Int(age / 60)
            let prior = minutes[minute] ?? (0, 0)
            minutes[minute] = (prior.sum + bpm, prior.count + 1)
        }
        let current = (0..<6).compactMap { average(minutes[$0]) }.sorted()
        let earlier = (6..<12).compactMap { average(minutes[$0]) }.sorted()
        guard current.count >= 4, earlier.count >= 4, let low = current.first, let high = current.last else {
            return false
        }
        return earlier[earlier.count / 2] - current[current.count / 2] >= 6 && high - low <= 8
    }

    private static func average(_ minute: (sum: Double, count: Int)?) -> Double? {
        guard let minute, minute.count >= 10 else { return nil }
        return minute.sum / Double(minute.count)
    }
}
