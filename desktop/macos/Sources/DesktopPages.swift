import Charts
import SwiftUI

struct DataCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !title.isEmpty { Text(title).font(.headline) }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

struct MetricNumber: View {
    let value: String
    let unit: String?
    let title: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: value)
                if let unit { Text(unit).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct ScoreTile: View {
    let title: String
    let score: Score
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        DataCard(title) {
            MetricNumber(value: score.value.map(String.init) ?? "–", unit: nil, title: score.verdict)
            ProgressView(value: Double(score.value ?? 0), total: 100)
                .tint(tint)
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: score.value)
                .accessibilityHidden(true)
        }
    }
}

struct Contributors: View {
    let values: [Contributor]
    var title = "Contributors"

    var body: some View {
        if !values.isEmpty {
            DataCard(title) {
                ForEach(values) { value in
                    VStack(alignment: .leading, spacing: 5) {
                        LabeledContent(value.title, value: value.value)
                        ProgressView(value: value.fraction.clamped(to: 0 ... 1)).tint(value.status.1)
                            .accessibilityLabel(value.status.0)
                    }
                }
            }
        }
    }
}

struct TimeSeries: View {
    let series: [TimedValue]
    let tint: Color
    var unit: String?
    var baseline: Double?
    var bars = false
    var emphasizes: Date?
    var digits = 0
    @State private var selection: Date?

    var body: some View {
        if series.isEmpty {
            Text("No readings available").foregroundStyle(.secondary).frame(minHeight: 48)
        } else {
            let ordered = series.sorted { $0.date < $1.date }
            let selected = selection.flatMap { time in
                ordered.min { abs($0.date.timeIntervalSince(time)) < abs($1.date.timeIntervalSince(time)) }
            }
            Chart {
                if let baseline {
                    RuleMark(y: .value("Usual", baseline))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(ordered.enumerated()), id: \.offset) { _, point in
                    if bars {
                        BarMark(x: .value("Day", point.date, unit: .day), y: .value("Reading", point.value))
                            .foregroundStyle(tint.opacity(emphasizes == nil || point.date == emphasizes ? 0.95 : 0.45))
                    } else if ordered.count == 1 {
                        PointMark(x: .value("Time", point.date), y: .value("Reading", point.value))
                            .foregroundStyle(tint)
                    } else {
                        LineMark(x: .value("Time", point.date), y: .value("Reading", point.value))
                            .interpolationMethod(.monotone)
                            .foregroundStyle(tint)
                    }
                }
                if let selected {
                    RuleMark(x: .value("Selected", selected.date)).foregroundStyle(.secondary.opacity(0.5))
                    PointMark(x: .value("Time", selected.date), y: .value("Reading", selected.value))
                        .foregroundStyle(.primary)
                }
            }
            .frame(height: 125)
            .chartXSelection(value: $selection)
            .chartYScale(domain: .automatic(includesZero: bars))

            if let shown = selected ?? ordered.last {
                HStack {
                    Text(Format.number(shown.value, digits: digits) + (unit.map { " " + $0 } ?? ""))
                        .foregroundStyle(tint)
                    Text(shown.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }
}

struct SleepChart: View {
    let night: SleepNight

    var body: some View {
        Chart(Array(night.segments.enumerated()), id: \.offset) { entry in
            RectangleMark(
                xStart: .value("Start", entry.element.start), xEnd: .value("End", entry.element.end),
                yStart: .value("Stage", Double(entry.element.stage.rawValue)),
                yEnd: .value("Stage", Double(entry.element.stage.rawValue) + 0.75)
            )
            .foregroundStyle(entry.element.stage.color)
        }
        .chartYScale(domain: 0.0 ... 4.0)
        .chartYAxis(.hidden)
        .frame(height: 95)
    }
}

struct TrendsPage: View {
    let snapshot: HealthSnapshot?
    @State private var range = 14

    var body: some View {
        if let snapshot, !snapshot.days.isEmpty {
            let b = snapshot.baselines
            Picker("Range", selection: $range) {
                Text("2 weeks").tag(14)
                Text("Month").tag(30)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 260)
            trend("Readiness", color: Palette.good, key: \.readinessValue)
            trend("Heart rate variability", color: Palette.stageREM, key: \.hrv, unit: "ms", baseline: b.hrv)
            trend("Resting heart rate", color: Palette.heart, key: \.restingHR, unit: "bpm", baseline: b.restingHR)
            trend("Sleep duration", color: Palette.stageLight, key: \.sleepHours, unit: "h", baseline: b.sleepHours, digits: 1)
            trend("Temperature change", color: .purple, key: \.temperatureDelta, unit: "°C", baseline: 0, digits: 1)
            trend("Respiratory rate", color: .mint, key: \.respiratoryRate, unit: "br/min", baseline: b.respiratoryRate, digits: 1)
            trend("Oxygen", color: .teal, key: \.spo2, unit: "%")
            if snapshot.days.suffix(range).contains(where: { $0.averageStress != nil }) {
                trend("Daytime stress", color: Palette.attention, key: \.averageStress)
            }
            trend("Steps", color: Palette.caution, key: \.steps, bars: true)
        } else {
            ContentUnavailableView("No trends yet", systemImage: "chart.xyaxis.line")
                .frame(minHeight: 335)
        }
    }

    private func trend(_ title: String, color: Color, key: KeyPath<DayRecord, Double?>,
                       unit: String? = nil, baseline: Double? = nil, digits: Int = 0, bars: Bool = false) -> some View
    {
        let points = snapshot?.days.suffix(range).compactMap { day in
            day[keyPath: key].map { TimedValue(date: day.date, value: $0) }
        } ?? []
        return DataCard(title) {
            if let baseline, !points.isEmpty {
                Text("Baseline \(Format.number(baseline, digits: digits))\(unit.map { " " + $0 } ?? "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TimeSeries(series: points, tint: color, unit: unit, baseline: baseline, bars: bars, digits: digits)
        }
    }
}

@MainActor
struct LivePage: View {
    var model: DesktopModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let reduceMotion = self.reduceMotion
        if model.archive != nil {
            ContentUnavailableView("History file is open", systemImage: "doc")
        } else if model.needsSetup {
            ContentUnavailableView("Set up a connection to go live", systemImage: "waveform.path")
        } else {
            DataCard("") {
                VStack(alignment: .center, spacing: 12) {
                    ZStack {
                        Circle().strokeBorder(Palette.heart.opacity(0.14), lineWidth: 10)
                        if let beat = model.feed.last {
                            Circle()
                                .trim(from: 0, to: ((beat.bpm - 30) / 150).clamped(to: 0.04 ... 1))
                                .stroke(Palette.heart, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: beat.bpm)
                        }
                        VStack(spacing: 3) {
                            Text(Format.number(model.feed.last?.bpm))
                                .font(.system(size: 48, weight: .semibold, design: .rounded).monospacedDigit())
                                .contentTransition(reduceMotion ? .identity : .numericText())
                                .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: model.feed.last?.bpm)
                            Text("BPM").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 145, height: 145)
                    .keyframeAnimator(initialValue: 1.0, trigger: model.feed.beatCount) { content, scale in
                        content.scaleEffect(reduceMotion ? 1 : scale)
                    } keyframes: { _ in
                        CubicKeyframe(1.025, duration: 0.12)
                        CubicKeyframe(1.0, duration: 0.24)
                    }
                    Label(model.status, systemImage: "waveform.path")
                        .font(.callout).foregroundStyle(Palette.heart)
                    if model.feed.state == .streaming, let bpm = model.feed.last?.bpm {
                        Text(heartRateLevel(bpm)).font(.caption).foregroundStyle(.secondary)
                    }
                    if model.feed.state != .streaming, let date = model.feed.last?.date {
                        Text("Last reading").font(.caption).foregroundStyle(.secondary)
                        Text(date, style: .relative).font(.caption).foregroundStyle(.secondary)
                    }
                    if model.canToggleLive {
                        Button(model.connection.liveEnabled ? "Pause Live" : "Resume Live", action: model.toggleLive)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            DataCard("Recent heart rate") {
                if model.feed.samples.count > 1 {
                    LiveTrace(samples: model.feed.samples, color: Palette.heart).frame(height: 85)
                } else {
                    Text("Waiting for readings").foregroundStyle(.secondary)
                }
            }
            DataCard("Live metrics") {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        MetricNumber(value: Format.number(model.feed.last?.hrv), unit: "ms", title: "HRV")
                        if let note = hrvContext { Text(note).font(.caption).foregroundStyle(.secondary) }
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        MetricNumber(value: Format.number(model.feed.last?.stress), unit: nil, title: "Stress")
                        if let score = model.feed.last?.stress {
                            Text(stressLevel(score)).font(.caption).foregroundStyle(.secondary)
                            ProgressView(value: score.clamped(to: 0 ... 100), total: 100).tint(Palette.attention)
                        }
                    }
                }
            }
            if model.feed.stressSamples.count > 2 {
                DataCard("Recent stress") { TimeSeries(series: model.feed.stressSamples, tint: Palette.attention) }
            }
        }
    }

    private func heartRateLevel(_ bpm: Double) -> String {
        let resting = model.snapshot?.baselines.restingHR ?? Baselines.population.restingHR
        switch bpm - resting {
        case ..<12: return "Resting"
        case ..<35: return "Light"
        case ..<60: return "Moderate"
        case ..<85: return "Hard"
        default: return "Peak"
        }
    }

    private var hrvContext: String? {
        guard let hrv = model.feed.last?.hrv, let snapshot = model.snapshot, snapshot.baselines.hrv > 0,
              snapshot.days.contains(where: { $0.hrv != nil }) else { return nil }
        let difference = (hrv / snapshot.baselines.hrv - 1) * 100
        if abs(difference) < 0.5 { return "Near your baseline" }
        return "\(Format.number(abs(difference)))% \(difference > 0 ? "above" : "below") your baseline"
    }

    private func stressLevel(_ score: Double) -> String {
        switch score {
        case ..<25: "Restored"
        case ..<50: "Relaxed"
        case ..<75: "Engaged"
        default: "Stressed"
        }
    }
}

@MainActor
struct RingPage: View {
    @Bindable var model: DesktopModel
    @State private var selected: UUID?
    @State private var key = ""
    @State private var mint = false
    @State private var showForget = false

    var body: some View {
        HStack(spacing: 16) {
            DesktopRingPreview(tint: Palette.heart)
                .frame(width: 126, height: 112)
            VStack(alignment: .leading, spacing: 5) {
                Text(model.snapshot?.device.name ?? "Oura Ring").font(.largeTitle.weight(.semibold))
                Text(model.status).foregroundStyle(.secondary)
            }
            Spacer()
        }

        if let device = model.snapshot?.device {
            DesktopBatteryCard(device: device)
        }

        if model.archive != nil {
            Button("Return to Connection") { Task { await model.openRingHistory() } }
        } else if model.source == .relay {
            DataCard("iPhone relay") {
                if let date = model.relayHistoryDate { LabeledContent("History received", value: Format.relative(date)) }
                if let problem = model.relayProblem { Text(problem).font(.callout).foregroundStyle(.secondary) }
                SettingsLink { Text("Connection Settings…") }
            }
        } else if model.archive == nil && model.paired {
            DataCard("Connection") {
                if let firmware = model.snapshot?.device.firmware {
                    LabeledContent("Firmware", value: firmware)
                }
                LabeledContent("Last sync", value: Format.relative(model.connection.lastSync))
                LabeledContent("Last seen", value: Format.relative(model.locator.lastSeen))
                LabeledContent("Bluetooth signal", value: model.signal.map { "\(Int($0)) dBm" } ?? "Unavailable")
                Picker("When Nora is in the background", selection: Binding(
                    get: { model.connection.backgroundMode }, set: { model.connection.backgroundMode = $0 }
                )) {
                    Text("Stay Live").tag(RingConnection.BackgroundMode.stayLive)
                    Text("Save Battery").tag(RingConnection.BackgroundMode.saveBattery)
                }
                .pickerStyle(.segmented)
                Button("Forget Ring…", role: .destructive) { showForget = true }
            }
            .task {
                while !Task.isCancelled {
                    await model.sampleSignal()
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
        } else if model.archive == nil {
            DataCard("Set up your ring") {
                HStack {
                    Text(model.discovery.status).foregroundStyle(.secondary)
                    Spacer()
                    if model.discovery.scanning { ProgressView().controlSize(.small) }
                    Button("Search", action: model.discovery.start).disabled(model.busy)
                }
                SettingsLink { Text("Connection Settings…") }
                if !model.discovery.candidates.isEmpty {
                    Picker("Ring", selection: $selected) {
                        Text("Select a ring").tag(UUID?.none)
                        ForEach(model.discovery.candidates) { ring in
                            Text(ring.name + (ring.signal == 0 ? "" : " · \(ring.signal) dBm")).tag(Optional(ring.id))
                        }
                    }
                    Toggle("The ring has already been factory reset", isOn: $mint)
                    if !mint {
                        SecureField("32-character ring key", text: $key)
                    }
                    Button(model.busy ? "Connecting…" : "Connect") {
                        guard let ring = model.discovery.candidates.first(where: { $0.id == selected }) else { return }
                        let acceptedKey = mint ? nil : Keychain.normalized(key)
                        Task {
                            await model.pair(ring, key: acceptedKey)
                            if model.paired { key = "" }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected == nil || model.busy || (!mint && Keychain.normalized(key) == nil))
                }
            }
        }

        DataCard("Local history") {
            HStack {
                Button("Open History…", action: model.chooseArchive)
                Button("Save Backup…", action: model.backup).disabled(!model.hasHistory)
            }
            HStack {
                Button("Export Research Data…", action: model.exportResearch).disabled(!model.hasHistory)
                Button("Check Integrity", action: model.checkHistory).disabled(!model.hasHistory)
            }
        }
        .confirmationDialog("Forget this ring on this Mac?", isPresented: $showForget) {
            Button("Forget Ring", role: .destructive, action: model.forgetRing)
        } message: {
            Text("This removes the saved connection and key. Your local history stays on the Mac.")
        }
    }
}

@MainActor
struct DesktopSettings: View {
    @Bindable var model: DesktopModel
    @State private var relayURL = ""
    @State private var relayToken = ""
    @State private var manualSetup = false

    var body: some View {
        Form {
            DesktopMCPSettings()
            Section("Developer") {
                Toggle("Enable iPhone relay", isOn: Binding(
                    get: { model.developerRelayEnabled }, set: { model.setDeveloperRelayEnabled($0) }
                ))
                .disabled(model.busy)
                if model.developerRelayEnabled {
                    Picker("Source", selection: Binding(get: { model.source }, set: { model.setSource($0) })) {
                        ForEach(DesktopSource.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .disabled(model.busy)
                    HStack {
                        Button("Find Relay") { Task { await model.findRelay() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.busy || model.findingRelays)
                        if model.findingRelays { ProgressView().controlSize(.small) }
                    }
                    ForEach(model.discoveredRelays) { candidate in
                        Button("Connect to \(candidate.label)") { model.connectRelay(candidate) }
                    }
                    if let message = model.relaySearchMessage { Text(message).foregroundStyle(.secondary) }
                    DisclosureGroup("Manual Setup", isExpanded: $manualSetup) {
                        Button("Import Relay Settings…", action: model.importRelaySettings).disabled(model.busy)
                        TextField("Tailnet HTTPS URL", text: $relayURL, prompt: Text("https://device.tailnet.ts.net"))
                        SecureField("Read token", text: $relayToken,
                                    prompt: Text(model.relayURL.isEmpty ? "Read token" : "Saved token"))
                        Button("Save and Connect") {
                            if model.configureRelay(url: relayURL, token: relayToken) { relayToken = "" }
                        }
                        .disabled(model.busy)
                    }
                    if let problem = model.relayProblem { Text(problem).foregroundStyle(.secondary) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 450)
        .onAppear { relayURL = model.relayURL }
        .onChange(of: model.relayURL) { relayURL = model.relayURL }
        .alert("Nora", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
}
