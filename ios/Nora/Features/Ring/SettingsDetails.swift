import Charts
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared row

/// The one settings row: icon, title, optional one-line caption, optional value.
/// Every row in Settings uses it so heights, type and insets match.
struct SettingsRow<Trailing: View>: View {
    let icon: String
    let title: String
    var caption: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(NoraFont.body).foregroundStyle(Palette.textPrimary)
                if let caption {
                    Text(caption).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            trailing
                .font(NoraFont.body)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
        }
        .frame(minHeight: 32)
        .contentShape(.rect)
    }
}

extension SettingsRow where Trailing == SettingsValue {
    init(icon: String, title: String, caption: String? = nil, value: String? = nil) {
        self.init(icon: icon, title: title, caption: caption) { SettingsValue(text: value) }
    }
}

struct SettingsValue: View {
    let text: String?
    var body: some View {
        if let text { Text(text).monospacedDigit() }
    }
}

/// A trailing chevron for rows that open a sheet, so they read like the rows that
/// push a screen.
struct SettingsChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Palette.textTertiary)
    }
}

extension View {
    /// Settings list chrome: Nora's canvas behind native grouped rows.
    func settingsList() -> some View {
        listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Palette.canvas)
    }
}

// MARK: - Appearance

struct AppearanceView: View {
    @Environment(AppModel.self) private var model
    @State private var importing = false
    @State private var hasCustomModel = Ring3DScene.customModelURL != nil
    @AppStorage("ring.keepModelMaterials") private var keepModelMaterials = false

    var body: some View {
        @Bindable var model = model
        List {
            Section {
                Ring3DView(finish: model.finish, shape: model.shape, usSize: model.ringSize,
                           interactive: false, modelRevision: model.modelRevision)
                    .ringEdgeFade()
                    .frame(height: 220)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .accessibilityHidden(true)
            }

            Section("Finish") {
                FinishPicker(selection: $model.finish)
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
            }
            .listRowBackground(Palette.surface)

            Section("Model and size") {
                Picker("Model", selection: $model.shape) {
                    ForEach(RingModel.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(hasCustomModel)
                SizeStepper(size: $model.ringSize, range: model.shape.sizes)
            }
            .listRowBackground(Palette.surface)

            Section {
                Button { importing = true } label: {
                    SettingsRow(icon: "cube", title: hasCustomModel ? "Replace 3D model" : "Use your own 3D model",
                                caption: hasCustomModel ? Ring3DScene.customModelURL?.lastPathComponent : nil)
                }
                if hasCustomModel {
                    Toggle("Keep the model's own materials", isOn: $keepModelMaterials)
                        .onChange(of: keepModelMaterials) { _, _ in model.modelRevision += 1 }
                    Button("Remove 3D model", role: .destructive) {
                        Ring3DScene.removeCustomModel()
                        hasCustomModel = false
                        model.modelRevision += 1
                    }
                }
            } footer: {
                Text("USDZ, SCN, DAE or OBJ. Stays on this iPhone.")
            }
            .listRowBackground(Palette.surface)
        }
        .settingsList()
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .ringFinish(model.finish)
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.usdz, .threeDContent, .sceneKitScene, .data]) { result in
            guard case .success(let url) = result else { return }
            do {
                try Ring3DScene.importCustomModel(from: url)
                hasCustomModel = true
                model.modelRevision += 1
            } catch {
                model.banner = error.localizedDescription
            }
        }
    }
}

// MARK: - In the background

struct BackgroundModeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var connection = model.connection
        List {
            Section {
                Picker("In the background", selection: $connection.backgroundMode) {
                    ForEach(RingConnection.BackgroundMode.allCases) { Text($0.settingsTitle).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } footer: {
                Text(connection.backgroundMode.settingsDetail)
            }
            .listRowBackground(Palette.surface)
        }
        .settingsList()
        .navigationTitle("In the background")
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension RingConnection.BackgroundMode {
    /// Settings wording. Live itself only runs while Nora is on screen.
    var settingsTitle: String {
        switch self {
        case .stayLive: "Stay connected"
        case .saveBattery: "Save battery"
        }
    }

    var settingsDetail: String {
        switch self {
        case .stayLive: "Your ring stays connected while Nora is closed, so new readings arrive on their own."
        case .saveBattery: "Nora lets go of your ring when it's closed and syncs every so often."
        }
    }
}

// MARK: - Firmware

struct FirmwareView: View {
    let firmware: String?

    var body: some View {
        List {
            Section {
                SettingsRow(icon: "cpu", title: "Installed", value: firmware ?? "Read on next sync")
            }
            .listRowBackground(Palette.surface)
            Section {
                Text("1. Open the Oura app and let it connect to your ring.")
                Text("2. Install any update it offers, with the ring on its charger.")
                Text("3. Come back to Nora. If it can't connect, use the key from that pairing.")
            } header: {
                Text("Updating")
            } footer: {
                Text("Firmware updates come from Oura and are installed by its app.")
            }
            .font(NoraFont.callout)
            .foregroundStyle(Palette.textPrimary)
            .listRowBackground(Palette.surface)
        }
        .settingsList()
        .navigationTitle("Ring firmware")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Battery

/// Everything the battery card says, worked out once from the last week of readings.
struct BatterySummary {
    let recent: [TimedValue]
    let percent: Int?
    let charging: Bool
    let estimate: BatteryTrend?

    init(device: DeviceStatus?, now: Date = .now) {
        let cutoff = now.addingTimeInterval(-7 * 86_400)
        let recent = (device?.batteryHistory ?? []).filter { $0.date >= cutoff }
        self.recent = recent
        percent = device?.battery
        let estimate = BatteryTrend.estimate(recent, at: now)
        self.estimate = estimate
        // Charging only when the newest stretch of readings is rising.
        let latestSegmentCharging = recent.count >= 2
            && BatteryTrend.chargingSegment(from: recent[recent.count - 2], to: recent[recent.count - 1])
        charging = estimate?.charging ?? latestSegmentCharging
    }

    private var remaining: String? {
        estimate.map {
            Duration.seconds($0.remaining).formatted(
                .units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
        }
    }

    /// What's happening with the battery, without the percentage.
    var status: String? {
        if charging {
            if let remaining, estimate?.charging == true { return "Charging, about \(remaining) until full" }
            return "Charging"
        }
        if let remaining { return "About \(remaining) left" }
        if percent == 100 { return "Fully charged" }
        return nil
    }

    /// One line: "62% · About 3 days left", "Charging · about 40m until full".
    var headline: String {
        if charging, let status { return status }
        guard let percent else { return "–" }
        return status.map { "\(percent)%, \($0.prefix(1).lowercased() + $0.dropFirst())" } ?? "\(percent)%"
    }

    /// For a settings row: one short value ("72%" or "Charging").
    var short: String {
        if charging { return "Charging" }
        return percent.map { "\($0)%" } ?? "–"
    }

    /// A battery glyph for a percentage.
    static func symbol(for percent: Int) -> String {
        switch percent {
        case ..<13: "battery.0percent"
        case ..<38: "battery.25percent"
        case ..<63: "battery.50percent"
        case ..<88: "battery.75percent"
        default: "battery.100percent"
        }
    }

    var lastReading: Date? { recent.last?.date }

    var symbol: String {
        if charging { return "battery.100percent.bolt" }
        switch percent ?? 0 {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    var accessibilityLabel: String {
        var parts = ["Battery", headline]
        if let lastReading {
            parts.append("Last reading \(lastReading.formatted(.relative(presentation: .named)))")
        }
        return parts.joined(separator: ", ")
    }
}

struct BatteryDetailView: View {
    let device: DeviceStatus?

    var body: some View {
        let summary = BatterySummary(device: device)
        List {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Figure(value: summary.percent.map(String.init) ?? "–", unit: "%", size: 40)
                        if let status = summary.status {
                            Text(status).font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(summary.accessibilityLabel)
                    if summary.recent.count > 1 {
                        RingBatteryChart(points: summary.recent)
                    }
                }
                .padding(.vertical, 8)
            } footer: {
                Text("The last seven days. Brighter stretches are charging.")
            }
            .listRowBackground(Palette.surface)
        }
        .settingsList()
        .navigationTitle("Battery")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct RingBatteryChart: View {
    let points: [TimedValue]
    @State private var selection: Date?

    private var scrubbed: TimedValue? { points.nearest(to: selection, within: 6 * 3_600) }

    private struct Segment: Identifiable {
        let id: Int
        let earlier: TimedValue
        let later: TimedValue
        let charging: Bool
    }

    private var segments: [Segment] {
        zip(points, points.dropFirst()).enumerated().compactMap { index, pair in
            guard pair.1.date.timeIntervalSince(pair.0.date) <= 6 * 3_600 else { return nil }
            return Segment(id: index, earlier: pair.0, later: pair.1,
                           charging: BatteryTrend.chargingSegment(from: pair.0, to: pair.1))
        }
    }

    var body: some View {
        Chart {
            ForEach(segments) { segment in
                mark(segment.earlier, in: segment)
                mark(segment.later, in: segment)
            }
            if let s = scrubbed {
                ScrubMarks(reading: s, tint: Palette.textPrimary) {
                    ScrubCallout(value: "\(Int(s.value.rounded()))", unit: "%",
                                 caption: s.date.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
                }
            } else if let latest = points.last {
                PointMark(x: .value("Time", latest.date), y: .value("Battery percent", latest.value))
                    .foregroundStyle(Palette.textPrimary)
                    .symbolSize(30)
            }
        }
        .chartXSelection(value: $selection)
        .scrubFeedback(scrubbed?.date)
        .chartYScale(domain: 0.0...100.0)
        .chartYAxis {
            AxisMarks(position: .trailing, values: [0.0, 50.0, 100.0]) {
                AxisGridLine().foregroundStyle(Palette.hairline)
                AxisValueLabel().foregroundStyle(Palette.textSecondary)
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) {
                AxisValueLabel().foregroundStyle(Palette.textSecondary)
            }
        }
        .frame(height: 120)
        .accessibilityLabel("Battery level over the last seven days")
    }

    private func mark(_ reading: TimedValue, in segment: Segment) -> some ChartContent {
        LineMark(
            x: .value("Time", reading.date),
            y: .value("Battery percent", reading.value),
            series: .value("Interval", String(segment.id))
        )
        .foregroundStyle(segment.charging ? Palette.good : Palette.textSecondary)
        .lineStyle(StrokeStyle(lineWidth: segment.charging ? 2.5 : 2, lineCap: .round))
    }
}
