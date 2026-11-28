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
    @State private var asking = false
    @State private var launch: ChatLaunch?
    @Namespace private var zoom

    init(day: DayRecord, snapshot: HealthSnapshot, topic: AskTopic = .general,
         @ViewBuilder fallback: () -> Fallback) {
        self.day = day
        self.snapshot = snapshot
        self.topic = topic
        self.fallback = fallback()
    }

    var body: some View {
        // The sentences are Nora's own (instant, offline, free); the model is for
        // questions. Flip `modelWritesSummaries` to have the model write them.
        let text = Intelligence.modelWritesSummaries ? intelligence.summary(for: day, topic: topic) : nil
        // The sentence is the way in: tap it to ask about what it says. No extra
        // chrome, so the page reads exactly as before.
        Button { asking = true } label: {
            ZStack(alignment: .topLeading) {
                if let text {
                    SummarySentence(text: RichSummary.text(Typesetting.avoidingOrphan(text)))
                        .accessibilityLabel(SummaryMarkup.plain(text))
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
        .matchedTransitionSource(id: "summary", in: zoom)
        .accessibilityHint("Ask Nora about this")
        .task(id: taskKey) {
            guard Intelligence.modelWritesSummaries else { return }
            await intelligence.updateSummary(day: day, snapshot: snapshot, live: liveReading, topic: topic)
        }
        .popover(isPresented: $asking, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
            AskNoraPopover(topic: topic) { question in
                asking = false
                launch = ChatLaunch(topic: topic, question: question)
            }
        }
        // The chat grows out of the sentence and folds back into it.
        .fullScreenCover(item: $launch) { l in
            ChatView(topic: l.topic, day: day, initialQuestion: l.question)
                .navigationTransition(.zoom(sourceID: "summary", in: zoom))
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

/// Sleep's sentence: one of Nora's own, from the night's data.
struct SleepSentence: View {
    let night: SleepNight
    let day: DayRecord

    var body: some View {
        SummarySentence(text: RichSummary.text(Sentences.sleep(night, day: day)))
    }
}

/// Activity's sentence: one of Nora's own, from the day's movement.
struct ActivitySentence: View {
    let activity: ActivityDay
    let day: DayRecord

    var body: some View {
        SummarySentence(text: RichSummary.text(Sentences.activity(activity, day: day)))
    }
}

// MARK: - Rich summary text

/// Draws summary markup the way Today's digest does: muted text, bright figures,
/// and coloured metric icons inline.
enum RichSummary {
    static func text(_ markup: String) -> Text {
        SummaryMarkup.segments(markup).reduce(Text("")) { result, segment in
            switch segment {
            case .plain(let s): result + Text(s).foregroundStyle(Palette.textSecondary)
            case .strong(let s): result + Text(s).foregroundStyle(Palette.textPrimary)
            case .icon(let name):
                result + Text(Image(systemName: symbol(name))).foregroundStyle(tint(name))
            }
        }
    }

    static func symbol(_ name: String) -> String {
        switch name {
        case "sleep": "moon.fill"
        case "heart": "heart.fill"
        case "hrv": "waveform.path.ecg"
        case "readiness": "leaf.fill"
        case "activity": "flame.fill"
        case "steps": "figure.walk"
        case "temp": "thermometer.medium"
        case "stress": "wind"
        case "oxygen": "drop.fill"
        default: "circle.fill"
        }
    }

    static func tint(_ name: String) -> Color {
        switch name {
        case "sleep": Palette.sleep
        case "heart": Palette.heart
        case "hrv", "readiness": Palette.readiness
        case "activity", "steps": Palette.activity
        case "temp": Palette.temperature
        case "stress": Palette.stress
        case "oxygen": Palette.oxygen
        default: Palette.textSecondary
        }
    }
}

// MARK: - Tap to ask

extension AskTopic {
    /// The metric colour for the topic.
    var tint: Color {
        switch self {
        case .general: Palette.textPrimary
        case .sleep: Palette.sleep
        case .readiness: Palette.readiness
        case .activity: Palette.activity
        case .heart: Palette.heart
        }
    }
}

/// What opens a chat: its topic, and optionally a question to ask right away.
struct ChatLaunch: Identifiable {
    let id = UUID()
    let topic: AskTopic
    var question: String?
    /// Which tapped element the chat zooms out of.
    var source: String = "summary"
}

/// The small "Ask Nora about sleep" popover: a few questions worth asking, and
/// a way to ask your own.
struct AskNoraPopover: View {
    let topic: AskTopic
    var onPick: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(topic == .general ? AnyShapeStyle(.primary) : AnyShapeStyle(topic.tint))
                Text("Ask Nora about \(topic.subject)")
                    .font(NoraFont.label)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 6)

            ForEach(topic.suggestions, id: \.self) { question in
                row(question, symbol: "arrow.up.right") { onPick(question) }
            }
            Divider().padding(.horizontal, 18).padding(.vertical, 4)
            row("Ask something else", symbol: "square.and.pencil", muted: true) { onPick(nil) }
        }
        .padding(.bottom, 8)
        .frame(width: 300, alignment: .leading)
        // Native glass draws the whole popover, arrow included. System label
        // styles stay legible on it (Nora's translucent greys let the glass's
        // colour bleed through the letters).
        .presentationCompactAdaptation(.popover)
    }

    private func row(_ title: String, symbol: String, muted: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .font(NoraFont.body)
                    .foregroundStyle(muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 46)
            .contentShape(.rect)
        }
        .buttonStyle(.pressable)
    }
}

/// Set once per tab: tapping a section title inside offers to ask Nora about it.
struct AskNoraAction {
    let topic: AskTopic
    let zoom: Namespace.ID
    let ask: (_ question: String?, _ source: String) -> Void
}

extension EnvironmentValues {
    @Entry var askNora: AskNoraAction? = nil
}

extension View {
    /// Makes this tab's cards open "Ask Nora about …" on tap.
    func askNora(about topic: AskTopic, day: DayRecord? = nil) -> some View {
        modifier(AskNoraHost(topic: topic, day: day))
    }

    /// The tap-to-ask popover `Card` adds when its tab has a topic.
    func askNoraOnTap(_ action: AskNoraAction?) -> some View {
        modifier(AskNoraTap(action: action))
    }
}

private struct AskNoraHost: ViewModifier {
    let topic: AskTopic
    let day: DayRecord?
    @State private var launch: ChatLaunch?
    @Namespace private var zoom

    func body(content: Content) -> some View {
        content
            .environment(\.askNora, AskNoraAction(topic: topic, zoom: zoom, ask: { question, source in
                launch = ChatLaunch(topic: topic, question: question, source: source)
            }))
            // The chat grows out of the card that was tapped and folds back into it.
            .fullScreenCover(item: $launch) { l in
                ChatView(topic: l.topic, day: day, initialQuestion: l.question)
                    .navigationTransition(.zoom(sourceID: l.source, in: zoom))
            }
    }
}

private struct AskNoraTap: ViewModifier {
    let action: AskNoraAction?
    @State private var asking = false
    @State private var source = UUID().uuidString

    func body(content: Content) -> some View {
        if let action {
            Button { asking = true } label: { content.contentShape(.rect) }
                .buttonStyle(.pressable)
                .accessibilityHint("Ask Nora about this")
                .matchedTransitionSource(id: source, in: action.zoom)
                .popover(isPresented: $asking, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                    AskNoraPopover(topic: action.topic) { question in
                        asking = false
                        action.ask(question, source)
                    }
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
