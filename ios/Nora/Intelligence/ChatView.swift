import SwiftUI
import UIKit

/// "Ask Nora": a small, calm chat about the user's own data. User turns sit in
/// quiet capsules on the right; Nora's replies are full-width prose. The answer
/// grows downward in place, the thinking row and the action row keep their space
/// from the start, and the view follows the stream only while you're at the bottom.
struct ChatView: View {
    let topic: AskTopic
    /// The day the chat was opened about (defaults to the selected day).
    var day: DayRecord? = nil
    /// A question picked from "Ask Nora about …", asked as soon as the chat opens.
    var initialQuestion: String? = nil

    @Environment(Intelligence.self) private var intelligence
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var chat: ChatSession?
    @State private var draft = ""
    @State private var askedInitial = false
    @State private var atBottom = true
    @State private var position = ScrollPosition()
    /// Where the scroll view is, measured once per layout (see `ScrollMetrics`).
    @State private var metrics = ScrollMetrics()
    @State private var pinToBottom = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Group {
                if intelligence.isReady, let chat {
                    conversation(chat)
                } else {
                    IntelligenceSignInPrompt()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Under the keyboard too, so its rounded corners sit on Nora's canvas
            // rather than black.
            .background(Palette.canvas.ignoresSafeArea())
            .navigationTitle("Ask Nora")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
        }
        .onAppear {
            if chat == nil { chat = intelligence.chat(for: topic) }
            askInitialQuestionIfReady()
        }
        // Picked a question before signing in: ask it as soon as sign-in finishes.
        .onChange(of: intelligence.isReady) { _, _ in askInitialQuestionIfReady() }
    }

    // MARK: Conversation

    private func conversation(_ chat: ChatSession) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if chat.messages.isEmpty {
                    ChatEmptyState(topic: topic)
                }
                ForEach(chat.messages) { message in
                    ChatMessageRow(
                        message: message,
                        isLast: message.id == chat.messages.last?.id,
                        onRetry: { chat.retry(context: context()) })
                }
                // Questions worth asking next: a few on a new chat, two after an answer.
                let next = suggestions(chat)
                if !next.isEmpty, draft.isEmpty {
                    ChatSuggestions(questions: chat.messages.isEmpty ? next : Array(next.prefix(2))) {
                        send($0, in: chat)
                    }
                    .padding(.top, chat.messages.isEmpty ? 8 : -8)
                }
            }
            .padding(.top, 12)
            .padding(.bottom, 8)
            // Exactly the screen's width less the margins, centred: the column can
            // never be wider than the scroll view, so it can never shift sideways.
            .containerRelativeFrame(.horizontal) { width, _ in width - 2 * Layout.textInset }
            .frame(maxWidth: .infinity)
            .scrollTargetLayout()
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        // Leading anchors (x = 0), never centred: a centred anchor is what used to
        // shift the column sideways. A conversation opens at its latest message; a
        // new chat stays at the top, so the keyboard never pushes the headline away.
        .defaultScrollAnchor(chat.messages.isEmpty ? .topLeading : .bottomLeading, for: .initialOffset)
        .defaultScrollAnchor(chat.messages.isEmpty ? .topLeading : .bottomLeading, for: .sizeChanges)
        .scrollPosition($position)
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: ScrollMetrics.self) { ScrollMetrics($0) } action: { old, new in
            metrics = new
            // The column has no sideways scroll; if anything ever nudges it off its
            // resting x, put it straight back (what a drag used to do by hand).
            if abs(new.offsetX - new.restingX) > 0.5 { position.scrollTo(x: new.restingX) }
            // Follow a growing answer only while the reader was already at the bottom.
            if (old.isAtBottom || pinToBottom), new.contentHeight != old.contentHeight, !new.isAtBottom {
                withAnimation(pinToBottom ? Motion.standard : nil) { position.scrollTo(y: new.bottomY) }
            }
            if pinToBottom, new.contentHeight != old.contentHeight { pinToBottom = false }
            if atBottom != new.isAtBottom { atBottom = new.isAtBottom }
        }
        // A new message: follow it to the bottom once it has been laid out.
        .onChange(of: chat.messages.count) { _, _ in pinToBottom = true }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                if !atBottom, !chat.messages.isEmpty {
                    Button {
                        withAnimation(Motion.standard) { position.scrollTo(y: metrics.bottomY) }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.regular)
                    .accessibilityLabel("Jump to latest")
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
                ChatComposer(
                    draft: $draft,
                    focused: $focused,
                    isStreaming: chat.isStreaming,
                    onSend: { send($0, in: chat) },
                    onStop: { chat.stop() })
            }
            .animation(Motion.quick, value: atBottom)
        }
    }

    private func askInitialQuestionIfReady() {
        guard !askedInitial, let question = initialQuestion, intelligence.isReady else { return }
        if chat == nil { chat = intelligence.chat(for: topic) }
        guard let chat, !chat.isStreaming else { return }
        askedInitial = true
        if chat.messages.last(where: { $0.role == .user })?.text != question { send(question, in: chat) }
    }

    private func suggestions(_ chat: ChatSession) -> [String] {
        guard !chat.isStreaming else { return [] }
        let asked = Set(chat.messages.filter { $0.role == .user }.map(\.text))
        return topic.suggestions.filter { !asked.contains($0) }
    }

    private func send(_ text: String, in chat: ChatSession) {
        chat.send(text, context: context())
        draft = ""
    }

    private func context() -> String {
        guard let snapshot = model.snapshot else { return "No data has synced from the ring yet." }
        let live = model.live.bpm.map {
            LiveReading(bpm: $0, at: model.live.lastReadingAt ?? .now, isLive: model.live.readingSource == .live)
        }
        return HealthContext.build(snapshot: snapshot, day: day ?? model.selectedDay, live: live)
    }
}

// MARK: - Empty state

private struct ChatEmptyState: View {
    let topic: AskTopic

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            NoraHeadline(dim: "Ask about", bright: subject, size: 34)
            Text("Answers come from your own data. Nora never diagnoses.")
                .font(NoraFont.callout)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var subject: String {
        switch topic {
        case .general: "your day."
        case .sleep: "your sleep."
        case .readiness: "your recovery."
        case .activity: "your activity."
        case .heart: "your heart."
        }
    }
}

// MARK: - Message

struct ChatMessageRow: View {
    let message: ChatMessage
    let isLast: Bool
    var onRetry: () -> Void

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 56)
                Text(message.text)
                    .font(NoraFont.body)
                    .foregroundStyle(Palette.textPrimary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Palette.surfaceRaised, in: .rect(cornerRadius: 20, style: .continuous))
            }
        case .assistant:
            AssistantReply(message: message, isLast: isLast, onRetry: onRetry)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct AssistantReply: View {
    let message: ChatMessage
    let isLast: Bool
    var onRetry: () -> Void
    @State private var showReasoning = false
    @State private var copied = false
    /// Streamed pieces still fading in, oldest first.
    @State private var arrivals: [(count: Int, at: Date)] = []
    /// Set once the last piece has finished fading, which stops the clock.
    @State private var settled = true
    private static let fadeDuration: TimeInterval = 0.55
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ThinkingRow(message: message, expanded: $showReasoning)

            if !message.text.isEmpty {
                TimelineView(.animation(paused: settled)) { context in
                    NoraMarkdown(text: message.text, tails: tails(at: context.date))
                }
                    .font(NoraFont.body)
                    .foregroundStyle(Palette.textPrimary)
                    .lineSpacing(3)
                    .textSelection(.enabled)
            }

            if case .failed(let reason) = message.phase {
                VStack(alignment: .leading, spacing: 6) {
                    Text(reason)
                        .font(NoraFont.callout)
                        .foregroundStyle(Palette.attention)
                    if let url = message.helpURL {
                        Link("Open ChatGPT usage", destination: url)
                            .font(NoraFont.callout.weight(.medium))
                            .foregroundStyle(Palette.textPrimary)
                    }
                }
            } else if message.phase == .stopped {
                Text("Stopped")
                    .font(NoraFont.caption)
                    .foregroundStyle(Palette.textTertiary)
            }

            actions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Each revealed piece fades in quickly; what's already there never moves.
        .onChange(of: message.text) { old, new in
            guard message.isActive, !reduceMotion, new.count > old.count else { return }
            let count = SummaryMarkup.visibleCount(String(new.dropFirst(old.count)))
            guard count > 0 else { return }
            arrivals.removeAll { Date.now.timeIntervalSince($0.at) > Self.fadeDuration }
            arrivals.append((count, .now))
            settled = false
        }
        // Stop the clock once the last piece has finished fading.
        .task(id: arrivals.last?.at) {
            guard let last = arrivals.last?.at else { return }
            try? await Task.sleep(for: .seconds(Self.fadeDuration - Date.now.timeIntervalSince(last) + 0.05))
            guard !Task.isCancelled else { return }
            arrivals.removeAll()
            settled = true
        }
    }

    /// Each piece's fade at `now`, newest first, eased out so it clears quickly
    /// and settles gently.
    private func tails(at now: Date) -> [TailFade] {
        arrivals.reversed().compactMap { a in
            let t = min(1, max(0, now.timeIntervalSince(a.at) / Self.fadeDuration))
            let eased = 1 - pow(1 - t, 3)
            return TailFade(count: a.count, progress: eased)
        }
    }

    /// Always laid out (only faded in) so it never pushes the answer when it appears.
    private var actions: some View {
        HStack(spacing: 0) {
            Button {
                UIPasteboard.general.string = message.text
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
                    // Glyph on the text's edge; the 44 pt target extends to the right.
                    .frame(width: 44, height: 44, alignment: .leading)
                    .contentShape(.rect)
            }
            .accessibilityLabel(copied ? "Copied" : "Copy")
            .disabled(message.text.isEmpty)

            if isLast {
                Button(action: onRetry) {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel("Try again")
            }
            Spacer()
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(Palette.textTertiary)
        .buttonStyle(.pressable)
        .frame(height: 44)
        .opacity(message.isActive ? 0 : 1)
        .allowsHitTesting(!message.isActive)
        .animation(Motion.standard, value: message.isActive)
        .sensoryFeedback(.success, trigger: copied) { _, new in new }
    }
}

/// The fixed-height row above an answer: a working pill with what Nora is doing and
/// a live timer while it thinks; afterwards "Thought for 6s", which unfolds the
/// model's reasoning summary.
private struct ThinkingRow: View {
    let message: ChatMessage
    @Binding var expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if message.phase == .thinking {
                TimelineView(.periodic(from: message.startedAt, by: 1)) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(message.startedAt)))
                    HStack(spacing: 8) {
                        Image(systemName: "sparkle")
                            .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
                        Text(label(elapsed: elapsed))
                            .lineLimit(1)
                            .contentTransition(.opacity)
                        Text("\(elapsed)s").monospacedDigit().foregroundStyle(Palette.textTertiary)
                    }
                    .animation(Motion.standard, value: label(elapsed: elapsed))
                }
                .font(NoraFont.callout)
                .foregroundStyle(Palette.textSecondary)
                .frame(minHeight: 28)
                .accessibilityLabel("Nora is thinking")
            } else if !message.reasoning.isEmpty || (message.thoughtFor ?? 0) >= 1 {
                Button {
                    withAnimation(Motion.standard) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text("Thought for \(Int((message.thoughtFor ?? 0).rounded()))s").monospacedDigit()
                        if !message.reasoning.isEmpty {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .rotationEffect(.degrees(expanded ? 90 : 0))
                        }
                    }
                    .font(NoraFont.callout)
                    .foregroundStyle(Palette.textTertiary)
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(message.reasoning.isEmpty)
                .padding(.vertical, -8)

                if expanded {
                    NoraMarkdown(text: message.reasoning)
                        .font(NoraFont.callout)
                        .foregroundStyle(Palette.textSecondary)
                        .padding(.leading, 12)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Palette.hairline).frame(width: 2)
                        }
                        .transition(.opacity)
                }
            }
        }
    }

    /// Rolls through what's happening: reading the data, then the latest reasoning
    /// headline once the model shares one.
    private func label(elapsed: Int) -> String {
        if let headline = Self.headline(message.reasoning) { return headline }
        return elapsed < 2 ? "Reading your data" : "Thinking"
    }

    /// The last bold title in a reasoning summary ("**Comparing HRV**" → "Comparing HRV").
    static func headline(_ reasoning: String) -> String? {
        let parts = reasoning.components(separatedBy: "**")
        guard parts.count >= 3 else { return nil }
        let title = parts[parts.count - (parts.count % 2 == 0 ? 3 : 2)].trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty || title.count > 60 ? nil : title
    }
}

// MARK: - Composer

/// The input: a calm rounded field on Nora's surface, growing to five lines,
/// with one round button that sends (or stops a reply).
struct ChatComposer: View {
    @Binding var draft: String
    var focused: FocusState<Bool>.Binding
    let isStreaming: Bool
    var onSend: (String) -> Void
    var onStop: () -> Void

    private var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask anything", text: $draft, axis: .vertical)
                .font(NoraFont.body)
                .foregroundStyle(Palette.textPrimary)
                .tint(Palette.textPrimary)
                .lineLimit(1...5)
                .focused(focused)
                .padding(.vertical, 14)
                .onSubmit { if canSend { onSend(draft) } }

            Button {
                if isStreaming { onStop() } else if canSend { onSend(draft) }
            } label: {
                let active = isStreaming || canSend
                Image(systemName: isStreaming ? "stop.fill" : "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(active ? Palette.canvas : Palette.textTertiary)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(active ? Palette.textPrimary : Palette.surfaceRaised))
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .buttonStyle(.pressable)
            .disabled(!isStreaming && !canSend)
            .accessibilityLabel(isStreaming ? "Stop" : "Send")
            .padding(.bottom, 3)
        }
        .padding(.leading, 18)
        .padding(.trailing, 4)
        .background(Palette.surface, in: .rect(cornerRadius: 26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(Palette.hairline))
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(Palette.canvas)
        .animation(Motion.quick, value: isStreaming)
        .animation(Motion.quick, value: canSend)
    }
}

/// Questions worth asking, as quiet rows in the conversation (like the Ask Nora
/// dropdown): under the headline on a new chat, and under each finished answer.
struct ChatSuggestions: View {
    let questions: [String]
    var onPick: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(questions, id: \.self) { q in
                Button { onPick(q) } label: {
                    HStack(spacing: 12) {
                        Text(q)
                            .font(NoraFont.body)
                            .foregroundStyle(Palette.textSecondary)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Palette.textTertiary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.pressable)
                if q != questions.last {
                    Rectangle().fill(Palette.hairline).frame(height: 1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }
}

// MARK: - Sign-in prompt

/// What chat shows until Nora Intelligence can run: the onboarding headline, one
/// line of copy and Nora's primary button.
struct IntelligenceSignInPrompt: View {
    @Environment(Intelligence.self) private var intelligence

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NoraHeadline(dim: headline.dim, bright: headline.bright)
            Text(detail)
                .font(NoraFont.body)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 16)

            Spacer(minLength: 32)

            VStack(spacing: 14) {
                if intelligence.status == .signedIn {
                    if intelligence.isLoadingModels {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 52)
                    } else {
                        NoraPrimaryButton(title: "Try again") {
                            Task { await intelligence.refreshModels(force: true) }
                        }
                    }
                } else {
                    ContinueWithChatGPTButton()
                }
                Text(intelligence.signInError ?? "No API key needed. Usage counts toward your ChatGPT plan.")
                    .font(NoraFont.caption)
                    .foregroundStyle(intelligence.signInError == nil ? Palette.textSecondary : Palette.attention)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, Layout.textInset)
        .padding(.top, 28)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { if intelligence.status == .signedIn { await intelligence.refreshModels() } }
    }

    private var headline: (dim: String, bright: String) {
        switch intelligence.status {
        case .needsSignIn: ("Sign in", "again.")
        case .planUnavailable: ("Your plan", "isn't supported.")
        case .signedIn: ("Finding", "your models.")
        default: ("Ask Nora", "anything.")
        }
    }

    private var detail: String {
        switch intelligence.status {
        case .needsSignIn: "Your ChatGPT session ended. Sign in to keep your daily summary and Ask Nora."
        case .planUnavailable: intelligence.notice ?? "Nora works with ChatGPT Plus and Pro when plan usage is allowed."
        case .signedIn: "Checking which models your ChatGPT plan offers."
        default: "Nora writes your daily summary and answers questions about your sleep, recovery and heart, using your ChatGPT plan."
        }
    }
}

/// "Continue with ChatGPT" (the label OpenAI's sign-in guidelines ask for), in
/// Nora's primary button style.
struct ContinueWithChatGPTButton: View {
    @Environment(Intelligence.self) private var intelligence

    var body: some View {
        NoraPrimaryButton(title: "Continue with ChatGPT", busy: intelligence.status == .signingIn) {
            Task { await intelligence.signIn() }
        }
    }
}

/// The chat's scroll state, in content-offset coordinates, with the insets (the
/// navigation bar, the composer, the keyboard) counted in, so the bottom is
/// really the bottom.
struct ScrollMetrics: Equatable {
    var offsetX: CGFloat = 0
    var restingX: CGFloat = 0
    var contentHeight: CGFloat = 0
    /// The offset at which the last line sits just above the composer.
    var bottomY: CGFloat = 0
    var isAtBottom = true

    init() {}

    init(_ geo: ScrollGeometry) {
        offsetX = geo.contentOffset.x
        restingX = -geo.contentInsets.leading
        contentHeight = geo.contentSize.height
        // The furthest UIKit will scroll: content plus the bottom inset, less the
        // full height of the view (whichever measure includes the insets).
        let height = max(geo.containerSize.height, geo.visibleRect.height)
        bottomY = max(-geo.contentInsets.top, geo.contentSize.height + geo.contentInsets.bottom - height)
        isAtBottom = bottomY - geo.contentOffset.y <= 24
    }
}
