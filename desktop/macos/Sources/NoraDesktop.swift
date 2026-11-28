import AppKit
import Charts
import SwiftUI

@main
@MainActor
struct NoraDesktop: App {
    @State private var model = DesktopModel()

    var body: some Scene {
        // One main window: the model tracks its visibility to pace live polling.
        Window("Nora", id: "nora") {
            DesktopWindow(model: model)
                .frame(minWidth: 720, minHeight: 520)
                .task { await model.launch() }
                .onAppear { model.changeVisibility(window: true, appeared: true) }
                .onDisappear { model.changeVisibility(window: true, appeared: false) }
        }
        .defaultSize(width: 1040, height: 760)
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
                .accessibilityLabel("Nora")
        }
        .menuBarExtraStyle(.window)

        Settings {
            DesktopSettings(model: model)
                .tint(Palette.accent)
                .task { await model.launch() }
        }
    }
}

@MainActor
private struct MenuPanel: View {
    var model: DesktopModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Circle().fill(model.feed.state == .streaming ? Palette.heart : Palette.textTertiary)
                    .frame(width: 7, height: 7)
                Text(model.status).font(NoraFont.callout.weight(.medium)).foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
            }
            if let beat = model.feed.last {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(Format.number(beat.bpm))
                        .font(NoraFont.hero(34)).heroTracking(34)
                        .foregroundStyle(Palette.textPrimary)
                    Text("bpm").font(NoraFont.unit).foregroundStyle(Palette.textSecondary)
                }
                LiveTrace(samples: model.feed.samples, color: Palette.heart).frame(height: 34)
            }
            Divider()
            HStack {
                Button("Open Nora") {
                    openWindow(id: "nora")
                    NSApp.activate()
                }
                Spacer()
                Button("Sync") { Task { await model.sync() } }
                    .disabled(!model.canSync)
            }
            if model.canToggleLive {
                Button(model.connection.liveEnabled ? "Pause live" : "Resume live", action: model.toggleLive)
            }
        }
        .frame(width: 220, alignment: .leading)
        .padding(16)
    }
}

private enum Page: String, CaseIterable, Identifiable {
    case today = "Today", sleep = "Sleep", activity = "Activity", trends = "Trends", live = "Live", ask = "Ask Nora", ring = "Ring"

    var id: Self {
        self
    }

    var symbol: String {
        switch self {
        case .today: "sun.max"
        case .sleep: "moon"
        case .activity: "figure.walk"
        case .trends: "chart.xyaxis.line"
        case .live: "waveform.path"
        case .ask: "sparkle"
        case .ring: "circle.circle"
        }
    }

    var showsDay: Bool {
        [.today, .sleep, .activity].contains(self)
    }
}

@MainActor
private struct DesktopWindow: View {
    @Bindable var model: DesktopModel
    @State private var page: Page? = .today
    @State private var trendRange = 14
    @State private var shownVital: Vital?

    var body: some View {
        let current = page ?? .today
        NavigationSplitView {
            List(Page.allCases, selection: $page) { item in
                Label(item.rawValue, systemImage: item.symbol).tag(item)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 160, ideal: 180)
            // Nora's own neutral selection, not macOS's blue (as on iPhone).
            .tint(Palette.accent)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 7) {
                    Circle().fill(model.isConnected ? Palette.good : Palette.textTertiary)
                        .frame(width: 7, height: 7)
                    Text(model.status).font(NoraFont.caption).foregroundStyle(Palette.textSecondary).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    content(current)
                }
                .frame(maxWidth: 880, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity)
            }
            .background(Palette.canvas)
            .tint(Palette.accent)
            .environment(\.openVital) { shownVital = $0 }
            .sheet(item: $shownVital) { vital in
                if let snapshot = model.snapshot {
                    DesktopVitalSheet(vital: vital, snapshot: snapshot, day: model.record)
                }
            }
            .navigationTitle(current.rawValue)
            .navigationSubtitle(subtitle(current))
            .toolbar { toolbar(current) }
        }
        .alert("Nora", isPresented: $model.error.isPresent) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .alert("Nora", isPresented: $model.notice.isPresent) {
            Button("OK") { model.notice = nil }
        } message: { Text(model.notice ?? "") }
    }

    @ViewBuilder
    private func content(_ page: Page) -> some View {
        switch page {
        case .today:
            if let snapshot = model.snapshot, let day = model.record {
                TodayPage(day: day, snapshot: snapshot)
            } else {
                empty("No history yet", symbol: "clock")
            }
        case .sleep:
            if let day = model.record, let night = day.night {
                SleepPage(day: day, night: night)
            } else {
                empty("No sleep for this day", symbol: "moon")
            }
        case .activity:
            if let snapshot = model.snapshot, let day = model.record, let activity = day.activity {
                ActivityPage(day: day, activity: activity, snapshot: snapshot)
            } else {
                empty("No activity for this day", symbol: "figure.walk")
            }
        case .trends: TrendsPage(snapshot: model.snapshot, range: trendRange)
        case .live: LivePage(model: model)
        case .ask: DesktopAskPage(model: model)
        case .ring: RingPage(model: model)
        }
    }

    private func subtitle(_ page: Page) -> String {
        if page == .trends { return TrendsPage.rangeName(trendRange) }
        guard page.showsDay, let day = model.record else { return "" }
        return day.date.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }

    @ToolbarContentBuilder
    private func toolbar(_ page: Page) -> some ToolbarContent {
        ToolbarItemGroup {
            if page == .trends {
                Picker("Range", selection: $trendRange) {
                    ForEach(TrendsPage.ranges, id: \.self) { Text(TrendsPage.shortName($0)).tag($0) }
                }
                .pickerStyle(.segmented)
                .help("How far back the trends go")
            }
            if page.showsDay, let days = model.snapshot?.days, !days.isEmpty {
                let index = days.firstIndex { $0.id == model.record?.id } ?? days.count - 1
                ControlGroup {
                    Button { select(days, index - 1) } label: { Label("Previous day", systemImage: "chevron.left") }
                        .disabled(index <= 0)
                        .keyboardShortcut("[", modifiers: .command)
                    Button { select(days, index + 1) } label: { Label("Next day", systemImage: "chevron.right") }
                        .disabled(index >= days.count - 1)
                        .keyboardShortcut("]", modifiers: .command)
                }
                .help("Previous or next day")
                if index < days.count - 1 {
                    Button("Latest") { model.selectedDay = nil }.help("Go to the latest day")
                }
            }
            if model.connection.phase.syncing || model.busy {
                ProgressView().controlSize(.small).accessibilityLabel("Syncing")
            }
            Button { Task { await model.sync() } } label: {
                Label("Sync", systemImage: "arrow.clockwise")
            }
            .help("Sync now")
            .disabled(!model.canSync)
        }
    }

    private func select(_ days: [DayRecord], _ index: Int) {
        guard days.indices.contains(index) else { return }
        model.selectedDay = index == days.count - 1 ? nil : days[index].id
    }

    private func empty(_ title: String, symbol: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            if model.needsSetup && model.archive == nil {
                Text("Pair your ring, or connect Nora on your iPhone.")
            }
        } actions: {
            if model.needsSetup && model.archive == nil {
                Button("Set up ring") { page = .ring }.buttonStyle(.borderedProminent)
                SettingsLink { Text("Connect iPhone…") }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 360)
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
