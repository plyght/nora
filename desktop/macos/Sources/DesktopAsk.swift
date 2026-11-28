import SwiftUI

/// Ask Nora on the Mac: the iPhone's ChatGPT sign-in and chat model (shared
/// verbatim), in a Mac layout. Your questions sit right in quiet bubbles, Nora's
/// answers are full-width prose that fades in as it streams.
struct DesktopAskPage: View {
    @Bindable var model: DesktopModel
    var intelligence: Intelligence { model.intelligence }
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var chat: ChatSession { intelligence.chat(for: .general) }

    var body: some View {
        if intelligence.isReady {
            conversation
        } else {
            signIn
        }
    }

    // MARK: Signed out

    private var signIn: some View {
        VStack(alignment: .leading, spacing: 18) {
            Digest.render("Ask about your **sleep**, **recovery** and **activity**, in plain language.")
                .font(NoraFont.digest)
                .fixedSize(horizontal: false, vertical: true)
            Text("Sign in with your ChatGPT account. Nora sends the day's figures with each question you ask, and nothing before you ask.")
                .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button {
                    Task { await intelligence.signIn() }
                } label: {
                    Text(intelligence.status == .signingIn ? "Signing in…" : "Continue with ChatGPT")
                        .frame(minWidth: 180)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(intelligence.status == .signingIn)
                if intelligence.status == .signingIn { ProgressView().controlSize(.small) }
            }
            if let error = intelligence.signInError ?? intelligence.notice {
                Text(error).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
            }
            if intelligence.status == .planUnavailable {
                Text("This ChatGPT plan can't be used here yet.")
                    .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .padding(.top, 8)
    }

    // MARK: Conversation

    private var conversation: some View {
        VStack(alignment: .leading, spacing: 20) {
            if chat.messages.isEmpty {
                Digest.render("Ask about **your day**.")
                    .font(NoraFont.digest)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(AskTopic.general.suggestions.prefix(4), id: \.self) { question in
                        Button { send(question) } label: {
                            HStack {
                                Text(question).foregroundStyle(Palette.textPrimary)
                                Spacer()
                                Image(systemName: "arrow.up.right").foregroundStyle(Palette.textSecondary)
                            }
                            .font(NoraFont.body)
                            .padding(.vertical, 11)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            ForEach(chat.messages) { message in
                if message.role == .user {
                    HStack {
                        Spacer(minLength: 80)
                        Text(message.text)
                            .font(NoraFont.body)
                            .foregroundStyle(Palette.textPrimary)
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(Palette.surfaceRaised, in: .rect(cornerRadius: 16, style: .continuous))
                            .textSelection(.enabled)
                    }
                } else {
                    DesktopReply(message: message)
                }
            }
            composer
        }
        .frame(maxWidth: 720, alignment: .leading)
        .onAppear { focused = true }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Ask anything", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(NoraFont.body)
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit { send(draft) }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Palette.surface, in: .rect(cornerRadius: 18, style: .continuous))
            Button {
                if chat.isStreaming { chat.stop() } else { send(draft) }
            } label: {
                Image(systemName: chat.isStreaming ? "stop.fill" : "arrow.up")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 30, height: 30)
                    .background(Palette.textPrimary, in: .circle)
                    .foregroundStyle(Palette.canvas)
            }
            .buttonStyle(.plain)
            .disabled(!chat.isStreaming && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.top, 4)
    }

    private func send(_ text: String) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !chat.isStreaming else { return }
        draft = ""
        chat.send(question, context: context())
    }

    private func context() -> String {
        guard let snapshot = model.snapshot else { return "No data has synced from the ring yet." }
        let live = model.feed.last.map { LiveReading(bpm: $0.bpm, at: $0.date, isLive: model.feed.state == .streaming) }
        return HealthContext.build(snapshot: snapshot, day: model.record, live: live)
    }
}

/// One answer: the thinking state, then the reply as it streams, each new piece
/// fading in on its own clock (as on iPhone).
private struct DesktopReply: View {
    let message: ChatMessage
    @State private var arrivals: [(count: Int, at: Date)] = []
    @State private var settled = true
    private static let fadeDuration: TimeInterval = 0.55

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if message.text.isEmpty, message.isActive {
                Text("Thinking…").font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
            }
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
                Text(reason).font(NoraFont.callout).foregroundStyle(Palette.attention)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: message.text) { old, new in
            guard message.isActive, new.count > old.count else { return }
            let count = SummaryMarkup.visibleCount(String(new.dropFirst(old.count)))
            guard count > 0 else { return }
            arrivals.removeAll { Date.now.timeIntervalSince($0.at) > Self.fadeDuration }
            arrivals.append((count, .now))
            settled = false
        }
        .task(id: arrivals.last?.at) {
            guard let last = arrivals.last?.at else { return }
            try? await Task.sleep(for: .seconds(Self.fadeDuration - Date.now.timeIntervalSince(last) + 0.05))
            guard !Task.isCancelled else { return }
            arrivals.removeAll()
            settled = true
        }
    }

    private func tails(at now: Date) -> [TailFade] {
        arrivals.reversed().map { a in
            let t = min(1, max(0, now.timeIntervalSince(a.at) / Self.fadeDuration))
            return TailFade(count: a.count, progress: 1 - pow(1 - t, 3))
        }
    }
}
