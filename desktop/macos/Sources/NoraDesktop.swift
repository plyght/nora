import AppKit
import Charts
import SwiftUI

@main
@MainActor
struct NoraDesktop: App {
    @State private var model = DesktopModel()

    var body: some Scene {
        WindowGroup("Nora", id: "nora") {
            DesktopWindow(model: model)
                .frame(minWidth: 650, minHeight: 485)
                .task { await model.launch() }
                .onAppear { model.changeVisibility(window: true, appeared: true) }
                .onDisappear { model.changeVisibility(window: true, appeared: false) }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    model.appDidActivate()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    model.appDidDeactivate()
                }
        }
        .defaultSize(width: 760, height: 545)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Open History…", action: model.chooseArchive).keyboardShortcut("o")
                Button("Save Backup…", action: model.backup).disabled(!model.hasHistory)
                Button("Export Research Data…", action: model.exportResearch).disabled(!model.hasHistory)
            }
            CommandMenu("Ring") {
                Button("Sync Now") { Task { await model.sync() } }
                    .keyboardShortcut("r").disabled(!model.canSync)
                Button(model.connection.liveEnabled ? "Pause Live" : "Resume Live", action: model.toggleLive)
                    .disabled(!model.canToggleLive)
            }
        }

        MenuBarExtra {
            MenuPanel(model: model)
                .task { await model.launch() }
                .onAppear { model.changeVisibility(window: false, appeared: true) }
                .onDisappear { model.changeVisibility(window: false, appeared: false) }
        } label: {
            Image(systemName: model.feed.state == .streaming ? "heart.fill" : "heart")
        }
        .menuBarExtraStyle(.window)

        Settings {
            DesktopSettings(model: model)
                .task { await model.launch() }
        }
    }
}

@MainActor
private struct MenuPanel: View {
    var model: DesktopModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Label(model.status, systemImage: "heart.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(Palette.heart)
            if let beat = model.feed.last {
                MetricNumber(value: String(Int(beat.bpm.rounded())), unit: "bpm", title: "Heart rate")
                Text(beat.date, style: .relative).font(.caption).foregroundStyle(.secondary)
                LiveTrace(samples: model.feed.samples, color: Palette.heart).frame(height: 35)
            }
            Divider()
            Button("Open Nora") {
                openWindow(id: "nora")
                NSApp.activate()
            }
            Button("Sync Now") { Task { await model.sync() } }
                .disabled(!model.canSync)
            if model.canToggleLive {
                Button(model.connection.liveEnabled ? "Pause Live" : "Resume Live", action: model.toggleLive)
            }
        }
        .frame(width: 195, alignment: .leading)
        .padding(16)
    }
}

private enum Page: String, CaseIterable, Identifiable {
    case today = "Today", sleep = "Sleep", activity = "Activity", trends = "Trends", live = "Live", ring = "Ring"

    var id: Self {
        self
    }

    var symbol: String {
        switch self {
        case .today: "sun.max"
        case .sleep: "moon.stars"
        case .activity: "figure.walk"
        case .trends: "chart.xyaxis.line"
        case .live: "waveform.path"
        case .ring: "circle.circle"
        }
    }
}

@MainActor
private struct DesktopWindow: View {
    @Bindable var model: DesktopModel
    @State private var page: Page? = .today
    @State private var scoreFocus = DesktopScore.readiness

    var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: $page) { item in
                Label(item.rawValue, systemImage: item.symbol).tag(item)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 150, ideal: 165)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 7) {
                    Circle().fill(model.isConnected ? Palette.good : Color.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                    Text(model.status).font(.caption).lineLimit(2)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch page ?? .today {
                    case .today: today
                    case .sleep: sleep
                    case .activity: activity
                    case .trends: TrendsPage(snapshot: model.snapshot)
                    case .live: LivePage(model: model)
                    case .ring: RingPage(model: model)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
            }
            .navigationTitle((page ?? .today).rawValue)
            .toolbar {
                ToolbarItemGroup {
                    if let days = model.snapshot?.days, !days.isEmpty,
                       [.today, .sleep, .activity].contains(page ?? .today)
                    {
                        Picker("Day", selection: $model.selectedDay) {
                            Text("Latest").tag(String?.none)
                            ForEach(days.suffix(30).reversed()) { day in
                                Text(day.date, format: .dateTime.month().day()).tag(Optional(day.id))
                            }
                        }
                        .labelsHidden()
                    }
                    if model.connection.phase.syncing || model.busy {
                        ProgressView().controlSize(.small).accessibilityLabel("Syncing")
                    }
                    Button { Task { await model.sync() } } label: {
                        Label("Sync", systemImage: "arrow.clockwise")
                    }.disabled(!model.canSync)
                }
            }
        }
        .alert("Nora", isPresented: $model.error.isPresent) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .alert("Nora", isPresented: $model.notice.isPresent) {
            Button("OK") { model.notice = nil }
        } message: { Text(model.notice ?? "") }
    }

    private var today: some View {
        Group {
            if let day = model.record {
                Text(day.date, format: .dateTime.weekday(.wide).month().day()).font(.title2.weight(.semibold))
                HStack(spacing: 12) {
                    ForEach(DesktopScore.allCases) { metric in
                        ScoreTile(title: metric.rawValue, score: metric.value(for: day), tint: metric.tint)
                    }
                }
                DesktopDayTimeline(day: day)
                DataCard("Overnight vitals") {
                    HStack(spacing: 12) {
                        MetricNumber(value: Format.number(day.restingHR), unit: "bpm", title: "Resting heart rate")
                        MetricNumber(value: Format.number(day.hrv), unit: "ms", title: "HRV")
                    }
                    HStack(spacing: 12) {
                        MetricNumber(value: Format.signed(day.temperatureDelta), unit: "°C", title: "Temperature change")
                        MetricNumber(value: Format.number(day.spo2), unit: "%", title: "Blood oxygen")
                    }
                }
                Picker("Score contributors", selection: $scoreFocus) {
                    ForEach(DesktopScore.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                let contributors = scoreFocus.value(for: day).contributors
                if contributors.isEmpty {
                    Text("No contributors for this score yet").font(.caption).foregroundStyle(.secondary)
                } else {
                    Contributors(values: contributors, title: "\(scoreFocus.rawValue) contributors")
                }
            } else {
                empty("No history yet", symbol: "clock")
            }
        }
    }

    private var sleep: some View {
        Group {
            if let night = model.record?.night {
                HStack(spacing: 12) {
                    MetricNumber(value: Format.duration(night.totalSleep), unit: nil, title: "Asleep")
                    MetricNumber(value: Format.duration(night.timeInBed), unit: nil, title: "In bed")
                    MetricNumber(value: night.efficiency?.formatted(.percent.precision(.fractionLength(0))) ?? "–", unit: nil, title: "Efficiency")
                }
                DataCard("Sleep stages") {
                    LabeledContent("Bedtime", value: night.start.formatted(.dateTime.hour().minute()))
                    LabeledContent("Wake time", value: night.end.formatted(.dateTime.hour().minute()))
                    if night.segments.isEmpty {
                        Text("Sleep stages are unavailable for this night.").foregroundStyle(.secondary)
                    } else {
                        SleepChart(night: night)
                        if night.hasCompleteStaging {
                            SleepBreakdown(night: night)
                        }
                    }
                }
                OvernightPanel(night: night)
                DataCard("Sleep details") {
                    HStack(spacing: 12) {
                        MetricNumber(value: Format.number(night.latency.map { $0 / 60 }), unit: "min", title: "Time to fall asleep")
                        MetricNumber(value: Format.number(night.respiratoryRate, digits: 1), unit: "br/min", title: "Breathing")
                    }
                    HStack(spacing: 12) {
                        MetricNumber(value: Format.number(night.spo2), unit: "%", title: "Blood oxygen")
                        MetricNumber(value: Format.signed(night.temperatureDelta), unit: "°C", title: "Temperature change")
                    }
                }
                Contributors(values: model.record?.availableSleepScore.contributors ?? [], title: "Sleep contributors")
            } else {
                empty("No sleep data for this day", symbol: "moon")
            }
        }
    }

    private var activity: some View {
        Group {
            if let day = model.record, let activity = day.activity {
                HStack(spacing: 12) {
                    MetricNumber(value: activity.steps.formatted(), unit: nil, title: "Steps")
                    MetricNumber(value: Format.number(activity.activeKcal), unit: "kcal", title: "Active energy")
                    MetricNumber(value: Measurement(value: activity.distanceMeters, unit: UnitLength.meters)
                        .formatted(.measurement(width: .abbreviated, usage: .road)), unit: nil, title: "Distance")
                }
                if activity.goalKcal > 0 {
                    DataCard("Activity goal") {
                        LabeledContent("\(Format.number(activity.activeKcal)) of \(Format.number(activity.goalKcal)) kcal",
                                       value: activity.goalProgress.formatted(.percent.precision(.fractionLength(0))))
                        ProgressView(value: activity.goalProgress.clamped(to: 0 ... 1)).tint(Palette.caution)
                    }
                }
                DataCard("Movement by hour") { MovementChart(samples: activity.intensity) }
                DataCard("Workouts") {
                    if activity.workouts.isEmpty {
                        Text("No workouts detected").foregroundStyle(.secondary)
                    } else {
                        ForEach(activity.workouts) { workout in
                            DesktopWorkoutRow(workout: workout)
                        }
                    }
                }
                DataCard("Steps over the last 14 days") {
                    let steps = model.snapshot?.days.suffix(14).compactMap { day in
                        day.steps.map { TimedValue(date: day.date, value: $0) }
                    } ?? []
                    TimeSeries(series: steps, tint: Palette.caution, unit: "steps", bars: true, emphasizes: day.date)
                }
                Contributors(values: day.activityScore.contributors, title: "Activity contributors")
            } else {
                empty("No activity data for this day", symbol: "figure.walk")
            }
        }
    }

    private func empty(_ title: String, symbol: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } actions: {
            if model.needsSetup && model.archive == nil {
                Button("Set Up Connection") { page = .ring }.buttonStyle(.borderedProminent)
                Button("Open History…", action: model.chooseArchive)
            }
        }
        .frame(minHeight: 335)
    }
}

private extension RingConnection.Phase {
    var syncing: Bool {
        if case .syncing = self { return true }
        return false
    }
}

private extension Optional where Wrapped == String {
    var isPresent: Bool {
        get { self != nil }
        set { if !newValue { self = nil } }
    }
}
