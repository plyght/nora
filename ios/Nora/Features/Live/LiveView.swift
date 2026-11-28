import Charts
import SwiftUI

/// Full-screen live tracking. The ring gauge fills with heart-rate zone and pulses
/// on every beat; below it, the last 90 seconds scroll by, then HRV and stress.
struct LiveView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ringFinish) private var finish

    var body: some View {
        let live = model.live
        ZStack(alignment: .top) {
            Atmosphere(mood: Palette.heart, intensity: model.isShowingLiveHeartRate ? 0.75 : 0.4, height: 0.75)

            ScrollView {
                VStack(spacing: 28) {
                    header
                    gauge(live)
                    trace(live)
                    stats(live)
                    stressCard(live)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 96)
            }
            .scrollIndicators(.hidden)
        }
        .safeAreaInset(edge: .bottom) { controls(live) }
        .onAppear { model.ensureLive() }
        .sensoryFeedback(.impact(weight: .light), trigger: zone(live.bpm))
    }

    /// Live is paused because you're likely asleep; it checks in every few minutes.
    private var isResting: Bool { model.mode == .ring && model.connection.sleepThrottled }

    // MARK: Sections

    private var header: some View {
        HStack {
            HStack(spacing: 8) {
                if isResting {
                    Image(systemName: "moon.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.sleep)
                } else {
                    Circle()
                        .fill(model.isShowingLiveHeartRate ? Palette.heart : Palette.textTertiary)
                        .frame(width: 8, height: 8)
                }
                Text(isResting ? "Resting while you sleep" : model.liveStatusLabel)
                    .font(NoraFont.callout.weight(.medium))
                    .foregroundStyle(Palette.textPrimary)
                    .contentTransition(.opacity)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxHeight: .infinity)
            .glassEffect(.regular, in: .capsule)
            Spacer()
            GlassIconButton(systemName: "xmark", label: "Close") { dismiss() }
        }
        // The pill stretches to the close button's height so their centres and
        // edges line up exactly.
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 8)
    }

    private func gauge(_ live: LiveFeed) -> some View {
        let bpm = live.bpm
        let reading = bpm.map { Int($0.rounded()) }
        let resting = model.snapshot?.baselines.restingHR ?? 60
        // Fill tracks effort: resting → 0.15, ~180 → full.
        let progress = bpm.map { 0.15 + 0.85 * (($0 - resting) / (180 - resting)).clamped(to: 0...1) } ?? 0
        return RingGauge(progress: progress, tint: Palette.heart, lineWidth: 20, beat: live.beatCount, showsKnob: false) {
            VStack(spacing: 0) {
                Text(reading.map(String.init) ?? "––")
                    .font(NoraFont.hero(88))
                    .heroTracking(88)
                    .foregroundStyle(Palette.textPrimary)
                    .liveMetricAnimation(reading)
                Text("BPM").sectionLabel()
                // One caption at most: the zone while live, the reading's age otherwise.
                Group {
                    if model.isShowingLiveHeartRate {
                        Text(zoneName(bpm, resting: resting))
                    } else if let date = live.lastReadingAt {
                        LiveReadingAge(date: date, isLive: false)
                    }
                }
                .font(NoraFont.caption)
                .foregroundStyle(Palette.textSecondary)
                .padding(.top, 6)
            }
        }
        .frame(width: 260, height: 260)
        .padding(.top, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gaugeAccessibilityLabel(live))
    }

    private func gaugeAccessibilityLabel(_ live: LiveFeed) -> Text {
        guard let bpm = live.bpm else { return Text("Waiting for heart rate") }
        if !model.isShowingLiveHeartRate, let date = live.lastReadingAt {
            return Text("Last heart rate \(Int(bpm.rounded())) beats per minute at \(date, format: .dateTime.hour().minute())")
        }
        return Text("Heart rate \(Int(bpm.rounded())) beats per minute")
    }

    private func trace(_ live: LiveFeed) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Last 90 seconds").sectionLabel()
                    Spacer()
                    if let lo = live.minBPM, let hi = live.maxBPM {
                        Text("\(Int(lo))–\(Int(hi)) bpm")
                            .font(NoraFont.caption.monospacedDigit())
                            .foregroundStyle(Palette.textSecondary)
                    }
                }
                LiveTrace(samples: live.trace, color: Palette.heart)
                    .frame(height: 120)
            }
        }
    }

    private func stats(_ live: LiveFeed) -> some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                liveTile("HRV", value: live.rmssd.map { "\(Int($0.rounded()))" } ?? "–", unit: "ms",
                         note: hrvNote(live.rmssd), tint: Palette.readiness, symbol: "waveform.path",
                         animatesValue: true)
                liveTile("Session", value: duration(live.startedAt), unit: nil,
                         note: "\(live.beatCount) beats", tint: Palette.textSecondary, symbol: "timer")
            }
        }
    }

    private func liveTile(_ title: String, value: String, unit: String?, note: String,
                          tint: Color, symbol: String, animatesValue: Bool = false) -> some View {
        Card(padding: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint)
                    Text(title).sectionLabel()
                }
                Figure(value: value, unit: unit, size: 30, animatesValue: animatesValue)
                Text(note).font(NoraFont.caption).foregroundStyle(Palette.textTertiary)
            }
        }
    }

    private func stressCard(_ live: LiveFeed) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Stress").sectionLabel()
                    Spacer()
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let stress = live.stress {
                            let reading = Int(stress.rounded())
                            Text("\(reading)")
                                .font(NoraFont.callout.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Palette.textPrimary)
                                .liveMetricAnimation(reading)
                        }
                        Text(stressLabel(live.stress))
                            .font(NoraFont.callout)
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                StressBar(value: live.stress)
                if live.stressTrace.count > 2 {
                    Chart(live.stressTrace.suffix(120).map { TimedValue(date: $0.0, value: $0.1) }) { s in
                        LineMark(x: .value("t", s.date), y: .value("stress", s.value))
                            .foregroundStyle(Palette.stress)
                            .interpolationMethod(.monotone)
                    }
                    .chartYScale(domain: 0...100)
                    .chartXAxis(.hidden)
                    .chartYAxis(.hidden)
                    .frame(height: 64)
                }
                Text("Relative to your resting heart rate and usual HRV. Breathe slowly for a minute and watch it fall.")
                    .font(NoraFont.caption)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
    }

    private func controls(_ live: LiveFeed) -> some View {
        Button {
            model.toggleLive()
        } label: {
            Label(live.isActive ? "Pause live" : "Resume live",
                  systemImage: live.isActive ? "pause.fill" : "play.fill")
                .font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 8)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .padding(.bottom, 8)
    }

    // MARK: Helpers

    private func zone(_ bpm: Double?) -> Int {
        guard let bpm else { return -1 }
        let resting = model.snapshot?.baselines.restingHR ?? 60
        return Int(((bpm - resting) / 25).rounded(.down))
    }

    private func zoneName(_ bpm: Double?, resting: Double) -> String {
        guard let bpm else { return " " }
        switch bpm - resting {
        case ..<12: return "Resting"
        case ..<35: return "Light"
        case ..<60: return "Moderate"
        case ..<85: return "Hard"
        default: return "Peak"
        }
    }

    private func hrvNote(_ rmssd: Double?) -> String {
        guard let rmssd, let base = model.snapshot?.baselines.hrv else { return "Collecting beats…" }
        let pct = (rmssd / base - 1) * 100
        return pct >= 0 ? "\(Int(pct))% above usual" : "\(Int(-pct))% below usual"
    }

    private func stressLabel(_ s: Double?) -> String {
        guard let s else { return "Measuring" }
        switch s {
        case ..<25: return "Restored"
        case ..<50: return "Relaxed"
        case ..<75: return "Engaged"
        default: return "Stressed"
        }
    }

    private func duration(_ start: Date?) -> String {
        guard let start else { return "0:00" }
        let s = Int(Date.now.timeIntervalSince(start))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Four-zone stress bar with a marker.
struct StressBar: View {
    let value: Double?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                HStack(spacing: 3) {
                    ForEach(0..<4) { i in
                        Capsule().fill(Palette.stress.opacity(0.15 + Double(i) * 0.15))
                    }
                }
                if let value {
                    Circle()
                        .fill(Palette.textPrimary)
                        .frame(width: 12, height: 12)
                        .shadow(color: .black.opacity(0.3), radius: 3)
                        .offset(x: (geo.size.width - 12) * value / 100)
                        .animation(Motion.standard, value: value)
                }
            }
        }
        .frame(height: 12)
    }
}
