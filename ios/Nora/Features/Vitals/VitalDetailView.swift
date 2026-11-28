import Charts
import SwiftUI

/// A vital opened up: the figure, a written read of the trend, a big scrubbable
/// chart over a chosen range, the numbers behind it, what it means, and a way
/// into Ask Nora for anything more.
struct VitalDetailView: View {
    let vital: Vital
    let snapshot: HealthSnapshot
    /// The day the tile showed; the figure starts there.
    var day: DayRecord?

    @Environment(\.dismiss) private var dismiss
    @State private var range = 30
    @State private var selection: Date?
    @State private var asking = false

    private static let ranges = [7, 30, 90]

    private var days: [DayRecord] { Array(snapshot.days.suffix(range)) }
    private var personal: Bool { snapshot.hasPersonalBaseline }
    private var points: [TimedValue] {
        days.compactMap { d in vital.value(d).map { TimedValue(date: d.date, value: $0) } }
    }
    private var scrubbed: TimedValue? {
        selection.flatMap { s in points.first { Calendar.current.isDate($0.date, inSameDayAs: s) } }
    }
    private var usual: Double? {
        vital == .steps || personal ? vital.usual(snapshot.baselines) : nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    figure
                    RichSummary.text(vital.insight(days: days, baselines: snapshot.baselines, personal: personal))
                        .font(NoraFont.body)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)

                    VStack(alignment: .leading, spacing: 16) {
                        Picker("Range", selection: $range) {
                            ForEach(Self.ranges, id: \.self) { Text("\($0)D").tag($0) }
                        }
                        .pickerStyle(.segmented)
                        chart
                    }

                    if let stats = vital.stats(days) {
                        statsGrid(stats)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("About").sectionLabel()
                        Text(vital.about)
                            .font(NoraFont.callout)
                            .foregroundStyle(Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button { asking = true } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "sparkle")
                                .foregroundStyle(Palette.textPrimary)
                            Text(vital.question)
                                .foregroundStyle(Palette.textPrimary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 8)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Palette.textTertiary)
                        }
                        .font(NoraFont.body)
                        .padding(16)
                        .background(Palette.surface, in: .rect(cornerRadius: 18))
                        .contentShape(.rect(cornerRadius: 18))
                    }
                    .buttonStyle(.pressable)
                }
                .padding(.horizontal, Layout.gutter)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
            .background(Palette.canvas.ignoresSafeArea())
            .navigationTitle(vital.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
            .animation(Motion.standard, value: range)
            .sensoryFeedback(.selection, trigger: range)
            .onReceive(NotificationCenter.default.publisher(for: FilmDirector.notification)) { note in
                if case .vitalRange(let r) = note.filmCue { range = r }
            }
        }
        .fullScreenCover(isPresented: $asking) {
            ChatView(topic: vital.topic, day: day, initialQuestion: vital.question)
        }
    }

    // MARK: Pieces

    private var figure: some View {
        let shown = scrubbed ?? day.flatMap { d in vital.value(d).map { TimedValue(date: d.date, value: $0) } } ?? points.last
        return VStack(alignment: .leading, spacing: 4) {
            Figure(value: vital.format(shown?.value), unit: vital.unit.isEmpty ? (vital == .steps ? "steps" : nil) : vital.unit,
                   size: 44, animatesValue: true)
            Text(shown.map { $0.date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()) } ?? " ")
                .font(NoraFont.callout)
                .foregroundStyle(Palette.textSecondary)
        }
    }

    private var chart: some View {
        Chart {
            if let usual {
                RuleMark(y: .value(vital.usualName, usual))
                    .foregroundStyle(ChartStyle.reference)
                    .lineStyle(ChartStyle.referenceLine)
                    .annotation(position: .top, alignment: .leading, spacing: 2) {
                        Text(vital.usualName).font(NoraFont.caption.weight(.medium)).foregroundStyle(Palette.textSecondary)
                    }
            }
            ForEach(points) { p in
                if vital.isBars {
                    BarMark(x: .value("day", p.date, unit: .day), y: .value(vital.title, p.value))
                        .foregroundStyle(vital.tint.opacity(scrubbed == nil || scrubbed?.date == p.date ? 0.85 : 0.3))
                        .clipShape(.rect(cornerRadius: range > 30 ? 1.5 : 4))
                } else {
                    LineMark(x: .value("day", p.date, unit: .day), y: .value(vital.title, p.value))
                        .foregroundStyle(vital.tint)
                        .lineStyle(ChartStyle.line)
                        .interpolationMethod(.monotone)
                    if range <= 30 || points.count < 8 {
                        PointMark(x: .value("day", p.date, unit: .day), y: .value(vital.title, p.value))
                            .foregroundStyle(vital.tint)
                            .symbolSize(points.count < 4 ? 40 : 16)
                    }
                }
            }
            if let s = scrubbed {
                ScrubMarks(reading: s, tint: vital.tint, unit: .day, dot: !vital.isBars)
            }
        }
        .chartXSelection(value: $selection)
        .scrubFeedback(scrubbed?.date)
        .chartXScale(domain: xDomain)
        .chartYScale(domain: .automatic(includesZero: vital.isBars))
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { _ in
                AxisValueLabel().foregroundStyle(ChartStyle.axisLabel)
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: range <= 7 ? 1 : range <= 30 ? 7 : 30)) { _ in
                AxisValueLabel(format: range <= 7 ? .dateTime.weekday(.narrow) : .dateTime.month(.abbreviated).day(),
                               centered: true)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .frame(height: 220)
        .overlay {
            if points.isEmpty {
                Text("No readings yet").font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
            }
        }
    }

    /// Whole days, the full range, ending with the latest.
    private var xDomain: ClosedRange<Date> {
        let calendar = Calendar.current
        let last = calendar.startOfDay(for: snapshot.days.last?.date ?? .now)
        let start = calendar.date(byAdding: .day, value: -(range - 1), to: last) ?? last
        let end = calendar.date(byAdding: .day, value: 1, to: last) ?? last
        return start...end
    }

    private func statsGrid(_ stats: Vital.Stats) -> some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                stat("Average", vital.format(stats.average))
                stat("Low", vital.format(stats.low))
                stat("High", vital.format(stats.high))
                if let usual { stat(vital.usualName, vital.format(usual)) }
            }
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
            Text(value)
                .font(.system(size: 19, weight: .semibold).monospacedDigit())
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Palette.surface, in: .rect(cornerRadius: 16))
    }
}

extension Vital {
    var tint: Color {
        switch self {
        case .restingHR: Palette.heart
        case .hrv: Palette.readiness
        case .temperature: Palette.temperature
        case .spo2, .respiratoryRate: Palette.oxygen
        case .totalSleep: Palette.sleep
        case .steps: Palette.activity
        }
    }

    var topic: AskTopic {
        switch self {
        case .restingHR, .hrv: .heart
        case .temperature, .spo2: .readiness
        case .respiratoryRate, .totalSleep: .sleep
        case .steps: .activity
        }
    }
}

// MARK: - Opening

/// Opens a vital's detail view from a tile, zooming out of it.
struct OpenVital {
    let namespace: Namespace.ID
    let open: (Vital, DayRecord?) -> Void
}

extension EnvironmentValues {
    @Entry var openVital: OpenVital? = nil
}

extension View {
    /// Lets tiles in this screen open their vital's detail view.
    func vitalDetails() -> some View { modifier(VitalDetailHost()) }
}

private struct VitalDetailHost: ViewModifier {
    @Environment(AppModel.self) private var model
    @Namespace private var zoom
    @State private var shown: Shown?

    private struct Shown: Identifiable {
        let vital: Vital
        let day: DayRecord?
        var id: String { vital.rawValue }
    }

    func body(content: Content) -> some View {
        content
            .environment(\.openVital, OpenVital(namespace: zoom) { vital, day in shown = Shown(vital: vital, day: day) })
            .onReceive(NotificationCenter.default.publisher(for: FilmDirector.notification)) { note in
                switch note.filmCue {
                case .openVital(let v): shown = Shown(vital: v, day: model.selectedDay)
                case .closeVital: shown = nil
                default: break
                }
            }
            .sheet(item: $shown) { item in
                if let snapshot = model.snapshot {
                    VitalDetailView(vital: item.vital, snapshot: snapshot, day: item.day)
                        .navigationTransition(.zoom(sourceID: item.vital, in: zoom))
                        .presentationBackground(Palette.canvas)
                }
            }
    }
}

/// Makes a tile open `vital` on tap: it presses in, and the detail zooms out of it.
struct VitalTap: ViewModifier {
    let vital: Vital?
    let day: DayRecord?
    @Environment(\.openVital) private var openVital
    @State private var taps = 0

    func body(content: Content) -> some View {
        if let vital, let openVital {
            Button {
                taps += 1
                openVital.open(vital, day)
            } label: { content }
                .buttonStyle(.pressable)
                .matchedTransitionSource(id: vital, in: openVital.namespace)
                .sensoryFeedback(.impact(weight: .light, intensity: 0.6), trigger: taps)
        } else {
            content
        }
    }
}
