import Charts
import SwiftUI

struct ActivityView: View {
    @Binding var showRing: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        let day = model.selectedDay

        ZStack(alignment: .top) {
            Atmosphere(mood: Palette.activity, intensity: 0.5)
            ScrollView {
                VStack(spacing: 24) {
                    ScreenHeader(title: "Activity", date: day?.date ?? .now, showRing: $showRing)
                    if let snapshot = model.snapshot, let day {
                        if let a = day.activity {
                            IntelligentSummary(day: day, snapshot: snapshot, topic: .activity) {
                                ActivitySentence(activity: a, day: day)
                            }
                            .padding(.horizontal, Layout.textInset)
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
            .askNora(about: .activity, day: day)
        }
    }

    private func hero(_ a: ActivityDay) -> some View {
        VStack(spacing: 18) {
            SegmentedGauge(segments: model.selectedDay?.activityScore.contributors ?? [],
                           weights: [0.4, 0.3, 0.15, 0.15], tint: Palette.activity) {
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
                stat("Active", Format.energy(a.activeKcal))
                stat("Goal", "\(Int((a.goalProgress * 100).rounded()))%")
                stat("Distance", Format.distance(a.distanceMeters))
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
        VStack(spacing: Layout.headerGap) {
            SectionHeader(title: "Movement", detail: "By hour")
            Card {
                IntensityChart(values: a.intensity)
                    .frame(height: 140)
            }
        }
        .padding(.horizontal, Layout.gutter)
        .staggered(1)

        VStack(spacing: Layout.headerGap) {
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
        .padding(.horizontal, Layout.gutter)
        .staggered(2)

        VStack(spacing: Layout.headerGap) {
            SectionHeader(title: "Steps", detail: "Last 14 days")
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    StepsChart(days: Array(snapshot.days.suffix(14)), selectedID: day.id)
                    Text("Estimated from ring motion")
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
            }
        }
        .padding(.horizontal, Layout.gutter)
        .staggered(3)

        if !day.activityScore.contributors.isEmpty {
            VStack(spacing: Layout.headerGap) {
                SectionHeader(title: "Activity contributors",
                              detail: day.activityScore.value.map { "Score \($0)" })
                Card {
                    VStack(spacing: Layout.rowSpacing) {
                        ForEach(day.activityScore.contributors) { c in
                            ContributorRow(title: c.title, value: c.value, fraction: c.fraction, tint: Palette.activity)
                        }
                    }
                }
            }
            .padding(.horizontal, Layout.gutter)
            .staggered(4)
        }
    }
}

/// Movement through the day as 24 hourly bars — readable at a glance, unlike 96
/// hair-thin 15-minute stalks. Height = average intensity above rest.
struct IntensityChart: View {
    let values: [TimedValue]
    /// Hours drawn so far — the day grows in hour by hour the first time it's seen.
    @State private var drawn = 0
    @State private var played = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.entranceScope) private var entranceScope
    @State private var selection: Date?

    private var hourly: [TimedValue] {
        let cal = Calendar.current
        let groups = Dictionary(grouping: values) { cal.dateInterval(of: .hour, for: $0.date)?.start ?? $0.date }
        return groups.map { hour, vs in
            TimedValue(date: hour, value: vs.map { max(0, $0.value - 1) }.reduce(0, +) / Double(vs.count))
        }
        .sorted { $0.date < $1.date }
    }

    var body: some View {
        let hours = hourly
        let scrubbed = hours.first { h in selection.map { Calendar.current.isDate($0, equalTo: h.date, toGranularity: .hour) } ?? false }
        Chart {
            ForEach(Array(hours.enumerated()), id: \.element.id) { i, v in
                let on = reduceMotion || i < drawn || Entrance.isSettled(entranceScope)
                BarMark(x: .value("hour", v.date, unit: .hour),
                        y: .value("intensity", on ? max(v.value, 0.08) : 0.08),
                        width: .ratio(0.62))
                    .foregroundStyle(on ? color(v.value) : Palette.activity.opacity(0.12))
                    .opacity(scrubbed == nil || scrubbed?.date == v.date ? 1 : 0.4)
                    .clipShape(.capsule)
            }
            if let s = scrubbed {
                ScrubMarks(reading: s, tint: Palette.activity, unit: .hour, dot: false) {
                    ScrubCallout(value: Self.level(s.value),
                                 caption: s.date.formatted(.dateTime.hour()) + "–" + s.date.addingTimeInterval(3600).formatted(.dateTime.hour()))
                }
            }
        }
        .chartXSelection(value: $selection)
        .scrubFeedback(scrubbed?.date)
        .animation(Motion.quick, value: scrubbed?.date)
        .chartYScale(domain: 0...max(1, (hours.map(\.value).max() ?? 1) * 1.05))
        .onScrollVisibilityChange(threshold: 0.6) { visible in
            guard visible, !played else { return }
            played = true
            if Entrance.isSettled(entranceScope) { drawn = hours.count; return }
            Task {
                for i in 1...max(hours.count, 1) {
                    withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.5)) { drawn = i }
                    try? await Task.sleep(for: .milliseconds(55))
                }
            }
        }
        .task {
            try? await Task.sleep(for: .seconds(3))
            if drawn == 0 { drawn = hours.count }
        }
        .chartYAxis(.hidden)
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: 6)) { _ in
                AxisValueLabel(format: .dateTime.hour()).foregroundStyle(Palette.textSecondary)
            }
        }
        .accessibilityLabel("Movement intensity by hour")
    }

    /// How the hour felt, in words, matching the bar's shade.
    static func level(_ v: Double) -> String {
        switch v {
        case ..<0.15: "Still"
        case ..<0.4: "Light"
        case ..<2: "Moderate"
        default: "Vigorous"
        }
    }

    private func color(_ v: Double) -> Color {
        switch v {
        case ..<0.4: Palette.activity.opacity(0.28)
        case ..<2: Palette.activity.opacity(0.6)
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
                        .font(NoraFont.caption.monospacedDigit()).foregroundStyle(Palette.textSecondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    if let hr = workout.averageHR {
                        Text("\(Int(hr)) bpm").font(NoraFont.callout.monospacedDigit()).foregroundStyle(Palette.textPrimary)
                    }
                    if let kcal = workout.kcal {
                        Text(Format.energy(kcal)).font(NoraFont.caption.monospacedDigit()).foregroundStyle(Palette.textSecondary)
                    }
                }
            }
        }
    }
}

/// Steps per day for the last two weeks, the day on screen brightest. Scrub for
/// any day's count.
struct StepsChart: View {
    let days: [DayRecord]
    let selectedID: String
    @State private var selection: Date?

    private var scrubbed: DayRecord? {
        selection.flatMap { s in days.first { Calendar.current.isDate($0.date, inSameDayAs: s) } }
    }

    var body: some View {
        Chart {
            ForEach(days) { d in
                let bright = scrubbed.map { $0.id == d.id } ?? (d.id == selectedID)
                BarMark(x: .value("day", d.date, unit: .day), y: .value("steps", d.activity?.steps ?? 0))
                    .foregroundStyle(bright ? Palette.activity : Palette.activity.opacity(0.35))
                    .clipShape(.rect(cornerRadius: 3))
            }
            RuleMark(y: .value("goal", Preferences.stepGoal))
                .foregroundStyle(Palette.textTertiary)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
            if let d = scrubbed {
                ScrubMarks(reading: TimedValue(date: d.date, value: Double(d.activity?.steps ?? 0)),
                           tint: Palette.activity, unit: .day, dot: false) {
                    ScrubCallout(value: (d.activity?.steps ?? 0).formatted(), unit: "steps",
                                 caption: d.date.formatted(.dateTime.weekday(.abbreviated).day()))
                }
            }
        }
        .chartXSelection(value: $selection)
        .scrubFeedback(scrubbed?.id)
        .animation(Motion.quick, value: scrubbed?.id)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine().foregroundStyle(ChartStyle.gridLine)
                AxisValueLabel().foregroundStyle(ChartStyle.axisLabel)
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: 2)) { _ in
                AxisValueLabel(format: .dateTime.weekday(.narrow)).foregroundStyle(Palette.textSecondary)
            }
        }
        .frame(height: 130)
    }
}
