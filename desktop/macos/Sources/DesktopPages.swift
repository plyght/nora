import AppKit
import Charts
import SwiftUI

/// A sentence-case header for content that isn't a single card (the vitals grid).
struct SectionHeader: View {
    let title: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(NoraFont.title).foregroundStyle(Palette.textPrimary)
            Spacer()
            if let detail { Text(detail).font(NoraFont.caption).foregroundStyle(Palette.textSecondary) }
        }
        .padding(.horizontal, 2)
    }
}

private let tileColumns = [GridItem(.adaptive(minimum: 180), spacing: 12)]

// MARK: - Today

struct TodayPage: View {
    let day: DayRecord
    let snapshot: HealthSnapshot
    @State private var focus = DesktopScore.readiness

    var body: some View {
        Digest(day: day, baselines: snapshot.baselines)
            .padding(.bottom, 4)

        HStack(alignment: .center, spacing: 40) {
            ScoreRings(day: day, focus: $focus, size: 196)
            // Fills the rest of the row, so the scores line up with the cards' right edge.
            ScoreSwitcher(day: day, focus: $focus)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .staggered(1)

        DataCard("Your day") { DayTimeline(day: day) }
            .staggered(2)

        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Vitals", detail: "Last night")
            LazyVGrid(columns: tileColumns, spacing: 12) {
                MetricTile(symbol: "heart", tint: Palette.heart, label: "Resting heart rate",
                           value: Format.number(day.restingHR), unit: "bpm", series: snapshot.trend(\.restingHR),
                           footnote: baselineNote(day.restingHR, snapshot.baselines.restingHR, unit: "bpm"),
                           vital: .restingHR)
                MetricTile(symbol: "leaf", tint: Palette.readiness, label: "HRV",
                           value: Format.number(day.hrv), unit: "ms", series: snapshot.trend(\.hrv),
                           footnote: baselineNote(day.hrv, snapshot.baselines.hrv, unit: "ms"),
                           vital: .hrv)
                MetricTile(symbol: "thermometer.medium", tint: Palette.temperature, label: "Temperature",
                           value: Format.temperatureDelta(day.temperatureDelta), unit: Preferences.temperature.symbol, series: snapshot.trend(\.temperatureDelta),
                           footnote: day.temperatureDelta == nil ? "Needs a few nights of data" : "Against your baseline",
                           vital: .temperature)
                MetricTile(symbol: "drop", tint: Palette.oxygen, label: "Blood oxygen",
                           value: Format.number(day.spo2), unit: "%", series: snapshot.trend(\.spo2),
                           footnote: "Overnight average", vital: .spo2)
            }
        }
        .staggered(3)

        Contributors(values: focus.value(for: day).contributors, title: "\(focus.rawValue) contributors", tint: focus.tint)
            .staggered(4)
    }

    private func baselineNote(_ value: Double?, _ baseline: Double, unit: String) -> String {
        guard let value else { return "No reading" }
        let difference = value - baseline
        if abs(difference) < 1 { return "At your baseline" }
        return "\(Format.signed(difference, digits: 0)) \(unit) against baseline"
    }
}

// MARK: - Sleep

struct SleepPage: View {
    let day: DayRecord
    let night: SleepNight
    @State private var replay: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let score = day.availableSleepScore
        Digest(markup: Sentences.sleep(night, day: day))
            .padding(.bottom, 4)
        HStack(alignment: .center, spacing: 36) {
            ContributorGauge(segments: score.contributors, weights: [0.35, 0.15, 0.15, 0.15, 0.10, 0.10],
                             tint: Palette.sleep, diameter: 196) {
                VStack(spacing: 2) {
                    Text(Format.duration(night.totalSleep))
                        .font(NoraFont.hero(36)).heroTracking(36)
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text("Asleep").sectionLabel()
                }
                .padding(.horizontal, 28)
            }
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 28) {
                    HeroStat(title: "Score", value: score.value.map(String.init) ?? "–")
                    HeroStat(title: "In bed", value: Format.duration(night.timeInBed))
                    HeroStat(title: "Efficiency",
                             value: night.efficiency?.formatted(.percent.precision(.fractionLength(0))) ?? "–")
                }
                ContributorHint(segments: score.contributors)
                if night.isEstimated {
                    Text("Stages estimated from heart rate and motion")
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        DataCard("Stages", detail: "\(night.start.formatted(.dateTime.hour().minute())) – \(night.end.formatted(.dateTime.hour().minute()))") {
            if night.segments.isEmpty {
                Text("Sleep stages are unavailable for this night.")
                    .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
            } else {
                Hypnogram(night: night, reveal: reduceMotion ? 1 : replay)
                    .frame(height: 132)
                    .task(id: night.id) {
                        replay = 0
                        withAnimation(.timingCurve(0.45, 0, 0.25, 1, duration: 2.4)) { replay = 1 }
                    }
                if night.hasCompleteStaging {
                    StageBreakdown(night: night).padding(.top, 4)
                }
            }
        }
        .staggered(1)

        DataCard("Overnight") {
            nightSignal(night.heartRateIsInBedPulse ? "Heart rate in bed" : "Heart rate",
                        highlight: night.lowestHR.map { "Lowest \(Format.number($0)) bpm" },
                        values: night.heartRate, tint: Palette.heart, unit: "bpm")
            Spacer().frame(height: 6) // space, not a hairline
            nightSignal("HRV", highlight: night.averageHRV.map { "Average \(Format.number($0)) ms" },
                        values: night.hrv, tint: Palette.readiness, unit: "ms")
        }
        .staggered(2)

        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Details")
            LazyVGrid(columns: tileColumns, spacing: 12) {
                MetricTile(symbol: "moon", tint: Palette.sleep, label: "Time to fall asleep",
                           value: Format.number(night.latency.map { $0 / 60 }), unit: "min")
                MetricTile(symbol: "wind", tint: Palette.oxygen, label: "Breathing",
                           value: Format.number(night.respiratoryRate, digits: 1), unit: "br/min", vital: .respiratoryRate)
                MetricTile(symbol: "drop", tint: Palette.oxygen, label: "Blood oxygen",
                           value: Format.number(night.spo2), unit: "%", vital: .spo2)
                MetricTile(symbol: "thermometer.medium", tint: Palette.temperature, label: "Temperature",
                           value: Format.temperatureDelta(night.temperatureDelta), unit: Preferences.temperature.symbol,
                           vital: .temperature)
            }
        }
        .staggered(3)

        Contributors(values: score.contributors, title: "Sleep contributors", tint: Palette.sleep)
            .staggered(4)
    }

    @ViewBuilder
    private func nightSignal(_ title: String, highlight: String?, values: [TimedValue], tint: Color, unit: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(NoraFont.callout.weight(.medium)).foregroundStyle(Palette.textPrimary)
            Spacer()
            if let highlight { Text(highlight).font(NoraFont.caption.monospacedDigit()).foregroundStyle(Palette.textSecondary) }
        }
        TimeSeries(series: values, tint: tint, unit: unit, height: 100)
    }
}

// MARK: - Activity

struct ActivityPage: View {
    let day: DayRecord
    let activity: ActivityDay
    let snapshot: HealthSnapshot

    var body: some View {
        Digest(markup: Sentences.activity(activity, day: day))
            .padding(.bottom, 4)
        HStack(alignment: .center, spacing: 36) {
            ContributorGauge(segments: day.activityScore.contributors, weights: [0.4, 0.3, 0.15, 0.15],
                             tint: Palette.activity, diameter: 196) {
                VStack(spacing: 2) {
                    Text(activity.steps.formatted())
                        .font(NoraFont.hero(36)).heroTracking(36)
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text("Steps").sectionLabel()
                }
                .padding(.horizontal, 28)
            }
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 28) {
                    HeroStat(title: "Active", value: Format.energy(activity.activeKcal))
                    if activity.goalKcal > 0 {
                        HeroStat(title: "Goal",
                                 value: activity.goalProgress.formatted(.percent.precision(.fractionLength(0))))
                    }
                    HeroStat(title: "Distance", value: Format.distance(activity.distanceMeters))
                }
                ContributorHint(segments: day.activityScore.contributors)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        DataCard("Movement", detail: "By hour") { MovementChart(samples: activity.intensity) }
            .staggered(1)

        DataCard("Workouts") {
            if activity.workouts.isEmpty {
                Text("No workouts detected").font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
            } else {
                ForEach(activity.workouts) { DesktopWorkoutRow(workout: $0) }
            }
        }
        .staggered(2)

        DataCard("Steps", detail: "Last 14 days") {
            let steps = snapshot.days.suffix(14).compactMap { day in
                day.steps.map { TimedValue(date: day.date, value: $0) }
            }
            TimeSeries(series: steps, tint: Palette.activity, unit: "steps", baseline: Double(Preferences.stepGoal),
                       bars: true, emphasizes: day.date)
        }
        .staggered(3)

        Contributors(values: day.activityScore.contributors, title: "Activity contributors", tint: Palette.activity)
            .staggered(4)
    }
}

// MARK: - Trends

struct TrendsPage: View {
    let snapshot: HealthSnapshot?
    /// Days shown; chosen in the toolbar (the window owns it, so the subtitle can say it).
    let range: Int

    static let ranges = [14, 30, 90]
    static func rangeName(_ days: Int) -> String {
        days == 14 ? "Last 2 weeks" : days == 30 ? "Last month" : "Last 3 months"
    }
    static func shortName(_ days: Int) -> String {
        days == 14 ? "2W" : days == 30 ? "1M" : "3M"
    }

    var body: some View {
        if let snapshot, !snapshot.days.isEmpty {
            let baselines = snapshot.baselines
            let days = Array(snapshot.days.suffix(range))
            trend("Readiness", days, color: Palette.readiness, key: \.readinessValue)
            trend("Heart rate variability", days, color: Palette.readiness, key: \.hrv, unit: "ms", baseline: baselines.hrv)
            trend("Resting heart rate", days, color: Palette.heart, key: \.restingHR, unit: "bpm", baseline: baselines.restingHR)
            trend("Sleep", days, color: Palette.sleep, key: \.sleepHours, unit: "h", baseline: baselines.sleepHours, digits: 1)
            trend("Temperature", days, color: Palette.temperature, key: \.temperatureDelta, unit: Preferences.temperature.symbol, baseline: 0, digits: 1,
                  scale: Preferences.temperature.delta(fromCelsius: 1))
            trend("Breathing", days, color: Palette.oxygen, key: \.respiratoryRate, unit: "br/min",
                  baseline: baselines.respiratoryRate, digits: 1)
            trend("Blood oxygen", days, color: Palette.oxygen, key: \.spo2, unit: "%")
            if days.contains(where: { $0.averageStress != nil }) {
                trend("Daytime stress", days, color: Palette.stress, key: \.averageStress)
            }
            trend("Steps", days, color: Palette.activity, key: \.steps, baseline: Double(Preferences.stepGoal), bars: true)
        } else {
            ContentUnavailableView("No trends yet", systemImage: "chart.xyaxis.line",
                                   description: Text("Trends appear after a few nights with your ring."))
                .frame(minHeight: 335)
        }
    }

    private func trend(_ title: String, _ days: [DayRecord], color: Color, key: KeyPath<DayRecord, Double?>,
                       unit: String? = nil, baseline: Double? = nil, digits: Int = 0, bars: Bool = false,
                       scale: Double = 1) -> some View
    {
        let points = days.compactMap { day in day[keyPath: key].map { TimedValue(date: day.date, value: $0 * scale) } }
        let detail = baseline.flatMap { value in
            points.isEmpty ? nil : "\(bars ? "Goal" : "Usual") \(Format.number(value, digits: digits))\(unit.map { " " + $0 } ?? "")"
        }
        return DataCard(title, detail: detail) {
            TimeSeries(series: points, tint: color, unit: unit, baseline: baseline, bars: bars, digits: digits,
                       dailySpan: days.count)
        }
    }
}

// MARK: - Live

@MainActor
struct LivePage: View {
    var model: DesktopModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if model.archive != nil {
            ContentUnavailableView("Live is off while a history file is open", systemImage: "doc")
                .frame(minHeight: 335)
        } else if model.needsSetup {
            ContentUnavailableView("Connect your ring to go live", systemImage: "waveform.path",
                                   description: Text("Pair it on the Ring page, or connect your iPhone in Settings."))
                .frame(minHeight: 335)
        } else {
            let last = model.feed.last
            let streaming = model.feed.state == .streaming
            // One hero: the beating gauge with its status, and the last 90 seconds
            // filling the rest of the row (no empty half-card).
            DataCard("") {
                HStack(alignment: .center, spacing: 36) {
                    RingGauge(progress: last.map { ($0.bpm - 30) / 150 } ?? 0, tint: Palette.heart, lineWidth: 12) {
                        VStack(spacing: 2) {
                            Text(Format.number(last?.bpm))
                                .font(NoraFont.hero(46)).heroTracking(46)
                                .foregroundStyle(streaming ? Palette.textPrimary : Palette.textSecondary)
                                .contentTransition(reduceMotion ? .identity : .numericText())
                            Text("bpm").sectionLabel()
                        }
                    }
                    .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: last?.bpm)
                    .frame(width: 176, height: 176)
                    .keyframeAnimator(initialValue: 1.0, trigger: model.feed.beatCount) { [reduceMotion] content, scale in
                        content.scaleEffect(reduceMotion ? 1 : scale)
                    } keyframes: { _ in
                        CubicKeyframe(1.02, duration: 0.12)
                        CubicKeyframe(1.0, duration: 0.24)
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle().fill(streaming ? Palette.heart : Palette.textSecondary).frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.status).font(NoraFont.callout.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                                if streaming, let bpm = last?.bpm {
                                    Text(heartRateLevel(bpm)).font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                                } else if let date = last?.date {
                                    Text("Last reading \(Text(date, style: .relative)) ago")
                                        .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                                }
                            }
                            Spacer(minLength: 8)
                            if model.canToggleLive {
                                Button(model.connection.liveEnabled ? "Pause" : "Resume", action: model.toggleLive)
                                    .controlSize(.small)
                            }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Last 90 seconds").font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                            if model.feed.samples.count > 1 {
                                LiveTrace(samples: model.feed.samples, color: Palette.heart).frame(height: 110)
                            } else {
                                Text("Waiting for readings")
                                    .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                                    .frame(maxWidth: .infinity, minHeight: 110, alignment: .center)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }

            // Two equal columns, spanning the page like the card above.
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    MetricTile(symbol: "leaf", tint: Palette.readiness, label: "HRV",
                               value: Format.number(last?.hrv), unit: "ms", footnote: hrvContext)
                    MetricTile(symbol: "waveform.path.ecg", tint: Palette.stress, label: "Stress",
                               value: Format.number(last?.stress), footnote: last?.stress.map(stressLevel))
                }
            }

            if model.feed.stressSamples.count > 2 {
                DataCard("Recent stress") { TimeSeries(series: model.feed.stressSamples, tint: Palette.stress, height: 130) }
            }
        }
    }

    private func heartRateLevel(_ bpm: Double) -> String {
        let resting = model.snapshot?.baselines.restingHR ?? Baselines.population.restingHR
        switch bpm - resting {
        case ..<12: return "Resting"
        case ..<35: return "Light effort"
        case ..<60: return "Moderate effort"
        case ..<85: return "Hard effort"
        default: return "Peak effort"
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

// MARK: - Ring

@MainActor
struct RingPage: View {
    @Bindable var model: DesktopModel
    @State private var selected: UUID?
    @State private var key = ""
    @State private var mint = false
    @State private var showForget = false

    var body: some View {
        HStack(spacing: 18) {
            // The same rendered ring as the app icon, as an icon tile.
            Group {
                if let art = Bundle.main.image(forResource: "RingArt-\(Preferences.sharedFinish)")
                    ?? Bundle.main.image(forResource: "RingArt-silver") {
                    Image(nsImage: art).resizable().interpolation(.high)
                } else {
                    Palette.surface
                }
            }
            .frame(width: 84, height: 84)
            .clipShape(.rect(cornerRadius: 19, style: .continuous))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(model.snapshot?.device.name ?? "Your ring")
                    .font(.system(size: 26, weight: .semibold)).foregroundStyle(Palette.textPrimary)
                HStack(spacing: 7) {
                    Circle().fill(model.isConnected ? Palette.good : Palette.textTertiary).frame(width: 7, height: 7)
                    Text(model.status).font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                }
            }
            Spacer()
        }

        if let device = model.snapshot?.device {
            DesktopBatteryCard(device: device)
        }

        if model.archive != nil {
            DataCard("History file") {
                Text("You're viewing a history file. Live readings and sync are paused.")
                    .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                Button("Return to my ring") { Task { await model.openRingHistory() } }
            }
        } else if model.source == .relay {
            DataCard("iPhone") {
                row("History received", Format.relative(model.relayHistoryDate))
                if let problem = model.relayProblem {
                    Text(problem).font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                }
                SettingsLink { Text("Connection settings…") }
            }
        } else if model.paired {
            DataCard("Connection") {
                if let firmware = model.snapshot?.device.firmware { row("Firmware", firmware) }
                row("Last sync", Format.relative(model.connection.lastSync))
                row("Last seen", Format.relative(model.locator.lastSeen))
                row("Signal", signalQuality)
                Spacer().frame(height: 6) // space, not a hairline
                Picker("In the background", selection: Binding(
                    get: { model.connection.backgroundMode }, set: { model.connection.backgroundMode = $0 }
                )) {
                    Text("Stay live").tag(RingConnection.BackgroundMode.stayLive)
                    Text("Save battery").tag(RingConnection.BackgroundMode.saveBattery)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Button("Forget ring…", role: .destructive) { showForget = true }
            }
            .task {
                while !Task.isCancelled {
                    await model.sampleSignal()
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                }
            }
        } else {
            setup
        }

        DataCard("Your data") {
            // Only what can be done now: with no history on this Mac (readings come
            // from the iPhone) the backup and export actions don't apply, so they
            // aren't shown greyed out.
            HStack(spacing: 10) {
                Button("Open history…", action: model.chooseArchive)
                if model.hasHistory {
                    Button("Save backup…", action: model.backup)
                    Button("Export research data…", action: model.exportResearch)
                    Button("Check history", action: model.checkHistory)
                }
            }
            Text(model.hasHistory || model.source != .relay ? "Everything Nora records stays on this Mac."
                 : "Your history lives on your iPhone. Open a history file to look through one here.")
                .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
        }
        .confirmationDialog("Forget this ring on this Mac?", isPresented: $showForget) {
            Button("Forget ring", role: .destructive, action: model.forgetRing)
        } message: {
            Text("This removes the saved connection and key. Your history stays on this Mac.")
        }
    }

    private var setup: some View {
        DataCard("Set up your ring") {
            HStack {
                Text(model.discovery.status).font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                Spacer()
                if model.discovery.scanning { ProgressView().controlSize(.small) }
                Button("Search", action: model.discovery.start).disabled(model.busy || model.discovery.scanning)
            }
            if !model.discovery.candidates.isEmpty {
                Picker("Ring", selection: $selected) {
                    Text("Select a ring").tag(UUID?.none)
                    ForEach(model.discovery.candidates) { ring in
                        Text(ring.name).tag(Optional(ring.id))
                    }
                }
                Toggle("This ring has been factory reset", isOn: $mint)
                if !mint {
                    SecureField("Ring key", text: $key, prompt: Text("32-character key"))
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
            Spacer().frame(height: 6) // space, not a hairline
            HStack {
                Text("Already using Nora on your iPhone?").font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                SettingsLink { Text("Connect your iPhone…") }
            }
        }
        .onChange(of: model.discovery.candidates) {
            if selected == nil, model.discovery.candidates.count == 1 { selected = model.discovery.candidates.first?.id }
        }
    }

    private var signalQuality: String {
        guard let signal = model.signal else { return "–" }
        switch signal {
        case (-60.0)...: return "Strong"
        case -75.0 ..< -60.0: return "Good"
        default: return "Weak"
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
            Spacer()
            Text(value).font(NoraFont.callout.monospacedDigit()).foregroundStyle(Palette.textPrimary)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Settings

@MainActor
struct DesktopSettings: View {
    @Bindable var model: DesktopModel
    @State private var phoneLink = ""
    @State private var relayURL = ""
    @State private var relayToken = ""
    @State private var confirmForget = false
    /// Pairing window of a relay running on this Mac, if one is open.
    @State private var relayPairing: DesktopRelayPairing?

    var body: some View {
        TabView {
            DesktopGeneralSettings(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }
            iPhoneTab
                .tabItem { Label("iPhone", systemImage: "iphone") }
            advancedTab
                .tabItem { Label("Advanced", systemImage: "slider.horizontal.3") }
        }
        .frame(width: 520)
        .onAppear { relayURL = model.relayURL }
        .onChange(of: model.relayURL) { relayURL = model.relayURL }
        .task {
            // The relay rewrites pairing.json when pairing opens, is used or closes.
            while !Task.isCancelled {
                let current = DesktopRelayPairing.read()
                if current != relayPairing { relayPairing = current }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .confirmationDialog("Forget this connection?", isPresented: $confirmForget) {
            Button("Forget connection", role: .destructive, action: model.forgetRelay)
        } message: {
            Text("Nora removes the connection from this Mac, along with readings it received.")
        }
    }

    // MARK: iPhone

    private var iPhoneTab: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(relayHeadline).foregroundStyle(Palette.textPrimary)
                        if let detail = relayDetail {
                            Text(detail).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                        }
                    }
                    Spacer()
                    if model.findingRelays || model.connectingPhone { ProgressView().controlSize(.small) }
                    relayButton
                }
                if !connected || DesktopRelayEndpoint(model.relayURL)?.isPhone != true {
                    Text("On your iPhone, open Nora’s Desktop settings, start sharing, then copy its pairing link.")
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                    HStack {
                        SecureField("Pairing link", text: $phoneLink, prompt: Text("Link from Nora on your iPhone"))
                            .onSubmit { if !phoneLink.isEmpty { connectPhone(phoneLink) } }
                        if phoneLink.isEmpty {
                            Button("Paste and connect") {
                                connectPhone(NSPasteboard.general.string(forType: .string) ?? "")
                            }
                        } else {
                            Button("Connect") { connectPhone(phoneLink) }
                        }
                    }
                    .disabled(relaySetupBusy)
                }
                if let message = model.relaySetupError ?? model.relaySearchMessage {
                    Text(message).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
                if !model.relayURL.isEmpty {
                    Button("Forget this connection…", role: .destructive) { confirmForget = true }
                        .disabled(relaySetupBusy)
                }
            } header: {
                Text("iPhone sharing")
            } footer: {
                Text("Your iPhone stays connected to the ring and shares its readings with this Mac over Tailscale while Nora is open on the phone.")
                    .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Advanced

    private var advancedTab: some View {
        Form {
            Section {
                HStack {
                    Button("Find relay") { Task { await model.findRelay() } }
                    Spacer()
                    Button("Import settings file…", action: model.importRelaySettings)
                }
                ForEach(model.discoveredRelays) { candidate in
                    HStack {
                        Text(candidate.label)
                        Spacer()
                        Button("Connect") { model.connectRelay(candidate) }
                    }
                }
                TextField("Address", text: $relayURL, prompt: Text("https://relay.example.ts.net"))
                SecureField("Read token", text: $relayToken,
                            prompt: Text(model.hasSavedRelay ? "Saved" : "From your relay"))
                HStack {
                    Spacer()
                    Button("Save and connect") {
                        if model.configureRelay(url: relayURL, token: relayToken) { relayToken = "" }
                    }
                    .disabled(relayURL.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("Separate relay")
            } footer: {
                Text("For a relay on another machine in your tailnet, so readings keep flowing while the iPhone app is closed.")
                    .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
            }
            .disabled(relaySetupBusy)

            if let relayPairing {
                DesktopRelayPairingSection(pairing: relayPairing)
            }

            DesktopMCPSettings()
        }
        .formStyle(.grouped)
    }

    private var connected: Bool {
        model.source == .relay
    }

    private var relaySetupBusy: Bool {
        model.busy || model.findingRelays || model.connectingPhone
    }

    private func connectPhone(_ link: String) {
        phoneLink = ""
        Task { _ = await model.connectPhone(link) }
    }

    private var statusColor: Color {
        guard connected else { return Palette.textTertiary }
        return model.isConnected ? Palette.good : Palette.attention
    }

    private var relayHeadline: String {
        if connected { return model.status }
        return model.hasSavedRelay ? "Not connected" : "Not set up"
    }

    private var relayDetail: String? {
        if connected {
            if let problem = model.relayProblem { return problem }
            return model.relayHistoryDate.map { "History updated \(Format.relative($0).lowercased())" }
        }
        return model.hasSavedRelay ? "Using this Mac's Bluetooth" : nil
    }

    @ViewBuilder
    private var relayButton: some View {
        if connected {
            Button("Disconnect", action: model.disconnectRelay).disabled(relaySetupBusy)
        } else if model.hasSavedRelay {
            Button("Connect", action: model.connectSavedRelay).disabled(relaySetupBusy)
        } else {
            Button("Find iPhone") { Task { await model.findPhone() } }
                .disabled(relaySetupBusy)
        }
    }
}

// MARK: - General settings

/// Goals and units, the same keys as the iPhone app's (Preferences.swift).
@MainActor
struct DesktopGeneralSettings: View {
    @Bindable var model: DesktopModel
    @AppStorage(Preferences.calorieGoalKey) private var calorieGoal = Preferences.defaultCalorieGoal
    @AppStorage(Preferences.stepGoalKey) private var stepGoal = Preferences.defaultStepGoal
    @AppStorage(Preferences.energyKey) private var energy = EnergyUnit.localDefault
    @AppStorage(Preferences.temperatureKey) private var temperature = TemperatureUnit.localDefault
    @AppStorage(Preferences.distanceKey) private var distance = DistanceUnit.localDefault

    var body: some View {
        Form {
            Section {
                LabeledContent("Active \(energy.phrase)") {
                    Stepper(value: energyGoal, in: energy.value(fromKcal: 100)...energy.value(fromKcal: 2000),
                            step: energy == .kilojoules ? 200 : 50) {
                        Text(Format.energy(calorieGoal, unit: energy)).monospacedDigit()
                    }
                }
                LabeledContent("Steps") {
                    Stepper(value: $stepGoal, in: 1000...30000, step: 500) {
                        Text(stepGoal.formatted()).monospacedDigit()
                    }
                }
            } header: {
                Text("Daily goals")
            } footer: {
                Text("Your activity score measures progress toward the active goal.")
                    .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
            }
            .disabled(fromPhone)

            Section {
                Picker("Energy", selection: $energy) {
                    ForEach(EnergyUnit.allCases) { Text("\($0.name) (\($0.symbol))").tag($0) }
                }
                Picker("Temperature", selection: $temperature) {
                    ForEach(TemperatureUnit.allCases) { Text($0.name).tag($0) }
                }
                Picker("Distance", selection: $distance) {
                    ForEach(DistanceUnit.allCases) { Text($0.name).tag($0) }
                }
            } header: {
                Text("Units")
            } footer: {
                if fromPhone {
                    Text("These follow your iPhone. Change them in Nora on your iPhone.")
                        .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
            }
            .disabled(fromPhone)

            if model.intelligence.status == .signedIn || model.intelligence.status == .planUnavailable {
                Section("Ask Nora") {
                    LabeledContent("ChatGPT", value: model.intelligence.email ?? "Signed in")
                    Button("Sign out", role: .destructive) { Task { await model.intelligence.signOut() } }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: calorieGoal) { model.preferencesChanged() }
        .onChange(of: stepGoal) { model.preferencesChanged() }
        .onChange(of: energy) { model.preferencesChanged() }
        .onChange(of: temperature) { model.preferencesChanged() }
        .onChange(of: distance) { model.preferencesChanged() }
    }

    /// Paired with an iPhone that shares its goals and units: they're shown, not edited.
    private var fromPhone: Bool { model.source == .relay && Preferences.syncedFromPhone }

    /// The calorie goal in the chosen unit, stored as kcal.
    private var energyGoal: Binding<Double> {
        Binding(get: { energy.value(fromKcal: calorieGoal).rounded() },
                set: { calorieGoal = energy.kcal(from: $0) })
    }
}
