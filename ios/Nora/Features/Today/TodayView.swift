import SwiftUI

struct TodayView: View {
    @Binding var showRing: Bool
    @Environment(AppModel.self) private var model
    @State private var focus: Metric = .readiness

    var body: some View {
        let day = model.selectedDay

        ZStack(alignment: .top) {
            Atmosphere(mood: focus.tint)
                .animation(Motion.standard, value: focus)

            ScrollView {
                VStack(spacing: 24) {
                    ScreenHeader(title: (day?.date ?? .now).formatted(.dateTime.weekday(.wide)),
                                 date: day?.date ?? .now, showRing: $showRing)
                    if model.needsRingSetup {
                        RingSetupBanner { model.setUpRing() }
                            .padding(.horizontal, Layout.gutter)
                    }
                    if let snapshot = model.snapshot, let day {
                        // The model writes the sentence (tap to ask about the day); the
                        // template Digest shows instantly until then, or when signed out.
                        IntelligentSummary(day: day, snapshot: snapshot) {
                            Digest(day: day, baselines: snapshot.hasPersonalBaseline ? snapshot.baselines : nil)
                        }
                        .padding(.horizontal, Layout.textInset)
                        hero(day)
                            .staggered(1)
                        content(day, snapshot: snapshot)
                    } else if model.snapshot != nil {
                        EmptyState()
                    } else {
                        SkeletonToday()
                    }
                }
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
            .refreshable { await model.refresh() }
            .askNora(about: .general, day: model.selectedDay)
            .vitalDetails()
            .onReceive(NotificationCenter.default.publisher(for: FilmDirector.notification)) { note in
                if case .focus(let m) = note.filmCue { withAnimation(Motion.standard) { focus = m } }
            }
        }
    }

    // MARK: Hero

    private func hero(_ day: DayRecord) -> some View {
        let score = score(for: focus, day)
        return VStack(spacing: 22) {
            ScoreRings(
                rings: [.init(metric: .readiness, value: day.readiness.value),
                        .init(metric: .sleep, value: day.availableSleepScore.value),
                        .init(metric: .activity, value: day.activityScore.value)],
                focus: focus, size: 236,
                onSelect: { m in withAnimation(Motion.standard) { focus = m } })
            Text(score.verdict)
                .font(NoraFont.callout.weight(.medium))
                .foregroundStyle(Palette.textSecondary)

            // Score switcher: the three scores as small rings. Apple's own
            // segmented control carries them, so the selection is the system's
            // Liquid Glass lens (press, drag, release) like the tab bar.
            if Self.nativeSelector {
                NativeSegmentSelector(options: [Metric.readiness, .sleep, .activity], selection: $focus) { m in
                    let s = self.score(for: m, day)
                    HStack(spacing: 8) {
                        RingGauge(progress: Double(s.value ?? 0) / 100, tint: m.tint, lineWidth: 4, compact: true) {
                            EmptyView()
                        }
                        .frame(width: 22, height: 22)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(s.value.map(String.init) ?? "–")
                                .font(.system(size: 17, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Palette.textPrimary)
                            Text(m.title)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                    .accessibilityLabel("\(m.title) \(s.value.map(String.init) ?? "unavailable")")
                }
                .padding(.horizontal, Layout.gutter)
            } else {
                // Fallback: Nora's own glass lens (tap, or slide).
                GlassSelector(options: [Metric.readiness, .sleep, .activity], selection: $focus) { m, selected in
                    let s = self.score(for: m, day)
                    HStack(spacing: 8) {
                        RingGauge(progress: Double(s.value ?? 0) / 100, tint: m.tint, lineWidth: 4, compact: true) {
                            EmptyView()
                        }
                        .frame(width: 22, height: 22)
                        // The chosen score's ring swells a little and settles.
                        .keyframeAnimator(initialValue: CGFloat(1), trigger: selected) { ring, scale in
                            ring.scaleEffect(scale)
                        } keyframes: { _ in
                            if selected {
                                SpringKeyframe(1.16, duration: 0.12, spring: .snappy)
                                SpringKeyframe(1, duration: 0.4, spring: .init(response: 0.34, dampingRatio: 0.6))
                            } else {
                                SpringKeyframe(1, duration: 0.01)
                            }
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            Text(s.value.map(String.init) ?? "–")
                                .font(.system(size: 17, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Palette.textPrimary)
                            Text(m.title)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                    .accessibilityLabel("\(m.title) \(s.value.map(String.init) ?? "unavailable")")
                }
                .padding(.horizontal, Layout.gutter)
            }
        }
        .padding(.top, 4)
    }

    /// The native segmented control for the score switcher; false falls back to
    /// Nora's own GlassSelector.
    static let nativeSelector = false

    private func score(for metric: Metric, _ day: DayRecord) -> Score {
        switch metric {
        case .sleep: day.availableSleepScore
        case .activity: day.activityScore
        default: day.readiness
        }
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ day: DayRecord, snapshot: HealthSnapshot) -> some View {
        VStack(spacing: Layout.headerGap) {
            SectionHeader(title: "Your day")
            Card { DayTimeline(day: day) }
        }
        .padding(.horizontal, Layout.gutter)
        .staggered(2)

        VStack(spacing: Layout.headerGap) {
            SectionHeader(title: "Vitals", detail: "Last night")
            VitalsGrid(day: day, snapshot: snapshot)
        }
        .padding(.horizontal, Layout.gutter)
        .staggered(3)

        let s = score(for: focus, day)
        if !s.contributors.isEmpty {
            VStack(spacing: Layout.headerGap) {
                SectionHeader(title: "\(focus.title) contributors")
                Card {
                    VStack(spacing: Layout.rowSpacing) {
                        ForEach(s.contributors) { c in
                            ContributorRow(title: c.title, value: c.value, fraction: c.fraction, tint: focus.tint)
                        }
                    }
                }
            }
            .padding(.horizontal, Layout.gutter)
            .staggered(4)
        }
    }
}

// MARK: - Digest

/// One sentence about the day, in the voice of a calm friend. Grey connective
/// words, primary-weight facts, small inline symbols — readable in one glance.
struct Digest: View {
    let day: DayRecord
    /// The wearer's own baselines, or nil until there are enough nights to call
    /// them that; the sentence then states figures without comparing.
    let baselines: Baselines?
    @State private var resolved: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.entranceScope) private var entranceScope

    var body: some View {
        sentence
            .textRenderer(LineResolveRenderer(progress: reduceMotion ? 1 : resolved))
            .onAppear {
                Entrance.play(in: entranceScope, .timingCurve(0.23, 1, 0.32, 1, duration: 1.4)) { resolved = 1 }
            }
            .onChange(of: day.id) { _, _ in
                resolved = 0
                withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 1.1)) { resolved = 1 }
            }
            .font(.system(size: 26, weight: .regular, design: .serif))
            .tracking(-0.25)
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }

    private var sentence: Text {
        RichSummary.text(Sentences.today(day, baselines: baselines))
    }

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: .now)
        return h < 12 ? "Good morning" : h < 18 ? "Good afternoon" : "Good evening"
    }

    private func advice(_ readiness: Int) -> String {
        switch readiness {
        case 85...: "Primed. A good day to push."
        case 70..<85: "Steady. Train as planned."
        case 60..<70: "Keep it light today."
        default: "Rest. Your body is asking for it."
        }
    }
}

// MARK: - Vitals

struct VitalsGrid: View {
    let day: DayRecord
    let snapshot: HealthSnapshot

    var body: some View {
        Grid(horizontalSpacing: Layout.tileSpacing, verticalSpacing: Layout.tileSpacing) {
            GridRow {
                MetricTile(metric: .heart, label: "Resting HR", value: Format.number(day.restingHR), unit: "bpm",
                           series: snapshot.trend(\.restingHR), footnote: footnote(day.restingHR, snapshot.baselines.restingHR, "bpm"),
                           vital: .restingHR, day: day)
                MetricTile(metric: .readiness, label: "HRV", value: Format.number(day.hrv), unit: "ms",
                           series: snapshot.trend(\.hrv), footnote: footnote(day.hrv, snapshot.baselines.hrv, "ms"),
                           vital: .hrv, day: day)
            }
            GridRow {
                MetricTile(metric: .temperature, label: "Temperature", value: Format.temperatureDelta(day.temperatureDelta),
                           unit: Preferences.temperature.symbol, series: snapshot.trend(\.temperatureDelta), footnote: Self.temperatureFootnote(day, personal: snapshot.hasPersonalBaseline),
                           vital: .temperature, day: day)
                MetricTile(metric: .oxygen, label: "Blood oxygen", value: Format.number(day.spo2), unit: "%",
                           series: snapshot.trend(\.spo2), footnote: "Average overnight",
                           vital: .spo2, day: day)
            }
        }
    }

    /// Temperature is a deviation from your own nights: say how settled it is.
    static func temperatureFootnote(_ day: DayRecord, personal: Bool) -> String {
        guard day.temperatureDelta != nil else { return "Ready after your next night" }
        if let nights = day.night?.temperatureBaselineNights, nights < 3 {
            return nights == 1 ? "Early: vs. 1 night" : "Early: vs. \(nights) nights"
        }
        return personal ? "vs. your baseline" : "vs. recent nights"
    }

    private func footnote(_ value: Double?, _ base: Double, _ unit: String) -> String {
        guard let value else { return "No reading" }
        // Until four nights are in, the baseline is a population default, not theirs.
        guard snapshot.hasPersonalBaseline else { return "Baseline after 4 nights" }
        let d = value - base
        if abs(d) < 1 { return "At your baseline" }
        return "\(Format.signed(d, digits: 0)) \(unit) vs. baseline"
    }
}

struct EmptyState: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Palette.textTertiary)
            Text("Waiting for your first sync")
                .font(NoraFont.title)
                .foregroundStyle(Palette.textPrimary)
            Text("Wear your ring tonight. Pull down to sync any time — Nora works fully offline.")
                .font(NoraFont.callout)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(40)
        .padding(.top, 60)
    }
}


/// Shown when the ring isn't registered with iOS (the setup sheet was dismissed):
/// without it, Nora can't stay connected or come back after a swipe-away.
private struct RingSetupBanner: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .frame(width: 40, height: 40)
                    .background(Palette.surfaceRaised, in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set up your ring").font(.body.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                    Text("Lets Nora stay connected in the background.")
                        .font(.footnote).foregroundStyle(Palette.textSecondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(Palette.textTertiary)
            }
            .padding(Layout.cardPadding)
            .background(Palette.surface, in: .rect(cornerRadius: Layout.cardRadius, style: .continuous))
        }
        .buttonStyle(.pressable)
    }
}
