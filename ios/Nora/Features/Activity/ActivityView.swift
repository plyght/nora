import Charts
import SwiftUI

struct ActivityView: View {
    @Binding var showRing: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let day = model.selectedDay

        ZStack(alignment: .top) {
            Atmosphere(mood: Palette.activity, intensity: 0.5)
            ScrollView {
                VStack(spacing: 24) {
                    ScreenHeader(title: "Activity", date: day?.date ?? .now, showRing: $showRing)
                    if let snapshot = model.snapshot, let day {
                        DayStrip(days: snapshot.days, selectedID: $model.selectedDayID)
                            .padding(.horizontal, 16)
                        if let a = day.activity {
                            hero(a).staggered(0)
                            sections(a, day: day, snapshot: snapshot)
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

    private func hero(_ a: ActivityDay) -> some View {
        VStack(spacing: 18) {
            RingGauge(progress: min(a.goalProgress, 1), tint: Palette.activity, lineWidth: 14) {
                VStack(spacing: 2) {
                    Text(a.steps.formatted())
                        .font(NoraFont.hero(48))
                        .heroTracking(48)
                        .foregroundStyle(Palette.textPrimary)
                        .minimumScaleFactor(0.6)
                    Text("Steps").sectionLabel()
                }
                .padding(.horizontal, 24)
            }
            .frame(width: 228, height: 228)

            HStack(spacing: 28) {
                stat("Active", "\(Int(a.activeKcal)) kcal")
                stat("Goal", "\(Int((a.goalProgress * 100).rounded()))%")
                stat("Distance", (Measurement(value: a.distanceMeters, unit: UnitLength.meters))
                        .formatted(.measurement(width: .abbreviated, usage: .road)))
            }
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.system(size: 18, weight: .semibold).monospacedDigit()).foregroundStyle(Palette.textPrimary)
            Text(title).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
        }
    }

    @ViewBuilder
    private func sections(_ a: ActivityDay, day: DayRecord, snapshot: HealthSnapshot) -> some View {
        VStack(spacing: 14) {
            SectionHeader(title: "Movement", detail: "Every 15 minutes")
            Card {
                IntensityChart(values: a.intensity)
                    .frame(height: 140)
            }
        }
        .padding(.horizontal, 16)
        .staggered(1)

        VStack(spacing: 14) {
            SectionHeader(title: "Workouts", detail: a.workouts.isEmpty ? "None detected" : nil)
            if a.workouts.isEmpty {
                Card {
                    Text("Workouts appear here automatically when your heart rate and movement rise together.")
                        .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                }
            } else {
                ForEach(a.workouts) { w in WorkoutRow(workout: w) }
            }
        }
        .padding(.horizontal, 16)
        .staggered(2)

        VStack(spacing: 14) {
            SectionHeader(title: "Steps", detail: "Last 14 days")
            Card {
                Chart(snapshot.days.suffix(14)) { d in
                    BarMark(x: .value("day", d.date, unit: .day), y: .value("steps", d.activity?.steps ?? 0))
                        .foregroundStyle(d.id == day.id ? Palette.activity : Palette.activity.opacity(0.35))
                        .clipShape(.rect(cornerRadius: 3))
                }
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                        AxisGridLine().foregroundStyle(Palette.hairline)
                        AxisValueLabel().foregroundStyle(Palette.textTertiary)
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 2)) { _ in
                        AxisValueLabel(format: .dateTime.weekday(.narrow)).foregroundStyle(Palette.textTertiary)
                    }
                }
                .frame(height: 130)
            }
        }
        .padding(.horizontal, 16)
        .staggered(3)

        if !day.activityScore.contributors.isEmpty {
            VStack(spacing: 14) {
                SectionHeader(title: "Activity contributors",
                              detail: day.activityScore.value.map { "Score \($0)" })
                Card {
                    VStack(spacing: 18) {
                        ForEach(day.activityScore.contributors) { c in
                            ContributorRow(title: c.title, value: c.value, fraction: c.fraction, tint: Palette.activity)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .staggered(4)
        }
    }
}

struct IntensityChart: View {
    let values: [TimedValue]

    var body: some View {
        Chart(values) { v in
            BarMark(x: .value("time", v.date, unit: .minute), y: .value("MET", max(0, v.value - 1)),
                    width: .fixed(2.5))
                .foregroundStyle(color(v.value))
                .clipShape(.capsule)
        }
        .chartYAxis(.hidden)
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: 6)) { _ in
                AxisValueLabel(format: .dateTime.hour()).foregroundStyle(Palette.textTertiary)
            }
        }
        .accessibilityLabel("Movement intensity through the day")
    }

    private func color(_ met: Double) -> Color {
        switch met {
        case ..<1.5: Palette.textTertiary.opacity(0.5)
        case ..<3: Palette.activity.opacity(0.45)
        case ..<6: Palette.activity.opacity(0.75)
        default: Palette.activity
        }
    }
}

struct WorkoutRow: View {
    let workout: Workout

    var body: some View {
        Card(padding: 16) {
            HStack(spacing: 14) {
                Image(systemName: workout.symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Palette.activity)
                    .frame(width: 44, height: 44)
                    .background(Palette.activity.opacity(0.14), in: .circle)
                VStack(alignment: .leading, spacing: 3) {
                    Text(workout.kind).font(NoraFont.body.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                    Text("\(workout.start.formatted(.dateTime.hour().minute())) · \(Format.duration(workout.duration))")
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    if let hr = workout.averageHR {
                        Text("\(Int(hr)) bpm").font(NoraFont.callout.monospacedDigit()).foregroundStyle(Palette.textPrimary)
                    }
                    if let kcal = workout.kcal {
                        Text("\(Int(kcal)) kcal").font(NoraFont.caption.monospacedDigit()).foregroundStyle(Palette.textSecondary)
                    }
                }
            }
        }
    }
}
