import Foundation
import NoraCore
import Observation

/// What the live screen and the live accessory render. Fed by the ring (via
/// `RingConnection`) or by the demo simulator — both push beats through the
/// same Rust `LiveMetricsHandle`, so demo numbers behave exactly like real ones.
@Observable
final class LiveFeed {
    enum State: Equatable {
        case idle, connecting, waitingForSignal, streaming, noSignal
        case failed(String)

        var label: String {
            switch self {
            case .idle: "Live"
            case .connecting: "Connecting"
            case .waitingForSignal: "Finding your pulse"
            case .streaming: "Live"
            case .noSignal: "No signal — check the fit"
            case .failed(let m): m
            }
        }
    }

    private(set) var state: State = .idle
    private(set) var bpm: Double?
    private(set) var lastReadingAt: Date?
    /// Where `bpm` came from: the live stream, or one of the ring's own automatic
    /// readings while passive (show its age, e.g. "3 min ago").
    private(set) var readingSource: ReadingSource?
    enum ReadingSource: Equatable { case live, passive }
    private(set) var rmssd: Double?
    private(set) var stress: Double?
    /// Monotonic beat counter — views key pulses off it.
    private(set) var beatCount = 0
    private(set) var trace: [(Date, Double)] = []
    private(set) var stressTrace: [(Date, Double)] = []
    private(set) var startedAt: Date?
    private(set) var minBPM: Double?
    private(set) var maxBPM: Double?

    var isActive: Bool {
        switch state {
        case .connecting, .waitingForSignal, .streaming, .noSignal: true
        default: false
        }
    }

    /// Mirrors the feed to the Lock Screen / Dynamic Island when enabled.
    let liveActivity = LiveActivityController()
    var finish: RingFinish = .silver

    private var demoTask: Task<Void, Never>?
    private var stopper: (() -> Void)?
    private(set) var ringSessionID: UUID?

    // MARK: Inputs

    func begin(stop: @escaping () -> Void) {
        reset()
        stopper = stop
        startedAt = .now
        state = .connecting
    }

    /// Re-attach to a fresh live session without clearing the trace — the always-on
    /// connection pauses live every few minutes to sync, and the chart shouldn't reset.
    func attach(stop: @escaping () -> Void) -> UUID {
        demoTask?.cancel()
        stopper = stop
        if startedAt == nil { startedAt = .now }
        if state != .streaming { state = trace.isEmpty ? .connecting : .waitingForSignal }
        let id = UUID()
        ringSessionID = id
        return id
    }

    /// The live session paused (for a sync); keep the numbers on screen.
    func detach() {
        publishRelay(state: "idle")
        ringSessionID = nil
        liveActivity.update(bpm: bpm, stress: stress, hrv: rmssd, readingAt: lastReadingAt, streaming: false, finish: finish)
        stopper = nil
        if isActive { state = .idle }
    }

    func update(state new: State) {
        state = new
        if new == .noSignal {
            publishRelay(state: "noSignal")
            liveActivity.update(bpm: bpm, stress: stress, hrv: rmssd, readingAt: lastReadingAt, streaming: false, finish: finish)
        }
    }

    func ingestRingBeat(_ beat: LiveBeat, sessionID: UUID) {
        guard ringSessionID == sessionID else { return }
        LiveHeartRateStore.shared.record(
            LiveHeartRateReading(date: Date(timeIntervalSince1970: beat.unixMs / 1000),
                                 bpm: beat.smoothedBpm, hrv: beat.rmssdMs, stress: beat.stress)
        )
        ingest(beat)
        publishRelay(state: "streaming")
    }

    /// One of the ring's own automatic readings, received while passive. Updates the
    /// headline number (and the Live Activity / relay) without touching live state.
    func ingestPassiveReading(bpm value: Double, at date: Date) {
        guard value.isFinite, (25...230).contains(value), date > (lastReadingAt ?? .distantPast),
              date <= .now.addingTimeInterval(60) else { return }
        LiveHeartRateStore.shared.record(LiveHeartRateReading(date: date, bpm: value, hrv: nil, stress: nil))
        bpm = value
        lastReadingAt = date
        readingSource = .passive
        liveActivity.update(bpm: bpm, stress: stress, hrv: rmssd, readingAt: date, streaming: false, finish: finish)
        #if os(iOS)
        RelayPublisher.shared.offerLive(bpm: bpm, hrv: nil, stress: nil, at: date, state: "passive")
        #endif
    }

    private func publishRelay(state: String) {
        #if os(iOS)
        guard ringSessionID != nil else { return }
        RelayPublisher.shared.offerLive(bpm: bpm, hrv: rmssd, stress: stress, at: lastReadingAt, state: state)
        #endif
    }

    func restoreRecent(_ readings: [LiveHeartRateReading]) {
        let firstNew = trace.first?.0 ?? .distantFuture
        let older = readings.filter { $0.date < firstNew }
        trace = Array((older.map { ($0.date, $0.bpm) } + trace).suffix(900))
        stressTrace = Array((older.compactMap { r in r.stress.map { (r.date, $0) } } + stressTrace).suffix(900))
        minBPM = trace.map(\.1).min()
        maxBPM = trace.map(\.1).max()
        if let latest = older.last, lastReadingAt == nil {
            bpm = latest.bpm
            rmssd = latest.hrv
            stress = latest.stress
            lastReadingAt = latest.date
        }
    }

    func refreshSignalState() {
        if state == .streaming, let lastReadingAt, Date.now.timeIntervalSince(lastReadingAt) > 8 {
            state = .waitingForSignal
        }
    }

    func clearRingHistory() {
        reset()
        startedAt = nil
        LiveHeartRateStore.shared.clear()
    }

    private func ingest(_ beat: LiveBeat) {
        let t = Date(timeIntervalSince1970: beat.unixMs / 1000)
        lastReadingAt = t
        readingSource = .live
        bpm = beat.smoothedBpm
        rmssd = beat.rmssdMs
        stress = beat.stress
        beatCount += 1
        trace.append((t, beat.smoothedBpm))
        if let s = beat.stress { stressTrace.append((t, s)) }
        minBPM = min(minBPM ?? beat.smoothedBpm, beat.smoothedBpm)
        maxBPM = max(maxBPM ?? beat.smoothedBpm, beat.smoothedBpm)
        // Keep ~10 minutes; the trace view shows the last 90 s.
        if trace.count > 900 { trace.removeFirst(trace.count - 900) }
        if stressTrace.count > 900 { stressTrace.removeFirst(stressTrace.count - 900) }
        if state != .streaming { state = .streaming }
        liveActivity.update(bpm: bpm, stress: stress, hrv: rmssd, readingAt: lastReadingAt, streaming: true, finish: finish)
    }

    func stop() {
        ringSessionID = nil
        demoTask?.cancel()
        demoTask = nil
        state = .idle
        stopper?()
        stopper = nil
        liveActivity.end()
        if case .failed = state { return }
        state = .idle
    }

    private func reset() {
        ringSessionID = nil
        demoTask?.cancel()
        lastReadingAt = nil
        bpm = nil; rmssd = nil; stress = nil
        beatCount = 0; trace = []; stressTrace = []
        minBPM = nil; maxBPM = nil
    }

    // MARK: Demo

    /// A believable resting-to-light-activity heartbeat: slow drift, respiratory
    /// sinus arrhythmia (HR rises on inhale), small beat-to-beat noise.
    func startDemo(baseline: Baselines) {
        // Launch can ask twice (load + the Live screen); one stream is enough.
        guard demoTask == nil || state == .idle else { return }
        begin(stop: {})
        let metrics = LiveMetricsHandle(baseline: LiveBaseline(restingHr: baseline.restingHR, rmssdMs: baseline.hrv))
        demoTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            self?.update(state: .waitingForSignal)
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            var rng = SplitMix64(seed: UInt64(Date.now.timeIntervalSince1970))
            var phase = 0.0
            var drift = 0.0
            // Pre-roll ~40 beats so HRV and the trace are populated immediately.
            var t = Date.now.addingTimeInterval(-40)
            func nextIBI() -> UInt16 {
                phase += 0.9
                drift += rng.double(-0.6...0.6)
                drift = drift.clamped(to: -6...10)
                let hr = baseline.restingHR + 12 + drift + 4 * sin(phase / 4.2)
                // Beat-to-beat variability (vagal tone) — what RMSSD measures.
                let jitter = rng.double(-1...1) * baseline.hrv * 0.9
                return UInt16((60_000 / hr + jitter).clamped(to: 320...1900))
            }
            for _ in 0..<40 {
                let ibi = nextIBI()
                t = t.addingTimeInterval(Double(ibi) / 1000)
                if let beat = metrics.push(unixMs: t.timeIntervalSince1970 * 1000, ibiMs: ibi) { self?.ingest(beat) }
            }
            while !Task.isCancelled {
                let ibi = nextIBI()
                try? await Task.sleep(for: .milliseconds(Int(ibi)))
                guard !Task.isCancelled else { break }
                if let beat = metrics.push(unixMs: Date.now.timeIntervalSince1970 * 1000, ibiMs: ibi) {
                    self?.ingest(beat)
                }
            }
        }
    }
}
