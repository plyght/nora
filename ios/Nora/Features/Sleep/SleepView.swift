import Charts
import SwiftUI

struct SleepView: View {
    @Binding var showRing: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.entranceScope) private var entranceScope
    /// The night replays once, the first time the stages chart is seen.
    @State private var replay: Double = 0
    @State private var replayedFor: String?

    var body: some View {
        @Bindable var model = model
        let day = model.selectedDay

        ZStack(alignment: .top) {
            Atmosphere(mood: Palette.sleep, intensity: 0.6)
            ScrollView {
                VStack(spacing: 24) {
                    ScreenHeader(title: "Sleep", date: day?.date ?? .now, showRing: $showRing)
                    if let snapshot = model.snapshot, let day {
                        DayStrip(days: snapshot.days, selectedID: $model.selectedDayID)
                            .padding(.horizontal, 16)
                        if let night = day.night {
                            hero(night, score: day.availableSleepScore).staggered(0)
                            sections(night, score: day.availableSleepScore, snapshot: snapshot)
                        } else {
                            EmptyState()
                        }
                    }
                }
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
            .refreshable { await model.refresh() }
        }
    }

    private func hero(_ night: SleepNight, score: Score) -> some View {
        VStack(spacing: 18) {
            SegmentedGauge(segments: score.contributors, weights: [0.35, 0.15, 0.15, 0.15, 0.10, 0.10],
                           tint: Palette.sleep) {
                VStack(spacing: 2) {
                    Text(Format.duration(night.totalSleep))
                        .font(NoraFont.hero(46))
                        .heroTracking(46)
                        .foregroundStyle(Palette.textPrimary)
                    Text(night.isEstimated ? "Asleep · estimated" : "Asleep").sectionLabel()
                }
            }
            .frame(width: 228, height: 228)

            SegmentHint(segments: score.contributors)

            HStack(spacing: 28) {
                stat("Score", score.value.map(String.init) ?? "–")
                stat("In bed", Format.duration(night.timeInBed))
                stat("Efficiency", night.efficiency?.formatted(.percent.precision(.fractionLength(0))) ?? "–")
            }
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.system(size: 20, weight: .semibold).monospacedDigit()).foregroundStyle(Palette.textPrimary)
            Text(title).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
        }
    }

    @ViewBuilder
    private func sections(_ night: SleepNight, score: Score, snapshot: HealthSnapshot) -> some View {
        VStack(spacing: 14) {
            SectionHeader(title: "Stages",
                          detail: "\(night.start.formatted(.dateTime.hour().minute())) – \(night.end.formatted(.dateTime.hour().minute()))")
            Card {
                VStack(alignment: .leading, spacing: 20) {
                    if night.segments.isEmpty {
                        Text("No sleep stages for this night.")
                            .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                    } else {
                        Hypnogram(night: night, reveal: reduceMotion ? 1 : replay)
                            .frame(height: 132)
                            .onScrollVisibilityChange(threshold: 0.6) { visible in
                                guard visible, replayedFor != night.id else { return }
                                replayedFor = night.id
                                if Entrance.isSettled(entranceScope) { replay = 1; return }
                                replay = 0
                                withAnimation(.timingCurve(0.45, 0, 0.25, 1, duration: 3.2)) { replay = 1 }
                            }
                            .task(id: night.id) {
                                // Safety net if visibility isn't reported.
                                try? await Task.sleep(for: .seconds(4))
                                if replay < 1 { replay = 1 }
                            }
                        if night.hasCompleteStaging {
                            StageBreakdown(night: night)
                        }
                        if night.isEstimated {
                            Text("Estimated from heart rate and motion")
                                .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .staggered(1)

        VStack(spacing: 14) {
            SectionHeader(title: "Overnight")
            Card {
                VStack(alignment: .leading, spacing: 22) {
                    NightSignal(title: night.heartRateIsInBedPulse ? "Heart rate in bed" : "Heart rate",
                                unit: "bpm", values: night.heartRate, tint: Palette.heart,
                                highlight: night.lowestHR.map { "Lowest \(Int($0)) bpm" })
                    Divider().overlay(Palette.hairline)
                    NightSignal(title: "HRV", unit: "ms", values: night.hrv, tint: Palette.readiness,
                                highlight: night.averageHRV.map { "Average \(Int($0)) ms" })
                }
            }
        }
        .padding(.horizontal, 16)
        .staggered(2)

        VStack(spacing: 14) {
            SectionHeader(title: "Details")
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    MetricTile(metric: .sleep, label: "Latency", value: Format.number(night.latency.map { ($0 / 60).rounded(.down) }), unit: "min",
                               footnote: "Time to fall asleep")
                    MetricTile(metric: .oxygen, label: "Breathing", value: Format.number(night.respiratoryRate, digits: 1),
                               unit: "/min", series: snapshot.trend(\.respiratoryRate))
                }
                GridRow {
                    MetricTile(metric: .heart, label: night.heartRateIsInBedPulse ? "Lowest HR in bed" : "Lowest HR",
                               value: Format.number(night.lowestHR), unit: "bpm",
                               series: night.heartRateIsInBedPulse ? [] : snapshot.trend(\.restingHR))
                    MetricTile(metric: .temperature, label: "Temperature", value: Format.signed(night.temperatureDelta),
                               unit: "°C", series: snapshot.trend(\.temperatureDelta))
                }
            }
        }
        .padding(.horizontal, 16)
        .staggered(3)

        if !score.contributors.isEmpty {
            VStack(spacing: 14) {
                SectionHeader(title: "Sleep contributors")
                Card {
                    VStack(spacing: 18) {
                        ForEach(score.contributors) { c in
                            ContributorRow(title: c.title, value: c.value, fraction: c.fraction, tint: Palette.sleep)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .staggered(4)
        }
    }
}

/// One overnight signal: label, highlight, compact line chart.
struct NightSignal: View {
    let title: String
    let unit: String
    let values: [TimedValue]
    let tint: Color
    var highlight: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).sectionLabel()
                Spacer()
                if let highlight {
                    Text(highlight).font(NoraFont.caption.monospacedDigit()).foregroundStyle(Palette.textSecondary)
                }
            }
            if values.count > 1 {
                Chart(values) { v in
                    LineMark(x: .value("t", v.date), y: .value(unit, v.value))
                        .foregroundStyle(tint)
                        .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round))
                        .interpolationMethod(.monotone)
                }
                .chartYScale(domain: lo...hi)
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                        AxisGridLine().foregroundStyle(Palette.hairline)
                        AxisValueLabel().foregroundStyle(Palette.textSecondary)
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                        AxisValueLabel(format: .dateTime.hour()).foregroundStyle(Palette.textSecondary)
                    }
                }
                .frame(height: 96)
            } else {
                Text("No readings").font(NoraFont.caption).foregroundStyle(Palette.textTertiary)
            }
        }
    }

    private var lo: Double { (values.map(\.value).min() ?? 0) - 4 }
    private var hi: Double { (values.map(\.value).max() ?? 1) + 4 }
}
