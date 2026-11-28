import Charts
import SwiftUI

struct DesktopBatteryCard: View {
    let device: DeviceStatus
    @State private var selection: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            let start = now.addingTimeInterval(-7 * 86400)
            let readings = (device.batteryHistory ?? []).filter { (start ... now).contains($0.date) }.sorted { $0.date < $1.date }
            let latest = readings.last
            let bands = segments(readings)
            let estimate = BatteryTrend.estimate(readings, at: now)
            let level = device.battery ?? latest.map { Int($0.value.rounded()) }
            let selected = selection.flatMap { time in
                readings.min { abs($0.date.timeIntervalSince(time)) < abs($1.date.timeIntervalSince(time)) }
            }

            DataCard("Ring battery") {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let level {
                        Text(level.formatted(.number) + "%")
                            .font(NoraFont.figure(26)).foregroundStyle(Palette.textPrimary)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: level)
                    }
                    if let message = batteryStatus(level: level, latest: latest, estimate: estimate, now: now) {
                        Text(message).font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                    }
                }
                if readings.isEmpty {
                    Text("Battery history will appear after the ring syncs.")
                        .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                } else {
                    history(bands, selection: selected, bounds: start ... now)
                    HStack(spacing: 14) {
                        legend("Battery", color: Palette.sleep)
                        if bands.contains(where: \.charging) {
                            legend("Charging", color: Palette.good)
                        }
                        Spacer()
                        if let selected {
                            Text("\(selected.date.formatted(.dateTime.month().day().hour().minute())) · \(Int(selected.value.rounded()))%")
                                .monospacedDigit()
                        } else if let latest {
                            Text("Last reading \(latest.date.formatted(.dateTime.month().day().hour().minute()))")
                        }
                    }
                    .font(NoraFont.caption)
                    .foregroundStyle(Palette.textSecondary)
                }
            }
        }
    }

    private func batteryStatus(level: Int?, latest: TimedValue?, estimate: BatteryTrend?, now: Date) -> String? {
        guard let latest else { return nil }
        if now.timeIntervalSince(latest.date) > 6 * 3600 {
            return "Last reading \(latest.date.formatted(.relative(presentation: .named)))"
        }
        if let level, level >= 100 { return "Full" }
        guard let estimate else { return "Learning battery use" }
        let remaining = Duration.seconds(estimate.remaining).formatted(
            .units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2)
        )
        return estimate.charging ? "About \(remaining) to full" : "About \(remaining) left"
    }

    private func history(_ segments: [Segment], selection: TimedValue?, bounds: ClosedRange<Date>) -> some View {
        Chart {
            ForEach(segments) { segment in
                ForEach(segment.readings) { reading in
                    if segment.readings.count == 1 {
                        PointMark(x: .value("Time", reading.date), y: .value("Battery", reading.value))
                            .foregroundStyle(color(for: segment))
                    } else {
                        LineMark(x: .value("Time", reading.date), y: .value("Battery", reading.value),
                                 series: .value("Interval", segment.id))
                            .foregroundStyle(color(for: segment))
                    }
                }
            }
            if let selection {
                RuleMark(x: .value("Selected reading", selection.date)).foregroundStyle(Palette.textSecondary)
                PointMark(x: .value("Time", selection.date), y: .value("Battery", selection.value))
                    .foregroundStyle(.primary)
            }
        }
        .chartXScale(domain: bounds)
        .chartYScale(domain: 0 ... 100)
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: 2)) {
                AxisGridLine()
                AxisValueLabel(format: .dateTime.weekday(.abbreviated))
            }
        }
        .chartYAxis {
            AxisMarks(values: [0.0, 50.0, 100.0]) { tick in
                AxisGridLine()
                AxisValueLabel {
                    if let value = tick.as(Double.self) { Text("\(Int(value))%") }
                }
            }
        }
        .chartXSelection(value: $selection)
        .frame(height: 135)
        .accessibilityLabel("Ring battery history over the last seven days")
    }

    private func color(for segment: Segment) -> Color {
        segment.charging ? Palette.good : Palette.sleep
    }

    private func legend(_ title: String, color: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 12, height: 3).accessibilityHidden(true)
            Text(title)
        }
    }

    private func segments(_ readings: [TimedValue]) -> [Segment] {
        guard let first = readings.first else { return [] }
        var result = [Segment(id: first.date, charging: false, readings: [first])]
        for point in readings.dropFirst() {
            guard let previous = result.last?.readings.last else { continue }
            if point.date.timeIntervalSince(previous.date) > 6 * 3600 {
                result.append(Segment(id: point.date, charging: false, readings: [point]))
                continue
            }
            let charging = BatteryTrend.chargingSegment(from: previous, to: point)
            let index = result.count - 1
            if result[index].readings.count == 1 {
                result[index].charging = charging
                result[index].readings.append(point)
            } else if result[index].charging == charging {
                result[index].readings.append(point)
            } else {
                result.append(Segment(id: previous.date, charging: charging, readings: [previous, point]))
            }
        }
        return result
    }

    private struct Segment: Identifiable {
        let id: Date
        var charging: Bool
        var readings: [TimedValue]
    }
}
