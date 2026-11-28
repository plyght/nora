import SwiftUI

// Drop-in entry points for screens (see INTEGRATION.md). Each owns its own sheet,
// so a screen only places the view.

/// The day's summary sentence, written by the model from the user's data. Shows
/// `fallback` (the template sentence) instantly — while generating, signed out or
/// offline — and blurs across to the model's words when they're ready. Tap to ask.
///
///     IntelligentSummary(day: day, snapshot: snapshot) {
///         Digest(day: day, baselines: snapshot.baselines)
///     }
struct IntelligentSummary<Fallback: View>: View {
    let day: DayRecord
    let snapshot: HealthSnapshot
    var topic: AskTopic = .general
    private let fallback: Fallback

    @Environment(Intelligence.self) private var intelligence
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showChat = false

    init(day: DayRecord, snapshot: HealthSnapshot, topic: AskTopic = .general,
         @ViewBuilder fallback: () -> Fallback) {
        self.day = day
        self.snapshot = snapshot
        self.topic = topic
        self.fallback = fallback()
    }

    var body: some View {
        let text = intelligence.summary(for: day, topic: topic)
        // The sentence is the way in: tap it to ask about what it says. No extra
        // chrome, so the page reads exactly as before.
        Button { showChat = true } label: {
            ZStack(alignment: .topLeading) {
                if let text {
                    SummarySentence(text: Text(Typesetting.avoidingOrphan(text)).foregroundStyle(Palette.textPrimary))
                        .id(text)
                        .transition(.blurReplace)
                } else {
                    fallback
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.blurReplace)
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.2) : Motion.resolve, value: text)
            .contentShape(.rect)
        }
        .buttonStyle(.pressable)
        .accessibilityHint("Ask Nora about this")
        .task(id: taskKey) {
            await intelligence.updateSummary(day: day, snapshot: snapshot, live: liveReading, topic: topic)
        }
        .sheet(isPresented: $showChat) {
            ChatView(topic: topic, day: day)
        }
    }

    private var taskKey: String {
        intelligence.summaryKey(for: day) + "|" + topic.rawValue + "|"
            + (intelligence.isReady ? intelligence.selectedModel?.slug ?? "" : "off")
    }

    private var liveReading: LiveReading? {
        guard let bpm = model.live.bpm else { return nil }
        return LiveReading(bpm: bpm, at: model.live.lastReadingAt ?? .now, isLive: model.live.readingSource == .live)
    }
}

/// A summary sentence in the Today digest's type: the serif at 26 pt.
struct SummarySentence: View {
    let text: Text

    var body: some View {
        text
            .font(.system(size: 26, weight: .regular, design: .serif))
            .tracking(-0.25)
            .lineSpacing(3)
            .monospacedDigit()
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Sleep's sentence until the model writes one: what the night came to.
struct SleepSentence: View {
    let night: SleepNight

    var body: some View {
        let grey = Palette.textSecondary, hi = Palette.textPrimary
        var parts: [Text] = []
        if let slept = night.totalSleep {
            parts.append(Text(night.isEstimated ? "You slept about " : "You slept ").foregroundStyle(grey))
            parts.append(Text(Format.duration(slept)).foregroundStyle(hi))
            let deep = night.duration(.deep)
            if deep > 0 {
                parts.append(Text(", ").foregroundStyle(grey))
                parts.append(Text(Format.duration(deep)).foregroundStyle(hi))
                parts.append(Text(" of it deep.").foregroundStyle(grey))
            } else {
                parts.append(Text(".").foregroundStyle(grey))
            }
        } else {
            parts.append(Text("You were in bed for ").foregroundStyle(grey))
            parts.append(Text(Format.duration(night.timeInBed)).foregroundStyle(hi))
            parts.append(Text(".").foregroundStyle(grey))
        }
        return SummarySentence(text: parts.reduce(Text(""), +))
    }
}

/// Activity's sentence until the model writes one: the day's movement in brief.
struct ActivitySentence: View {
    let activity: ActivityDay

    var body: some View {
        let grey = Palette.textSecondary, hi = Palette.textPrimary
        var parts: [Text] = [
            Text(activity.steps.formatted()).foregroundStyle(hi),
            Text(" steps and ").foregroundStyle(grey),
            Text("\(Int(activity.activeKcal.rounded()))").foregroundStyle(hi),
            Text(" active calories").foregroundStyle(grey),
        ]
        if let workout = activity.workouts.first {
            parts.append(Text(", with a ").foregroundStyle(grey))
            parts.append(Text(workout.kind.lowercased()).foregroundStyle(hi))
        }
        parts.append(Text(".").foregroundStyle(grey))
        return SummarySentence(text: parts.reduce(Text(""), +))
    }
}

// MARK: - Long-press to ask

/// Set once per tab: every `Card` inside then offers "Ask Nora about this" on a
/// long press, opening the chat for that tab's topic. Nothing shows until asked.
struct AskNoraAction {
    let topic: AskTopic
    let open: () -> Void
}

extension EnvironmentValues {
    @Entry var askNora: AskNoraAction? = nil
}

extension View {
    /// Makes this tab's cards ask about `topic` on a long press.
    func askNora(about topic: AskTopic, day: DayRecord? = nil) -> some View {
        modifier(AskNoraHost(topic: topic, day: day))
    }

    /// The long-press menu `Card` adds when its tab has a topic.
    func askNoraMenu(_ action: AskNoraAction?) -> some View {
        modifier(AskNoraMenu(action: action))
    }
}

private struct AskNoraHost: ViewModifier {
    let topic: AskTopic
    let day: DayRecord?
    @State private var asking = false

    func body(content: Content) -> some View {
        content
            .environment(\.askNora, AskNoraAction(topic: topic, open: { asking = true }))
            .sheet(isPresented: $asking) { ChatView(topic: topic, day: day) }
    }
}

private struct AskNoraMenu: ViewModifier {
    let action: AskNoraAction?

    func body(content: Content) -> some View {
        if let action {
            content.contextMenu {
                Button("Ask Nora about this", systemImage: "sparkle", action: action.open)
            }
        } else {
            content
        }
    }
}

/// A Settings row (inside a `List` in a `NavigationStack`) that opens Nora
/// Intelligence settings.
struct IntelligenceSettingsRow: View {
    @Environment(Intelligence.self) private var intelligence

    var body: some View {
        NavigationLink {
            IntelligenceSettingsView()
        } label: {
            SettingsRow(icon: "sparkle", title: "Nora Intelligence", value: status)
        }
    }

    private var status: String {
        switch intelligence.status {
        case .signedIn: intelligence.selectedModel?.displayName ?? "On"
        case .signingIn: "Signing in"
        case .needsSignIn: "Sign in again"
        case .planUnavailable: "Plan unavailable"
        case .signedOut: "Off"
        }
    }
}
