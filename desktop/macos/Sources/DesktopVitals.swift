import Charts
import SwiftUI

/// A vital opened up, as on iPhone: the figure, a written read of the trend
/// (Vitals.swift, shared), a big scrubbable chart over 7, 30 or 90 days, the
/// numbers behind it, and what it means.
struct DesktopVitalSheet: View {
    let vital: Vital
    let snapshot: HealthSnapshot
    var day: DayRecord?

    @Environment(\.dismiss) private var dismiss
    @State private var range = 30

    private var days: [DayRecord] { Array(snapshot.days.suffix(range)) }
    private var personal: Bool { snapshot.hasPersonalBaseline }
    private var points: [TimedValue] {
        days.compactMap { d in vital.value(d).map { TimedValue(date: d.date, value: $0) } }
    }
    private var usual: Double? { vital == .steps || personal ? vital.usual(snapshot.baselines) : nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(vital.title).font(NoraFont.title).foregroundStyle(Palette.textPrimary)
                Spacer()
                Picker("Range", selection: $range) {
                    Text("7D").tag(7)
                    Text("30D").tag(30)
                    Text("90D").tag(90)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 28)
            .padding(.top, 22)
            .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    figure
                    Digest.render(vital.insight(days: days, baselines: snapshot.baselines, personal: personal))
                        .font(NoraFont.callout)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    TimeSeries(series: points, tint: vital.tint, unit: vital.unit.isEmpty ? nil : vital.unit,
                               baseline: usual, bars: vital.isBars, digits: vital.digits, height: 220,
                               dailySpan: range)
                    if let stats = vital.stats(days) {
                        HStack(spacing: 12) {
                            stat("Average", vital.format(stats.average))
                            stat("Low", vital.format(stats.low))
                            stat("High", vital.format(stats.high))
                            if let usual { stat(vital.usualName, vital.format(usual)) }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("About").sectionLabel()
                        Text(vital.about)
                            .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 28)
            }
        }
        .frame(width: 640, height: 680)
        .background(Palette.canvas)
        .tint(Palette.accent)
        .animation(Motion.standard, value: range)
    }

    private var figure: some View {
        let shown = day.flatMap { d in vital.value(d).map { TimedValue(date: d.date, value: $0) } } ?? points.last
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(vital.format(shown?.value)).font(NoraFont.hero(44)).heroTracking(44)
                    .foregroundStyle(Palette.textPrimary)
                Text(vital == .steps ? "steps" : vital.unit).font(NoraFont.unit).foregroundStyle(Palette.textSecondary)
            }
            Text(shown.map { $0.date.formatted(.dateTime.weekday(.wide).month(.wide).day()) } ?? " ")
                .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
            Text(value).font(NoraFont.figure(19)).foregroundStyle(Palette.textPrimary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Palette.surface, in: .rect(cornerRadius: 14, style: .continuous))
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
}

extension EnvironmentValues {
    /// Opens a vital's detail sheet (the window hosts it).
    @Entry var openVital: ((Vital) -> Void)? = nil
}
