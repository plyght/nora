import Charts
import SwiftUI

struct TrendsView: View {
    @Binding var showRing: Bool
    @Environment(AppModel.self) private var model
    @State private var range = 14

    static let ranges = [14, 30, 90]
    static func rangeName(_ days: Int) -> String {
        switch days {
        case 14: "Last 2 weeks"
        case 30: "Last month"
        default: "Last 3 months"
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Atmosphere(mood: Palette.temperature, intensity: 0.4, height: 0.5)
            ScrollView {
                VStack(spacing: 20) {
                    ScreenHeader(title: "Trends", date: nil, showRing: $showRing,
                                 subtitle: Self.rangeName(range), range: $range)

                    if let snapshot = model.snapshot {
                        let days = Array(snapshot.days.suffix(range))
                        // Baselines are only drawn once they are the wearer's own (4+ nights).
                        let b: Baselines? = snapshot.hasPersonalBaseline ? snapshot.baselines : nil
                        TrendCard(metric: .readiness, title: "Readiness", unit: nil, days: days,
                                  value: \.readinessValue, baseline: nil).staggered(0)
                        TrendCard(metric: .readiness, title: "HRV", unit: "ms", days: days,
                                  value: \.hrv, baseline: b?.hrv).staggered(1)
                        TrendCard(metric: .heart, title: "Resting heart rate", unit: "bpm", days: days,
                                  value: \.restingHR, baseline: b?.restingHR, higherIsBetter: false).staggered(2)
                        TrendCard(metric: .sleep, title: "Total sleep", unit: "h", days: days,
                                  value: \.sleepHours, baseline: b?.sleepHours, digits: 1).staggered(3)
                        TrendCard(metric: .temperature, title: "Temperature", unit: Preferences.temperature.symbol, days: days,
                                  value: \.temperatureDelta, baseline: 0, digits: 1, signed: true,
                                  scale: Preferences.temperature.delta(fromCelsius: 1)).staggered(4)
                        TrendCard(metric: .stress, title: "Daytime stress", unit: nil, days: days,
                                  value: \.averageStress, baseline: nil, higherIsBetter: false).staggered(5)
                        TrendCard(metric: .activity, title: "Steps", unit: nil, days: days,
                                  value: \.steps, baseline: Double(Preferences.stepGoal), baselineName: "Goal", bars: true,
                                  footnote: "Estimated from ring motion").staggered(6)
                    }
                }
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
            .askNora(about: .general)
        }
        .animation(Motion.standard, value: range)
    }
}

struct TrendCard: View {
    let metric: Metric
    let title: String
    let unit: String?
    let days: [DayRecord]
    let value: KeyPath<DayRecord, Double?>
    let baseline: Double?
    var baselineName = "Baseline"
    var higherIsBetter = true
    var digits = 0
    var signed = false
    var bars = false
    /// Display conversion (°C to °F differences).
    var scale: Double = 1
    var footnote: String?

    @State private var selected: Date?

    private var points: [TimedValue] {
        days.compactMap { d in d[keyPath: value].map { TimedValue(date: d.date, value: $0 * scale) } }
    }

    /// The reading under the finger, snapped to its day.
    private var scrubbed: TimedValue? {
        selected.flatMap { s in points.first { Calendar.current.isDate($0.date, inSameDayAs: s) } }
    }

    private func fmt(_ v: Double?) -> String { signed ? Format.signed(v, digits: digits) : Format.number(v, digits: digits) }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    HStack(spacing: 6) {
                        Image(systemName: metric.symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(metric.tint)
                        Text(title).sectionLabel()
                    }
                    Spacer()
                    if let baseline {
                        Text("\(baselineName) \(fmt(baseline))\(unit.map { " \($0)" } ?? "")")
                            .font(NoraFont.caption.weight(.medium).monospacedDigit()).foregroundStyle(Palette.textSecondary)
                    }
                }
                let shown = scrubbed ?? points.last
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Figure(value: fmt(shown?.value), unit: unit, size: 30, animatesValue: true)
                    if let shown {
                        Text(shown.date, format: .dateTime.weekday(.abbreviated).day())
                            .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                    }
                    Spacer()
                    if let baseline, let v = (scrubbed ?? points.last)?.value, baseline != 0 {
                        if baselineName == "Goal" {
                            Text("\(Int((v / baseline * 100).rounded()))% of goal")
                                .font(NoraFont.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(Palette.textSecondary)
                        } else {
                            DeltaLabel(percent: (v / baseline - 1) * 100, higherIsBetter: higherIsBetter)
                        }
                    }
                }
                chart.frame(height: 120)
                    .overlay {
                        // Same footprint as the filled chart, so nothing jumps when data arrives.
                        if points.isEmpty {
                            Text("No data yet").font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                        }
                    }
                if let footnote {
                    Text(footnote).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
            }
        }
        .padding(.horizontal, Layout.gutter)
    }

    /// Whole days, at least a week, ending with the latest: a mark by `.day` fills
    /// (or centres in) its day, so the range has to include all of the last one,
    /// or the newest bar spills over the axis labels.
    private var xDomain: ClosedRange<Date> {
        let calendar = Calendar.current
        let lastDay = calendar.startOfDay(for: days.last?.date ?? .now)
        let span = max(days.count, 7)
        let start = calendar.date(byAdding: .day, value: -(span - 1), to: lastDay) ?? lastDay
        let end = calendar.date(byAdding: .day, value: 1, to: lastDay) ?? lastDay
        return start...end
    }

    private var chart: some View {
        Chart {
            if let baseline {
                RuleMark(y: .value("baseline", baseline))
                    .foregroundStyle(ChartStyle.reference)
                    .lineStyle(ChartStyle.referenceLine)
            }
            ForEach(points) { p in
                if bars {
                    BarMark(x: .value("day", p.date, unit: .day), y: .value(title, p.value))
                        .foregroundStyle(metric.tint.opacity(scrubbed == nil || scrubbed?.date == p.date ? 0.8 : 0.3))
                        .clipShape(.rect(cornerRadius: 3))
                } else {
                    LineMark(x: .value("day", p.date, unit: .day), y: .value(title, p.value))
                        .foregroundStyle(metric.tint)
                        .lineStyle(ChartStyle.line)
                        .interpolationMethod(.monotone)
                    // A dot per reading: a lone day (or a gap) still shows up.
                    PointMark(x: .value("day", p.date, unit: .day), y: .value(title, p.value))
                        .foregroundStyle(metric.tint)
                        .symbolSize(points.count < 4 ? 36 : 14)
                }
            }
            // The figure above the chart shows the scrubbed value, so no callout here.
            if let scrubbed {
                ScrubMarks(reading: scrubbed, tint: metric.tint, unit: .day, dot: !bars)
            }
        }
        .chartXSelection(value: $selected)
        .scrubFeedback(scrubbed?.date)
        .animation(Motion.quick, value: scrubbed?.date)
        // At least a week wide, ending on the latest day: a short history sits at
        // the right with room to grow (one day alone would give a zero-width axis).
        .chartXScale(domain: xDomain)
        .chartYScale(domain: .automatic(includesZero: bars))
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                AxisValueLabel().foregroundStyle(ChartStyle.axisLabel)
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: days.count > 14 ? 7 : 3)) { _ in
                AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true).foregroundStyle(ChartStyle.axisLabel)
            }
        }
    }
}
