import BackgroundTasks
import SwiftUI

@main
struct NoraApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    static let refreshTaskID = "com.plyght.nora.sync"

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .ringFinish(model.finish)
                .task { await model.load() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: model.appBecameActive()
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

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.hasOnboarded {
                MainTabs()
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else {
                OnboardingView()
                    .transition(.opacity)
            }
        }
        .animation(Motion.standard, value: model.hasOnboarded)
    }
}

enum AppTab: Hashable { case today, sleep, activity, trends }

struct MainTabs: View {
    @Environment(AppModel.self) private var model
    @State private var tab: AppTab = Self.initialTab
    @State private var showLive = false
    @State private var showRing = false

    var body: some View {
        TabView(selection: $tab) {
            Tab("Today", systemImage: "sun.horizon", value: AppTab.today) {
                TodayView(showRing: $showRing)
            }
            Tab("Sleep", systemImage: "moon.zzz", value: AppTab.sleep) {
                SleepView(showRing: $showRing)
            }
            Tab("Activity", systemImage: "flame", value: AppTab.activity) {
                ActivityView(showRing: $showRing)
            }
            Tab("Trends", systemImage: "chart.line.uptrend.xyaxis", value: AppTab.trends) {
                TrendsView(showRing: $showRing)
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory {
            LiveAccessory { showLive = true }
        }
        .fullScreenCover(isPresented: $showLive) {
            LiveView()
        }
        .sheet(isPresented: $showRing) {
            RingView()
        }
        .onAppear {
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-NoraLive") { showLive = true }
            if args.contains("-NoraRing") { showRing = true }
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

/// Shared header for the four tabs: a big weekday with an accent dot, the date on
/// the right, and the ring button.
struct ScreenHeader: View {
    let title: String
    var date: Date = .now
    @Binding var showRing: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(title)
                    .font(.system(size: 34, weight: .bold))
                    .tracking(-0.8)
                    .foregroundStyle(Palette.textPrimary)
                Circle().fill(.tint).frame(width: 7, height: 7)
            }
            Spacer()
            Text(date, format: .dateTime.month(.wide).day())
                .font(NoraFont.callout)
                .foregroundStyle(Palette.textSecondary)
            Button { showRing = true } label: {
                RingGlyph(size: 22)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Ring and settings")
            .padding(.leading, 6)
        }
        .padding(.horizontal, 20)
    }
}
