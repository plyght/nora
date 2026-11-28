import BackgroundTasks
import GlurBackdrop
import SwiftUI
import UIKit

@main
struct NoraApp: App {
    @UIApplicationDelegateAdaptor(NoraAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    private var model: AppModel { appDelegate.model }

    static let refreshTaskID = "com.plyght.nora.sync"

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(model.intelligence)
                .ringFinish(model.finish)
                .task { await model.load() }
        }
        .onChange(of: model.finish) { _, finish in AppIconMatcher.apply(finish) }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                model.appBecameActive()
                InteractionHook.note(model)
            case .background:
                model.appWentBackground()
                Self.scheduleRefresh()
            default: break
            }
        }
        .backgroundTask(.appRefresh(Self.refreshTaskID)) {
            await model.backgroundSync()
            Self.scheduleRefresh()
        }
    }

    /// Ask iOS to wake Nora for a quick sync roughly every 30 minutes, so data is
    /// already fresh when the app opens. (iOS decides the exact timing.)
    nonisolated static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}

final class NoraAppDelegate: NSObject, UIApplicationDelegate {
    let model = AppModel()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        RelayPublisher.shared.importLocalProvisioning()
        model.prepareRingAtLaunch()
        return true
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Covered from the moment pairing starts (or a cold launch with nothing
        // cached) until the first data is in; then the ring lifts the curtain away.
        let curtained = model.awaitingFirstData
        let covered = curtained && !model.revealing
        ZStack {
            if model.hasOnboarded {
                MainTabs()
                    .scaleEffect(covered && !reduceMotion ? 0.94 : 1)
                    .blur(radius: covered && !reduceMotion ? 8 : 0)
                    .animation(RevealCurtain.content, value: covered)
            } else {
                OnboardingView()
            }

            if curtained {
                RevealCurtain(lifted: model.revealing, showsSync: model.mode != .demo)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        // Any tap counts as the user being here; doesn't interfere with controls.
        .simultaneousGesture(TapGesture().onEnded { InteractionHook.note(model) })
    }
}

/// Where user interaction is reported (any tap, and the app becoming active).
/// Keeps live running while someone is actually using Nora (see `noteInteraction`).
enum InteractionHook {
    static func note(_ model: AppModel) { model.noteInteraction() }
}

enum AppTab: Hashable { case today, sleep, activity, trends }

struct MainTabs: View {
    @Environment(AppModel.self) private var model
    @State private var tab: AppTab = Self.initialTab
    @State private var showLive = false
    @State private var showRing = false
    @State private var showChat = false
    @State private var showIntelligenceSettings = false

    /// Breathing room below the last card so it scrolls fully clear of the tab bar
    /// and the live accessory. Fixed, so nothing shifts while scrolling.
    private static let scrollClearance: CGFloat = 24

    var body: some View {
        TabView(selection: $tab) {
            Tab("Today", systemImage: "sun.horizon", value: AppTab.today) {
                TodayView(showRing: $showRing)
                    .tabPage("today", clearance: Self.scrollClearance)
            }
            Tab("Sleep", systemImage: "moon.zzz", value: AppTab.sleep) {
                SleepView(showRing: $showRing)
                    .tabPage("sleep", clearance: Self.scrollClearance)
            }
            Tab("Activity", systemImage: "flame", value: AppTab.activity) {
                ActivityView(showRing: $showRing)
                    .tabPage("activity", clearance: Self.scrollClearance)
            }
            Tab("Trends", systemImage: "chart.line.uptrend.xyaxis", value: AppTab.trends) {
                TrendsView(showRing: $showRing)
                    .tabPage("trends", clearance: Self.scrollClearance)
            }
        }
        // The tab bar stays put: minimising it on scroll moved the live accessory
        // inline and changed the bottom inset mid-scroll, which made pages jump.
        .tabBarMinimizeBehavior(.never)
        .environment(\.openLive, { showLive = true })
        .fullScreenCover(isPresented: $showLive) {
            LiveView()
        }
        .sheet(isPresented: $showRing) {
            RingView()
        }
        .sheet(isPresented: $showChat) {
            ChatView(topic: .sleep)
        }
        .sheet(isPresented: $showIntelligenceSettings) {
            NavigationStack { IntelligenceSettingsView() }
        }
        .onAppear {
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-NoraLive") { showLive = true }
            if args.contains("-NoraRing") { showRing = true }
            // CI screenshots of Nora Intelligence (with -NoraIntelligenceDemo YES).
            if args.contains("-NoraChat") { showChat = true }
            if args.contains("-NoraIntelligenceSettings") { showIntelligenceSettings = true }
            FilmDirector.run()
        }
        // The scripted film tour (-NoraFilm): tabs and full-screen pieces.
        .onReceive(NotificationCenter.default.publisher(for: FilmDirector.notification)) { note in
            switch note.filmCue {
            case .tab(let t): withAnimation(Motion.standard) { tab = t }
            case .live(let on): showLive = on
            case .chat(let on): showChat = on
            case .ring(let on): showRing = on
            default: break
            }
        }
    }

    /// `-NoraTab sleep` etc. — used by CI screenshots.
    private static var initialTab: AppTab {
        switch UserDefaults.standard.string(forKey: "NoraTab") {
        case "sleep": .sleep
        case "activity": .activity
        case "trends": .trends
        default: .today
        }
    }
}

extension EnvironmentValues {
    /// Opens the Live screen (the header's heart reading uses it).
    @Entry var openLive: (() -> Void)? = nil
}

private extension View {
    /// Per-tab setup: a fixed bottom margin, and an entrance scope so each tab's
    /// entrance plays on its first visit only — switching back is a clean cut.
    func tabPage(_ scope: String, clearance: CGFloat) -> some View {
        contentMargins(.bottom, clearance, for: .scrollContent)
            // Content melts away as it scrolls under the status bar and the tab
            // bar. Anchored to the screen's own edges (ignoring the safe area) so
            // the bottom blur runs under the tab bar and fades out above it.
            .overlay {
                VStack(spacing: 0) {
                    GlurView(radius: 10, offset: 0, interpolation: 1, direction: .up)
                        .frame(height: 64)
                    Spacer(minLength: 0)
                    // Just under the tab bar and a touch above it.
                    GlurView(radius: 10, offset: 0, interpolation: 1, direction: .down)
                        .frame(height: 100)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .environment(\.entranceScope, scope)
            .onDisappear { Entrance.settle(scope) }
    }
}

/// Shared header for the four tabs: a big title with the date under it, and the
/// ring button. Where the screen shows a day, the title and date are one button
/// that opens a calendar of every day with data; while a past day is shown, a
/// small Today button sits beside the ring button to jump back.
struct ScreenHeader: View {
    let title: String
    var date: Date? = .now
    @Binding var showRing: Bool
    /// The line under the title when there's no date (e.g. Trends' range). The
    /// line is always there, so every tab's header has the same height and
    /// switching tabs never moves the title, heart rate or ring.
    var subtitle: String? = nil
    /// Trends: the date line becomes a range picker (tap it, like the calendar).
    var range: Binding<Int>? = nil
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var choosingDay = false

    private var canChooseDay: Bool { date != nil && (model.snapshot?.days.count ?? 0) > 1 }

    private var viewingPastDay: Bool {
        guard date != nil, let latest = model.snapshot?.today, let shown = model.selectedDay else { return false }
        return shown.id != latest.id
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let range {
                Menu {
                    Picker("Range", selection: range) {
                        ForEach(TrendsView.ranges, id: \.self) { Text(TrendsView.rangeName($0)).tag($0) }
                    }
                } label: { titleBlock }
                .buttonStyle(.pressable)
                .accessibilityLabel("\(title), \(subtitle ?? "")")
                .accessibilityHint("Choose the range")
            } else if canChooseDay {
                Button { choosingDay = true } label: { titleBlock }
                    .buttonStyle(.pressable)
                    .accessibilityLabel(date.map { "\(title), \($0.formatted(date: .long, time: .omitted))" } ?? title)
                    .accessibilityHint("Opens a calendar to choose another day")
            } else {
                titleBlock
            }
            Spacer()
            if viewingPastDay {
                Button {
                    withAnimation(Motion.adaptive(Motion.standard, reduceMotion: reduceMotion)) {
                        model.selectedDayID = model.snapshot?.today?.id
                    }
                } label: {
                    Text("Today")
                        .font(NoraFont.label)
                        .foregroundStyle(Palette.textPrimary)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Palette.surfaceRaised, in: .capsule)
                }
                .buttonStyle(.pressable)
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
                .accessibilityHint("Shows the latest day")
            }
            HeaderHeartRate()
            Button { showRing = true } label: {
                RingAvatar(finish: model.finish, model: model.shape, size: 40)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("Ring and settings")
        }
        .animation(Motion.adaptive(Motion.standard, reduceMotion: reduceMotion), value: viewingPastDay)
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .sheet(isPresented: $choosingDay) {
            DayCalendarSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Palette.surface)
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(Palette.textPrimary)
            if let date {
                Text(date, format: .dateTime.month(.wide).day())
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Palette.textSecondary)
                    .contentTransition(.numericText())
            } else {
                Text(subtitle ?? " ")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Palette.textSecondary)
                    .contentTransition(.opacity)
                    .accessibilityHidden(subtitle == nil)
            }
        }
        .contentShape(.rect)
    }
}

/// A month calendar limited to the days Nora has data for. Picking a day selects
/// it everywhere and closes the calendar; a day in a gap snaps to the nearest day
/// that has data.
struct DayCalendarSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let days = model.snapshot?.days ?? []
        NavigationStack {
            VStack(spacing: 0) {
                if let first = days.first?.date, let last = days.last?.date {
                    DatePicker("Day", selection: selection(days), in: range(first, last),
                               displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                        .tint(Palette.good)
                        .padding(.horizontal, 16)
                }
                Spacer(minLength: 0)
            }
            .navigationTitle("Choose a day")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Today") { pick(days.last) }
                        .disabled(days.last.map { $0.id == model.selectedDay?.id } ?? true)
                }
            }
        }
    }

    private func selection(_ days: [DayRecord]) -> Binding<Date> {
        Binding {
            model.selectedDay?.date ?? .now
        } set: { date in
            let nearest = days.min {
                abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
            }
            let sameDay = days.last { Calendar.current.isDate($0.date, inSameDayAs: date) }
            pick(sameDay ?? nearest)
        }
    }

    private func pick(_ day: DayRecord?) {
        guard let day else { return }
        withAnimation(Motion.adaptive(Motion.standard, reduceMotion: reduceMotion)) {
            model.selectedDayID = day.id
        }
        dismiss()
    }

    /// Whole days from the first day with data through the last.
    private func range(_ first: Date, _ last: Date) -> ClosedRange<Date> {
        let cal = Calendar.current
        let start = cal.startOfDay(for: first)
        let end = cal.date(byAdding: DateComponents(day: 1, second: -1), to: cal.startOfDay(for: max(first, last))) ?? last
        return start...max(start, end)
    }
}

/// Live heart rate where it belongs: a beating heart and the number, in the
/// header next to the ring. No bar, no controls; tap it for the Live screen.
private struct HeaderHeartRate: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openLive) private var openLive

    var body: some View {
        let live = model.live
        if let bpm = live.bpm, let openLive {
            let fresh = model.isShowingLiveHeartRate
            Button(action: openLive) {
                HStack(spacing: 5) {
                    HeartDot(beat: live.beatCount, active: fresh)
                    Text("\(Int(bpm.rounded()))")
                        .font(.system(size: 17, weight: .semibold).monospacedDigit())
                        .foregroundStyle(fresh ? Palette.textPrimary : Palette.textSecondary)
                        .contentTransition(.numericText(value: bpm))
                        .animation(Motion.quick, value: Int(bpm.rounded()))
                }
                .padding(.horizontal, 6)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.pressable)
            .transition(.opacity)
            .accessibilityLabel(fresh ? "Heart rate \(Int(bpm.rounded())) beats per minute, live" : "Last heart rate \(Int(bpm.rounded())) beats per minute")
            .accessibilityHint("Opens Live")
        }
    }
}
