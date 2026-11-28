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
    private let fallback: Fallback

    @Environment(Intelligence.self) private var intelligence
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showChat = false

    init(day: DayRecord, snapshot: HealthSnapshot, @ViewBuilder fallback: () -> Fallback) {
        self.day = day
        self.snapshot = snapshot
        self.fallback = fallback()
    }

    var body: some View {
        let text = intelligence.summary(for: day)
        Button { showChat = true } label: {
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .topLeading) {
                    if let text {
                        Text(Typesetting.avoidingOrphan(text))
                            .font(.system(size: 26, weight: .regular, design: .serif))
                            .tracking(-0.25)
                            .lineSpacing(3)
                            .monospacedDigit()
                            .foregroundStyle(Palette.textPrimary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(text)
                            .transition(.blurReplace)
                    } else {
                        fallback
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .transition(.blurReplace)
                    }
                }
                .animation(reduceMotion ? .easeOut(duration: 0.2) : Motion.resolve, value: text)

                // Always present, so the sentence above never moves when it changes.
                HStack(spacing: 6) {
                    Image(systemName: "sparkle")
                        .symbolEffect(.pulse, options: .repeating,
                                      isActive: intelligence.generating.contains(day.id) && !reduceMotion)
                    Text(intelligence.generating.contains(day.id) ? "Updating" : "Ask Nora")
                        .contentTransition(.opacity)
                }
                .font(NoraFont.caption.weight(.medium))
                .foregroundStyle(Palette.textTertiary)
                .frame(minHeight: 20)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.pressable)
        .accessibilityHint("Opens Ask Nora")
        .task(id: taskKey) {
            await intelligence.updateSummary(day: day, snapshot: snapshot, live: liveReading)
        }
        .sheet(isPresented: $showChat) {
            ChatView(topic: .general, day: day)
        }
    }

    private var taskKey: String {
        intelligence.summaryKey(for: day) + "|" + (intelligence.isReady ? intelligence.selectedModel?.slug ?? "" : "off")
    }

    private var liveReading: LiveReading? {
        guard let bpm = model.live.bpm else { return nil }
        return LiveReading(bpm: bpm, at: model.live.lastReadingAt ?? .now, isLive: model.live.readingSource == .live)
    }
}

/// "Ask about sleep" and friends: opens Ask Nora seeded with that topic.
struct AskNoraButton: View {
    let topic: AskTopic
    @State private var showChat = false

    var body: some View {
        Button { showChat = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "sparkle")
                    .font(.system(size: 13, weight: .semibold))
                Text(topic.buttonTitle)
                    .font(NoraFont.callout.weight(.medium))
            }
            .foregroundStyle(Palette.textPrimary)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(Palette.surface, in: .capsule)
            .overlay(Capsule().strokeBorder(Palette.hairline))
            .contentShape(.capsule)
        }
        .buttonStyle(.pressable)
        .sheet(isPresented: $showChat) {
            ChatView(topic: topic)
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
            LabeledContent {
                Text(status)
            } label: {
                Label("Nora Intelligence", systemImage: "sparkle")
            }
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
