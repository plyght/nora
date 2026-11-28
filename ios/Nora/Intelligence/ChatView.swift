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

    @Environment(Intelligence.self) private var intelligence
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var chat: ChatSession?
    @State private var draft = ""
    @State private var atBottom = true
    @State private var position = ScrollPosition(edge: .bottom)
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
            .background(Palette.canvas)
            .navigationTitle("Ask Nora")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
                if let name = intelligence.selectedModel?.displayName, intelligence.isReady {
                    ToolbarItem(placement: .topBarLeading) {
                        Text(name)
                            .font(NoraFont.caption)
                            .foregroundStyle(Palette.textTertiary)
                    }
                }
            }
        }
        .presentationDragIndicator(.visible)
        .onAppear { if chat == nil { chat = intelligence.chat(for: topic) } }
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
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .scrollTargetLayout()
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .scrollPosition($position)
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: Bool.self) { geo in
            geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 48
        } action: { _, isAtBottom in
            atBottom = isAtBottom
        }
        // Follow the stream only while the reader is at the bottom.
        .onChange(of: chat.messages.last.map { $0.text.count + $0.reasoning.count }) { _, _ in
            if atBottom { position.scrollTo(edge: .bottom) }
        }
        .onChange(of: chat.messages.count) { _, _ in
            withAnimation(Motion.standard) { position.scrollTo(edge: .bottom) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                if !atBottom, !chat.messages.isEmpty {
                    Button {
                        withAnimation(Motion.standard) { position.scrollTo(edge: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .accessibilityLabel("Jump to latest")
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
                ChatComposer(
                    draft: $draft,
                    focused: $focused,
                    suggestions: suggestions(chat),
                    isStreaming: chat.isStreaming,
                    onSend: { send($0, in: chat) },
                    onStop: { chat.stop() })
            }
            .animation(Motion.quick, value: atBottom)
        }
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
            Image(systemName: "sparkle")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Palette.textPrimary)
                .frame(width: 44, height: 44)
                .background(Palette.surface, in: .rect(cornerRadius: 14, style: .continuous))
            Text(topic == .general ? "Ask Nora" : topic.buttonTitle)
                .font(NoraFont.title)
                .foregroundStyle(Palette.textPrimary)
            Text("Answers come from your own scores, sleep and vitals, using your ChatGPT plan. Nora never diagnoses.")
                .font(NoraFont.callout)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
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
        }
    }
}

private struct AssistantReply: View {
    let message: ChatMessage
    let isLast: Bool
    var onRetry: () -> Void
    @State private var showReasoning = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ThinkingRow(message: message, expanded: $showReasoning)

            if !message.text.isEmpty {
                NoraMarkdown(text: message.text)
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
                    .frame(width: 44, height: 44)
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
        .padding(.leading, -13) // align the first glyph with the text, keep the 44 pt target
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

/// A Liquid Glass input bar: grows with the text up to five lines; send and stop
/// share one spot; topic suggestions ride above it until they're used.
struct ChatComposer: View {
    @Binding var draft: String
    var focused: FocusState<Bool>.Binding
    let suggestions: [String]
    let isStreaming: Bool
    var onSend: (String) -> Void
    var onStop: () -> Void

    private var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !suggestions.isEmpty, draft.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(suggestions, id: \.self) { s in
                            Button { onSend(s) } label: {
                                Text(s)
                                    .font(NoraFont.callout)
                                    .foregroundStyle(Palette.textPrimary)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 44)
                                    .glassEffect(.regular.interactive(), in: .capsule)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
                .transition(.opacity)
            }

            HStack(alignment: .bottom, spacing: 4) {
                TextField("Ask about your data", text: $draft, axis: .vertical)
                    .font(NoraFont.body)
                    .lineLimit(1...5)
                    .focused(focused)
                    .padding(.leading, 18)
                    .padding(.vertical, 12)
                    .onSubmit { if canSend { onSend(draft) } }

                Button {
                    if isStreaming { onStop() } else if canSend { onSend(draft) }
                } label: {
                    Image(systemName: isStreaming ? "stop.fill" : "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .contentTransition(.symbolEffect(.replace))
                        .foregroundStyle(Palette.canvas)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(isStreaming || canSend ? Palette.textPrimary : Palette.textTertiary))
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.pressable)
                .disabled(!isStreaming && !canSend)
                .accessibilityLabel(isStreaming ? "Stop" : "Send")
            }
            .padding(2)
            .glassEffect(.regular, in: .rect(cornerRadius: 24, style: .continuous))
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 8)
        .animation(Motion.standard, value: suggestions)
        .animation(Motion.quick, value: isStreaming)
    }
}

// MARK: - Sign-in prompt

/// What chat and other entry points show until Nora Intelligence can run.
struct IntelligenceSignInPrompt: View {
    @Environment(Intelligence.self) private var intelligence

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "sparkle")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Palette.textPrimary)
                .frame(width: 44, height: 44)
                .background(Palette.surface, in: .rect(cornerRadius: 14, style: .continuous))
            Text(title)
                .font(NoraFont.title)
                .foregroundStyle(Palette.textPrimary)
            Text(detail)
                .font(NoraFont.callout)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if intelligence.status == .signedIn {
                if intelligence.isLoadingModels {
                    ProgressView()
                } else {
                    Button("Try again") { Task { await intelligence.refreshModels(force: true) } }
                        .buttonStyle(.glass)
                }
            } else {
                ContinueWithChatGPTButton()
            }
            if let error = intelligence.signInError {
                Text(error).font(NoraFont.caption).foregroundStyle(Palette.attention)
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { if intelligence.status == .signedIn { await intelligence.refreshModels() } }
    }

    private var title: String {
        switch intelligence.status {
        case .needsSignIn: "Sign in again"
        case .planUnavailable: "ChatGPT plan not available"
        case .signedIn: "Finding models"
        default: "Nora Intelligence"
        }
    }

    private var detail: String {
        switch intelligence.status {
        case .needsSignIn: "Your ChatGPT session ended. Sign in again to keep your daily summary and Ask Nora."
        case .planUnavailable: intelligence.notice ?? "Nora can only use ChatGPT Plus or Pro plans. You can try again after allowing plan usage."
        case .signedIn: "Nora is checking which models your plan offers."
        default: "Use your ChatGPT plan to write your daily summary and answer questions about your sleep, readiness, activity and heart. No API key needed."
        }
    }
}

/// "Continue with ChatGPT", the label OpenAI's sign-in guidelines ask for.
struct ContinueWithChatGPTButton: View {
    @Environment(Intelligence.self) private var intelligence

    var body: some View {
        Button {
            Task { await intelligence.signIn() }
        } label: {
            HStack(spacing: 8) {
                if intelligence.status == .signingIn { ProgressView().controlSize(.small) }
                Text("Continue with ChatGPT").font(NoraFont.body.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.glass)
        .foregroundStyle(Palette.textPrimary)
        .disabled(intelligence.status == .signingIn)
    }
}
