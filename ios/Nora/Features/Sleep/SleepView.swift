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
        let day = model.selectedDay

        ZStack(alignment: .top) {
            Atmosphere(mood: Palette.sleep, intensity: 0.6)
            ScrollView {
                VStack(spacing: 24) {
                    ScreenHeader(title: "Sleep", date: day?.date ?? .now, showRing: $showRing)
                    if let snapshot = model.snapshot, let day {
                        if let night = day.night {
                            IntelligentSummary(day: day, snapshot: snapshot, topic: .sleep) {
                                SleepSentence(night: night, day: day)
                            }
                            .padding(.horizontal, Layout.textInset)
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
            .askNora(about: .sleep, day: day)
            .vitalDetails()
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
        VStack(spacing: Layout.headerGap) {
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
        .padding(.horizontal, Layout.gutter)
        .staggered(1)

        VStack(spacing: Layout.headerGap) {
            SectionHeader(title: "Overnight")
            Card {
                VStack(alignment: .leading, spacing: Layout.rowSpacing) {
                    NightSignal(title: night.heartRateIsInBedPulse ? "Heart rate in bed" : "Heart rate",
                                unit: "bpm", values: night.heartRate, tint: Palette.heart,
                                highlight: night.lowestHR.map { "Lowest \(Int($0)) bpm" })
                    Divider().overlay(Palette.hairline)
                    NightSignal(title: "HRV", unit: "ms", values: night.hrv, tint: Palette.readiness,
                                highlight: night.averageHRV.map { "Average \(Int($0)) ms" })
                }
            }
        }
        .padding(.horizontal, Layout.gutter)
        .staggered(2)

        VStack(spacing: Layout.headerGap) {
            SectionHeader(title: "Details")
            Grid(horizontalSpacing: Layout.tileSpacing, verticalSpacing: Layout.tileSpacing) {
                GridRow {
                    MetricTile(metric: .sleep, label: "Latency", value: Format.number(night.latency.map { ($0 / 60).rounded(.down) }), unit: "min",
                               footnote: "Time to fall asleep")
                    MetricTile(metric: .oxygen, label: "Breathing", value: Format.number(night.respiratoryRate, digits: 1),
                               unit: "/min", series: snapshot.trend(\.respiratoryRate),
                               vital: .respiratoryRate, day: model.selectedDay)
                }
                GridRow {
                    MetricTile(metric: .heart, label: night.heartRateIsInBedPulse ? "Lowest HR in bed" : "Lowest HR",
                               value: Format.number(night.lowestHR), unit: "bpm",
                               series: night.heartRateIsInBedPulse ? [] : snapshot.trend(\.restingHR))
                    MetricTile(metric: .temperature, label: "Temperature", value: Format.temperatureDelta(night.temperatureDelta),
                               unit: Preferences.temperature.symbol, series: snapshot.trend(\.temperatureDelta),
                               vital: .temperature, day: model.selectedDay)
                }
            }
        }
        .padding(.horizontal, Layout.gutter)
        .staggered(3)

        if !score.contributors.isEmpty {
            VStack(spacing: Layout.headerGap) {
                SectionHeader(title: "Sleep contributors")
                Card {
                    VStack(spacing: Layout.rowSpacing) {
                        ForEach(score.contributors) { c in
                            ContributorRow(title: c.title, value: c.value, fraction: c.fraction, tint: Palette.sleep)
                        }
                    }
                }
            }
            .padding(.horizontal, Layout.gutter)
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
    @State private var selection: Date?

    private var scrubbed: TimedValue? { values.nearest(to: selection, within: 1800) }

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
                        .lineStyle(ChartStyle.line)
                        .interpolationMethod(.monotone)
                    if let s = scrubbed {
                        ScrubMarks(reading: s, tint: tint) {
                            ScrubCallout(value: "\(Int(s.value.rounded()))", unit: unit,
                                         caption: s.date.formatted(.dateTime.hour().minute()))
                        }
                    }
                }
                .chartXSelection(value: $selection)
                .scrubFeedback(scrubbed?.date)
                .chartYScale(domain: domain)
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                        AxisGridLine().foregroundStyle(ChartStyle.gridLine)
                        AxisValueLabel().foregroundStyle(ChartStyle.axisLabel)
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                        AxisValueLabel(format: .dateTime.hour()).foregroundStyle(Palette.textSecondary)
                    }
                }
                .frame(height: Self.chartHeight)
            } else {
                // Same height as the chart, so the card doesn't jump when data arrives.
                Text("No readings").font(NoraFont.caption).foregroundStyle(Palette.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: Self.chartHeight, alignment: .center)
            }
        }
    }

    static let chartHeight: CGFloat = 96

    /// Padded to whole tens and never below zero, so the axis reads 50 / 60 / 70
    /// rather than odd values like 47 or -1.
    private var domain: ClosedRange<Double> {
        ChartStyle.niceDomain(values.map(\.value), step: 10, bounds: 0...300)
    }
}
