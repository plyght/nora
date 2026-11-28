import Charts
import SwiftUI

/// The whole day at a glance: heart rate as a line, stress as a soft band beneath,
/// last night's sleep as a shaded span. Scrub to read any moment.
struct DayTimeline: View {
    let day: DayRecord
    @State private var selection: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            readout
            Chart {
                if let n = day.night {
                    RectangleMark(xStart: .value("bed", n.start), xEnd: .value("wake", n.end))
                        .foregroundStyle(Palette.sleep.opacity(0.10))
                }
                ForEach(day.stress) { s in
                    BarMark(x: .value("time", s.date, unit: .minute), y: .value("stress", s.value * 0.6),
                            width: .fixed(3))
                        .foregroundStyle(Palette.stress.opacity(0.25 + 0.5 * s.value / 100))
                        .clipShape(.capsule)
                }
                ForEach(allHR) { p in
                    LineMark(x: .value("time", p.date), y: .value("bpm", p.value))
                        .foregroundStyle(Palette.heart)
                        .lineStyle(ChartStyle.line)
                        .interpolationMethod(.monotone)
                }
                // The readout above the chart carries the values while scrubbing.
                if let hr = scrubbed {
                    ScrubMarks(reading: hr, tint: Palette.heart)
                }
            }
            .chartXSelection(value: $selection)
            .scrubFeedback(scrubbed?.date)
            .chartYScale(domain: 0...max(160, (allHR.map(\.value).max() ?? 0) + 10))
            .chartYAxis {
                AxisMarks(position: .trailing, values: [50, 100, 150]) { _ in
                    AxisGridLine().foregroundStyle(ChartStyle.gridLine)
                    AxisValueLabel().foregroundStyle(ChartStyle.axisLabel)
                }
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 6)) { _ in
                    AxisValueLabel(format: .dateTime.hour()).foregroundStyle(Palette.textSecondary)
                }
            }
            .frame(height: 170)
        }
    }

    private var scrubbed: TimedValue? { allHR.nearest(to: selection, within: 1800) }

    private var allHR: [TimedValue] {
        ((day.night?.heartRate ?? []) + day.heartRate).sorted { $0.date < $1.date }
    }

    @ViewBuilder private var readout: some View {
        if let selection, let hr = scrubbed {
            HStack(spacing: 14) {
                Text(selection, format: .dateTime.hour().minute()).foregroundStyle(Palette.textSecondary)
                Label("\(Int(hr.value)) bpm", systemImage: "heart.fill").foregroundStyle(Palette.heart)
                if let s = nearest(day.stress, to: selection) {
                    Label("stress \(Int(s.value))", systemImage: "waveform.path.ecg").foregroundStyle(Palette.stress)
                }
            }
            .font(NoraFont.caption.monospacedDigit())
            .labelStyle(.titleAndIcon)
        } else {
            HStack(spacing: 14) {
                legend(Palette.heart, "Heart rate")
                legend(Palette.stress, "Stress")
                legend(Palette.sleep, "Sleep")
            }
        }
    }

    private func legend(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
        }
    }

    private func nearest(_ values: [TimedValue], to date: Date) -> TimedValue? {
        values.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            .flatMap { abs($0.date.timeIntervalSince(date)) < 1800 ? $0 : nil }
    }
}

/// Seven-day strip for picking a day (newest on the right). Not shown at the
/// moment: the header's calendar is the date navigation. Kept for a possible return.
struct DayStrip: View {
    let days: [DayRecord]
    @Binding var selectedID: String?

    /// Seven days around the selection: the latest week, or, after a jump back from
    /// the calendar, the week that keeps the chosen day in view (three days after it
    /// where there are that many).
    /// The window only moves when the selection falls outside it, so tapping a day
    /// in the strip never shifts the strip under the finger.
    @State private var windowEnd: Int?

    private var window: ArraySlice<DayRecord> {
        let end = min(days.count, windowEnd ?? Self.end(for: selectedID, in: days))
        return days[max(0, end - 7)..<end]
    }

    private static func end(for id: String?, in days: [DayRecord]) -> Int {
        guard let id, let i = days.firstIndex(where: { $0.id == id }) else { return days.count }
        return min(days.count, max(i + 4, 7))
    }

    private func follow(_ id: String?) {
        let shown = window
        if let id, shown.contains(where: { $0.id == id }) { return }
        if id == nil, shown.last?.id == days.last?.id { return }
        withAnimation(Motion.standard) { windowEnd = Self.end(for: id, in: days) }
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(window) { day in
                let selected = (selectedID ?? days.last?.id) == day.id
                Button {
                    withAnimation(Motion.quick) { selectedID = day.id }
                } label: {
                    VStack(spacing: 4) {
                        Text(day.date, format: .dateTime.weekday(.narrow))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(selected ? Palette.textPrimary : Palette.textTertiary)
                        Text(day.date, format: .dateTime.day())
                            .font(.system(size: 16, weight: selected ? .bold : .medium).monospacedDigit())
                            .foregroundStyle(selected ? Palette.textPrimary : Palette.textSecondary)
                        Circle()
                            .fill(dotColor(day))
                            .frame(width: 4, height: 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Palette.surfaceRaised)
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Palette.hairline))
                        }
                    }
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(day.date.formatted(date: .complete, time: .omitted))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .sensoryFeedback(.selection, trigger: selectedID)
        .onChange(of: selectedID) { _, id in follow(id) }
        .onChange(of: days.count) { windowEnd = nil }
    }

    private func dotColor(_ day: DayRecord) -> Color {
        guard let r = day.readiness.value else { return .clear }
        return r >= 85 ? Palette.readiness : r >= 70 ? Palette.textTertiary : Palette.attention
    }
}
