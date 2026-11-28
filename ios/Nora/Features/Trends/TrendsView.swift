import Charts
import SwiftUI

struct TrendsView: View {
    @Binding var showRing: Bool
    @Environment(AppModel.self) private var model
    @State private var range = 14

    var body: some View {
        ZStack(alignment: .top) {
            Atmosphere(mood: Palette.temperature, intensity: 0.4, height: 0.5)
            ScrollView {
                VStack(spacing: 20) {
                    ScreenHeader(title: "Trends", date: nil, showRing: $showRing,
                                 subtitle: range == 14 ? "Last 2 weeks" : "Last month")
                    GlassSelector(options: [14, 30], selection: $range, height: 44, track: true) { days, selected in
                        Text(days == 14 ? "2 weeks" : "Month")
                            .font(NoraFont.label)
                            .foregroundStyle(selected ? Palette.textPrimary : Palette.textSecondary)
                    }
                    .padding(.horizontal, Layout.gutter)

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
                        TrendCard(metric: .temperature, title: "Temperature", unit: "°C", days: days,
                                  value: \.temperatureDelta, baseline: 0, digits: 1, signed: true).staggered(4)
                        TrendCard(metric: .stress, title: "Daytime stress", unit: nil, days: days,
                                  value: \.averageStress, baseline: nil, higherIsBetter: false).staggered(5)
                        TrendCard(metric: .activity, title: "Steps", unit: nil, days: days,
                                  value: \.steps, baseline: nil, bars: true,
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
    var higherIsBetter = true
    var digits = 0
    var signed = false
    var bars = false
    var footnote: String?

    @State private var selected: Date?

    private var points: [TimedValue] {
        days.compactMap { d in d[keyPath: value].map { TimedValue(date: d.date, value: $0) } }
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
                        Text("Baseline \(fmt(baseline))\(unit.map { " \($0)" } ?? "")")
                            .font(NoraFont.caption.monospacedDigit()).foregroundStyle(Palette.textTertiary)
                    }
                }
                let shown = selected.flatMap { s in points.first { Calendar.current.isDate($0.date, inSameDayAs: s) } } ?? points.last
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Figure(value: fmt(shown?.value), unit: unit, size: 30, animatesValue: true)
                    if let shown {
                        Text(shown.date, format: .dateTime.weekday(.abbreviated).day())
                            .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                    }
                    Spacer()
                    if let baseline, let v = points.last?.value, baseline != 0 {
                        DeltaLabel(percent: (v / baseline - 1) * 100, higherIsBetter: higherIsBetter)
                    }
                }
                chart.frame(height: 120)
                    .overlay {
                        // Same footprint as the filled chart, so nothing jumps when data arrives.
                        if points.isEmpty {
                            Text("No data yet").font(NoraFont.caption).foregroundStyle(Palette.textTertiary)
                        }
                    }
                if let footnote {
                    Text(footnote).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
            }
        }
        .padding(.horizontal, Layout.gutter)
    }

    private var chart: some View {
        Chart {
            if let baseline {
                RuleMark(y: .value("baseline", baseline))
                    .foregroundStyle(Palette.textTertiary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
            }
            ForEach(points) { p in
                if bars {
                    BarMark(x: .value("day", p.date, unit: .day), y: .value(title, p.value))
                        .foregroundStyle(metric.tint.opacity(0.8))
                        .clipShape(.rect(cornerRadius: 3))
                } else {
                    LineMark(x: .value("day", p.date, unit: .day), y: .value(title, p.value))
                        .foregroundStyle(metric.tint)
                        .lineStyle(ChartStyle.line)
                        .interpolationMethod(.monotone)
                }
            }
            if let selected {
                RuleMark(x: .value("selected", selected, unit: .day))
                    .foregroundStyle(Palette.textTertiary)
            }
        }
        .chartXSelection(value: $selected)
        .chartYScale(domain: .automatic(includesZero: bars))
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine().foregroundStyle(ChartStyle.gridLine)
                AxisValueLabel().foregroundStyle(ChartStyle.axisLabel)
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: days.count > 14 ? 7 : 3)) { _ in
                AxisValueLabel(format: .dateTime.month(.abbreviated).day()).foregroundStyle(Palette.textTertiary)
            }
        }
    }
}
