import Charts
import SwiftUI

nonisolated enum DesktopScore: String, CaseIterable, Identifiable {
    case readiness = "Readiness"
    case sleep = "Sleep"
    case activity = "Activity"

    var id: Self {
        self
    }

    var tint: Color {
        switch self {
        case .readiness: Palette.good
        case .sleep: Palette.stageLight
        case .activity: Palette.caution
        }
    }

    func value(for day: DayRecord) -> Score {
        switch self {
        case .readiness: day.readiness
        case .sleep: day.availableSleepScore
        case .activity: day.activityScore
        }
    }
}

struct DesktopDayTimeline: View {
    let day: DayRecord

    var body: some View {
        DataCard("Your day") {
            if day.heartRate.isEmpty && day.activity?.intensity.isEmpty != false && day.stress.isEmpty {
                Text("No daytime readings available").foregroundStyle(.secondary)
            }
            if !day.heartRate.isEmpty {
                Text("Heart rate").font(.subheadline.weight(.medium))
                TimeSeries(series: day.heartRate, tint: Palette.heart, unit: "bpm")
            }
            if let intensity = day.activity?.intensity, !intensity.isEmpty {
                Divider()
                Text("Movement").font(.subheadline.weight(.medium))
                MovementChart(samples: intensity)
            }
            if !day.stress.isEmpty {
                Divider()
                Text("Daytime stress").font(.subheadline.weight(.medium))
                TimeSeries(series: day.stress, tint: Palette.attention)
            }
        }
    }
}

struct OvernightPanel: View {
    let night: SleepNight

    var body: some View {
        DataCard("Overnight") {
            LabeledContent(night.heartRateIsInBedPulse ? "Heart rate in bed" : "Heart rate", value: night.lowestHR.map { "Lowest \(Format.number($0)) bpm" } ?? "–")
            TimeSeries(series: night.heartRate, tint: Palette.heart, unit: "bpm")
            Divider()
            LabeledContent("HRV", value: night.averageHRV.map { "Average \(Format.number($0)) ms" } ?? "–")
            TimeSeries(series: night.hrv, tint: Palette.stageREM, unit: "ms")
        }
    }
}

struct SleepBreakdown: View {
    let night: SleepNight

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
            ForEach(SleepStage.allCases, id: \.self) { stage in
                GridRow {
                    Label {
                        Text(stage.title)
                    } icon: {
                        Circle().fill(stage.color).frame(width: 7, height: 7)
                    }
                    ProgressView(value: night.fraction(stage)).tint(stage.color)
                        .accessibilityHidden(true)
                    Text(Format.duration(night.duration(stage))).frame(minWidth: 54, alignment: .trailing)
                    Text(night.fraction(stage).formatted(.percent.precision(.fractionLength(0))))
                        .frame(minWidth: 37, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.caption.monospacedDigit())
    }
}

struct MovementChart: View {
    let samples: [TimedValue]

    private var hours: [TimedValue] {
        let groups = Dictionary(grouping: samples) { sample in
            Calendar.current.dateInterval(of: .hour, for: sample.date)?.start ?? sample.date
        }
        return groups.map { hour, bucket in
            TimedValue(date: hour, value: bucket.map(\.value).reduce(0, +) / Double(bucket.count))
        }.sorted { $0.date < $1.date }
    }

    var body: some View {
        if samples.isEmpty {
            Text("No movement readings available").foregroundStyle(.secondary)
        } else {
            Chart(hours) { point in
                BarMark(x: .value("Hour", point.date, unit: .hour), y: .value("Intensity", point.value))
                    .foregroundStyle(Palette.caution.opacity(point.value < 2 ? 0.5 : 0.9))
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 4)) {
                    AxisValueLabel(format: .dateTime.hour())
                }
            }
            .frame(height: 110)
            .accessibilityLabel("Average movement intensity by hour")
        }
    }
}

struct DesktopWorkoutRow: View {
    let workout: Workout

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: workout.symbol)
                .foregroundStyle(Palette.caution)
                .frame(width: 32, height: 32)
                .background(Palette.caution.opacity(0.13), in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(workout.kind).font(.callout.weight(.semibold))
                Text("\(workout.start.formatted(.dateTime.hour().minute())) · \(Format.duration(workout.duration))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                if let heartRate = workout.averageHR { Text("\(Format.number(heartRate)) bpm") }
                if let energy = workout.kcal { Text("\(Format.number(energy)) kcal").foregroundStyle(.secondary) }
            }
            .font(.caption.monospacedDigit())
        }
        .accessibilityElement(children: .combine)
    }
}
