import Foundation
import Observation

/// A model-written summary of one day, with what it was written from.
nonisolated struct DailySummary: Codable, Hashable, Sendable {
    var dayID: String
    var text: String
    /// `Intelligence.summaryKey` at generation time.
    var key: String
    var model: String
    var generatedAt: Date
}

/// Nora Intelligence: the user's ChatGPT subscription (Sign in with ChatGPT – plan
/// usage) behind a calm summary of the day and an "Ask Nora" chat. One instance,
/// owned by AppModel and injected through the environment.
@Observable
final class Intelligence {
    enum Status: Equatable {
        case signedOut, signingIn, signedIn
        /// Signed in, but the grant lacks `chatgpt.tokens.use.direct`, or the plan isn't eligible.
        case planUnavailable
        /// The session ended (refresh token dead or access revoked): sign in again.
        case needsSignIn
    }

    private(set) var status: Status
    private(set) var email: String?
    private(set) var signInError: String?
    /// A calm, user-facing note about the last problem (usage limit, offline…).
    private(set) var notice: String?

    // MARK: Models and speed

    private(set) var allModels: [ModelInfo] = []
    private(set) var isLoadingModels = false
    /// The few newest listed models, in the server's order.
    var models: [ModelInfo] { ModelCatalog.recent(allModels) }

    var selectedModelSlug: String? {
        didSet { defaults.set(selectedModelSlug, forKey: Keys.model); probeSpeedIfNeeded() }
    }
    var selectedModel: ModelInfo? {
        models.first { $0.slug == selectedModelSlug } ?? models.first
    }

    var speed: SpeedChoice {
        didSet { defaults.set(speed.rawValue, forKey: Keys.speed); probeSpeedIfNeeded() }
    }
    /// Speeds that work for the selected model (tiers the server rejected are gone).
    var availableSpeeds: [SpeedChoice] {
        guard let m = selectedModel else { return [.standard] }
        return SpeedTiers.options(for: m, rejected: rejectedTiers).map(\.0)
    }
    /// True while a speed tier is being tried once for real.
    private(set) var checkingSpeed = false
    private var rejectedTiers: Set<String>
    private var verifiedTiers: Set<String>

    /// `service_tier` for chat replies right now.
    var chatServiceTier: String? {
        guard let m = selectedModel else { return nil }
        return SpeedTiers.tier(for: speed, model: m, rejected: rejectedTiers)
    }

    var isReady: Bool { status == .signedIn && selectedModel != nil }

    // MARK: Summaries

    private(set) var summaries: [String: DailySummary]
    private(set) var generating: Set<String> = []
    private var lastFailure: [String: Date] = [:]
    private var pausedUntil: Date?
    /// Never more often than this automatically, per day.
    static let summaryInterval: TimeInterval = 30 * 60

    // MARK: Chat

    @ObservationIgnored private var chats: [AskTopic: ChatSession] = [:]

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let session = ChatGPTSession.shared
    @ObservationIgnored private var signInFlow: ChatGPTSignInFlow?
    @ObservationIgnored private var modelsFetchedAt: Date?

    private enum Keys {
        static let model = "intelligence.model"
        static let speed = "intelligence.speed"
        static let rejected = "intelligence.rejectedTiers"
        static let verified = "intelligence.verifiedTiers"
        static let summaries = "intelligence.summaries"
        static let catalog = "intelligence.catalog"
        static let catalogETag = "intelligence.catalogETag"
    }

    init() {
        let d = UserDefaults.standard
        let saved = IntelligenceKeychain.credentials()
        status = saved == nil ? .signedOut : (saved!.grantsPlanUsage ? .signedIn : .planUnavailable)
        email = saved?.email
        selectedModelSlug = d.string(forKey: Keys.model)
        speed = SpeedChoice(rawValue: d.string(forKey: Keys.speed) ?? "") ?? .standard
        rejectedTiers = Set(d.stringArray(forKey: Keys.rejected) ?? [])
        verifiedTiers = Set(d.stringArray(forKey: Keys.verified) ?? [])
        summaries = (d.data(forKey: Keys.summaries)).flatMap { try? JSONDecoder().decode([String: DailySummary].self, from: $0) } ?? [:]
        if saved != nil, let cached = d.data(forKey: Keys.catalog) { allModels = (try? ModelCatalog.parse(cached)) ?? [] }
        if Self.isDemo { enterDemo() }
    }

    // MARK: Demo (CI screenshots: `-NoraIntelligenceDemo YES`)

    /// Signed in with sample models, a written summary and a seeded conversation;
    /// nothing touches the network.
    static let isDemo = UserDefaults.standard.bool(forKey: "NoraIntelligenceDemo")

    /// Whether the model writes the screens' summary sentences. Off: Nora's own
    /// sentences are instant, offline and use none of the plan; the model answers
    /// questions in Ask Nora.
    static let modelWritesSummaries = false

    private func enterDemo() {
        // `-NoraSignInPrompt YES`: the signed-out state, for its screenshot.
        guard !UserDefaults.standard.bool(forKey: "NoraSignInPrompt") else { status = .signedOut; return }
        status = .signedIn
        email = "you@example.com"
        let model = { (slug: String, name: String) in
            ModelInfo(slug: slug, displayName: name, visibility: "list", efforts: ["low", "medium", "high"],
                      defaultEffort: "medium", serviceTiers: [], speedTiers: ["fast"])
        }
        allModels = [model("gpt-6.2-sol", "GPT-6.2 Sol"), model("gpt-6.2-astra", "GPT-6.2 Astra"),
                     model("gpt-6.1-sol", "GPT-6.1 Sol"), model("gpt-6-luna", "GPT-6 Luna")]
        selectedModelSlug = allModels.first?.slug
    }

    // MARK: Sign in / out

    func signIn() async {
        guard status != .signingIn else { return }
        let previous = status
        status = .signingIn
        signInError = nil
        var hint: String?
        if previous == .needsSignIn { hint = await session.current?.idToken }
        let flow = ChatGPTSignInFlow()
        signInFlow = flow
        defer { signInFlow = nil }
        do {
            let credentials = try await flow.run(idTokenHint: hint)
            await session.install(credentials)
            email = credentials.email
            status = credentials.grantsPlanUsage ? .signedIn : .planUnavailable
            if !credentials.grantsPlanUsage { signInError = SignInError.planNotGranted.message }
            notice = nil
            pausedUntil = nil
            lastFailure = [:]
            await refreshModels(force: true)
        } catch let error as SignInError {
            status = previous
            signInError = error == .cancelled ? nil : error.message
        } catch {
            status = previous
            signInError = SignInError.network(error.localizedDescription).message
        }
    }

    func signOut() async {
        for chat in chats.values { chat.stop() }
        chats = [:]
        if let old = await session.clear() { await ChatGPTSession.revoke(old) }
        status = .signedOut
        email = nil
        notice = nil
        signInError = nil
        allModels = []
        summaries = [:]
        defaults.removeObject(forKey: Keys.summaries)
        defaults.removeObject(forKey: Keys.catalog)
        defaults.removeObject(forKey: Keys.catalogETag)
    }

    // MARK: Models

    /// Refetches the catalog (it changes server-side as new models ship). Cheap with
    /// the ETag; automatic refreshes happen at most every few hours.
    func refreshModels(force: Bool = false) async {
        guard !Self.isDemo, status == .signedIn || status == .planUnavailable, !isLoadingModels else { return }
        if !force, let at = modelsFetchedAt, Date.now.timeIntervalSince(at) < 6 * 3600, !allModels.isEmpty { return }
        isLoadingModels = true
        defer { isLoadingModels = false }
        do {
            var token = try await session.accessToken()
            var result: (data: Data?, etag: String?, status: Int)
            do {
                result = try await ResponsesClient.models(accessToken: token, etag: force ? nil : defaults.string(forKey: Keys.catalogETag))
            } catch let e as ResponsesError where e.kind == .reauthenticate {
                token = try await session.accessToken(forceRefresh: true)
                result = try await ResponsesClient.models(accessToken: token, etag: nil)
            }
            modelsFetchedAt = .now
            if let data = result.data, let parsed = try? ModelCatalog.parse(data), !parsed.isEmpty {
                allModels = parsed
                defaults.set(data, forKey: Keys.catalog)
                defaults.set(result.etag, forKey: Keys.catalogETag)
            }
            if let slug = selectedModelSlug, !models.contains(where: { $0.slug == slug }) {
                selectedModelSlug = models.first?.slug
            }
        } catch {
            handle(error)
        }
    }

    // MARK: Requests

    /// Streams one response. Refreshes the token once on 401; on
    /// `subscription_sharing_unsupported_capability` removes what `error.param`
    /// names (remembering rejected speed tiers) and retries, never resending the
    /// same body. Throws `ResponsesError` or `CancellationError`.
    func stream(_ initial: ResponsesRequestBody, retryUnsupported: Bool = true,
                onEvent: (ResponsesEvent) -> Void) async throws {
        var body = initial
        var refreshed = false
        var forceRefresh = false
        for _ in 0..<4 {
            var started = false
            do {
                let token: String
                do { token = try await session.accessToken(forceRefresh: forceRefresh) }
                catch { throw authError(error) }
                forceRefresh = false
                for try await event in ResponsesClient.events(for: body.urlRequest(accessToken: token)) {
                    switch event {
                    case .failed(let e): throw e
                    case .textDelta, .reasoningDelta: started = true
                    default: break
                    }
                    onEvent(event)
                    if event.isTerminal { return }
                }
                try Task.checkCancellation()
                throw ResponsesError(message: "The reply ended early.")
            } catch let e as ResponsesError {
                if e.kind == .reauthenticate, !refreshed, !started {
                    refreshed = true
                    forceRefresh = true
                    continue
                }
                if e.kind == .unsupported, retryUnsupported, !started {
                    var next = body.removing(param: e.param)
                    if next == nil, body.serviceTier != nil {
                        // No usable param: the speed override is the likeliest culprit.
                        next = body
                        next?.serviceTier = nil
                    }
                    if let next {
                        if let tier = body.serviceTier, next.serviceTier == nil { rejectTier(tier, model: body.model) }
                        body = next
                        continue
                    }
                }
                if e.kind == .unsupported, let tier = body.serviceTier, e.param?.contains("service_tier") ?? true {
                    rejectTier(tier, model: body.model)
                }
                handle(e)
                throw e
            }
        }
        throw ResponsesError(message: "Couldn't find settings this model accepts.")
    }

    private func authError(_ error: any Error) -> ResponsesError {
        switch error as? ChatGPTAuthError {
        case .network(let m): return .offline(m)
        case .server(let m): return ResponsesError(message: m)
        default: return ResponsesError(code: "subscription_sharing_invalid_user")
        }
    }

    private func handle(_ error: any Error) {
        if Self.isDemo { return }
        if let auth = error as? ChatGPTAuthError {
            if auth == .reauthRequired || auth == .signedOut { status = .needsSignIn }
            return
        }
        guard let e = error as? ResponsesError else { return }
        switch e.kind {
        case .usageLimit:
            pausedUntil = Date.now.addingTimeInterval(3600)
            notice = e.friendlyMessage
        case .notEligible:
            status = .planUnavailable
            notice = e.friendlyMessage
        case .reauthenticate:
            status = .needsSignIn
        case .temporarilyUnavailable, .rateLimited:
            pausedUntil = Date.now.addingTimeInterval(5 * 60)
        default:
            break
        }
    }

    private func rejectTier(_ tier: String, model: String) {
        let key = SpeedTiers.key(model, tier)
        rejectedTiers.insert(key)
        verifiedTiers.remove(key)
        defaults.set(Array(rejectedTiers), forKey: Keys.rejected)
        defaults.set(Array(verifiedTiers), forKey: Keys.verified)
        if model == selectedModel?.slug, !availableSpeeds.contains(speed) { speed = .standard }
    }

    /// When the server doesn't list tiers, a chosen speed is tried once with a tiny
    /// request; if it's rejected the option disappears and speed goes back to Standard.
    private func probeSpeedIfNeeded() {
        guard isReady, let model = selectedModel, SpeedTiers.needsProbe(speed, model: model),
              let tier = chatServiceTier, !verifiedTiers.contains(SpeedTiers.key(model.slug, tier)),
              !checkingSpeed else { return }
        checkingSpeed = true
        Task {
            defer { checkingSpeed = false }
            let body = ResponsesRequestBody(
                model: model.slug, instructions: "Reply with the single word OK.",
                turns: [ChatTurn(role: .user, text: "OK?")],
                effort: ModelCatalog.effort("low", supported: model.efforts), reasoningSummary: false,
                serviceTier: tier, verbosity: nil)
            do {
                try await stream(body, retryUnsupported: false) { _ in }
                verifiedTiers.insert(SpeedTiers.key(model.slug, tier))
                defaults.set(Array(verifiedTiers), forKey: Keys.verified)
            } catch let e as ResponsesError where e.kind == .unsupported {
                notice = "\(speed.title) isn't available for \(model.displayName)."
            } catch {}
        }
    }

    // MARK: Daily summary

    /// What a summary of `day` depends on: its data, plus the part of the day for
    /// today (the greeting changes morning → afternoon → evening).
    func summaryKey(for day: DayRecord, now: Date = .now, calendar: Calendar = .current) -> String {
        let fp = HealthContext.fingerprint(day)
        return calendar.isDate(day.date, inSameDayAs: now) ? fp + "|" + NoraPrompt.partOfDay(now, calendar: calendar) : fp
    }

    /// The model's summary for `day`, if any (possibly from slightly older data while
    /// a fresher one is pending; the caller shows its template fallback otherwise).
    func summary(for day: DayRecord, topic: AskTopic = .general) -> String? {
        guard status == .signedIn else { return nil }
        if Self.isDemo {
            switch topic {
            case .sleep: return "You slept {sleep} **7h 38m** and fell asleep fast; most of your **1h 42m of deep sleep** came before 2 am."
            case .activity: return "A steady day: {steps} **8,400 steps** and a 32-minute run put you **past your goal** by early evening."
            default: return "Good evening. You slept {sleep} **7h 38m** with plenty of deep sleep, and {hrv} **HRV is up on last week**, so it's a good day to push."
            }
        }
        return summaries[Self.summaryID(day, topic)]?.text
    }

    /// Where a summary is cached: the day for Today's, the day plus topic for a tab's.
    static func summaryID(_ day: DayRecord, _ topic: AskTopic) -> String {
        topic == .general ? day.id : day.id + ":" + topic.rawValue
    }

    /// Brings the summary of `day` up to date: generates it when missing, and
    /// regenerates after new data, debounced and at most every 30 minutes. Call
    /// from `.task(id: summaryKey(for:))` so a newer key cancels a pending wait.
    func updateSummary(day: DayRecord, snapshot: HealthSnapshot, live: LiveReading?,
                       topic: AskTopic = .general) async {
        guard isReady, !Self.isDemo, let model = selectedModel else { return }
        let key = summaryKey(for: day)
        let id = Self.summaryID(day, topic)
        let cached = summaries[id]
        if cached?.key == key { return }
        let isToday = Calendar.current.isDateInToday(day.date)
        // Past days: write once, don't keep chasing late syncs.
        if cached != nil, !isToday { return }

        // Debounce: a sync lands data in bursts.
        do {
            try await Task.sleep(for: .seconds(cached == nil ? 1.5 : 8))
            if let cached {
                let wait = cached.generatedAt.addingTimeInterval(Self.summaryInterval).timeIntervalSinceNow
                if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            }
        } catch { return }
        if let paused = pausedUntil, paused > .now { return }
        if let failed = lastFailure[id], Date.now.timeIntervalSince(failed) < 5 * 60 { return }
        guard !generating.contains(id) else { return }
        generating.insert(id)
        defer { generating.remove(id) }

        let now = Date.now
        let context = HealthContext.build(snapshot: snapshot, day: day, live: isToday ? live : nil, now: now)
        let body = ResponsesRequestBody(
            model: model.slug,
            instructions: NoraPrompt.summaryInstructions(topic: topic),
            turns: [ChatTurn(role: .user, text: NoraPrompt.summaryInput(
                context: context, greeting: isToday && topic == .general ? NoraPrompt.greeting(now) : nil))],
            effort: ModelCatalog.effort(NoraPrompt.summaryEffort, supported: model.efforts),
            reasoningSummary: false,
            serviceTier: nil, // background work: never spend a faster tier on it
            verbosity: "low")
        var text = ""
        do {
            try await stream(body) { event in
                if case .textDelta(let d) = event { text += d }
            }
        } catch is CancellationError {
            return // newer data arrived; the next task takes over
        } catch {
            lastFailure[id] = .now
            return
        }
        guard let clean = NoraPrompt.cleanSummary(text) else { lastFailure[id] = .now; return }
        summaries[id] = DailySummary(dayID: id, text: clean, key: key, model: model.slug, generatedAt: .now)
        lastFailure[id] = nil
        // Keep three weeks (Today's plus each tab's).
        if summaries.count > 63 {
            for old in summaries.keys.sorted().prefix(summaries.count - 63) { summaries[old] = nil }
        }
        defaults.set(try? JSONEncoder().encode(summaries), forKey: Keys.summaries)
    }

    // MARK: Chat

    /// The chat for `topic`: the recent one if it's still fresh, else a new one.
    func chat(for topic: AskTopic) -> ChatSession {
        if let existing = chats[topic],
           existing.isStreaming || Date.now.timeIntervalSince(existing.lastActivity) < 30 * 60 {
            return existing
        }
        let fresh = ChatSession(topic: topic, intelligence: self)
        if Self.isDemo, !UserDefaults.standard.bool(forKey: "NoraChatEmpty") { fresh.seedDemo() }
        chats[topic] = fresh
        return fresh
    }

    func dismissNotice() { notice = nil }
}

// MARK: - Chat session

nonisolated struct ChatMessage: Identifiable, Hashable, Sendable {
    enum Phase: Hashable, Sendable {
        case thinking, streaming, done, stopped
        case failed(String)
    }

    let id: UUID
    let role: ChatTurn.Role
    var text: String
    var reasoning = ""
    var phase: Phase
    let startedAt: Date
    var thoughtFor: TimeInterval?
    /// Where to go about a failure (ChatGPT usage settings after a usage limit).
    var helpURL: URL?

    var isActive: Bool { phase == .thinking || phase == .streaming }
}

@Observable
final class ChatSession: Identifiable {
    let id = UUID()
    let topic: AskTopic
    private(set) var messages: [ChatMessage] = []
    private(set) var lastActivity = Date.now
    var isStreaming: Bool { messages.last?.isActive ?? false }

    @ObservationIgnored private weak var intelligence: Intelligence?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pendingText = ""
    @ObservationIgnored private var pendingReasoning = ""
    @ObservationIgnored private var lastFlush = ContinuousClock.now
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    /// How long the stream may pause before a partial phrase is shown anyway.
    static let phrasePause = Duration.milliseconds(320)

    init(topic: AskTopic, intelligence: Intelligence) {
        self.topic = topic
        self.intelligence = intelligence
    }

    /// Sends `text`. `context` is the health digest at this moment.
    func send(_ text: String, context: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isStreaming else { return }
        messages.append(ChatMessage(id: UUID(), role: .user, text: trimmed, phase: .done, startedAt: .now))
        respond(context: context)
    }

    /// Answers the last user message again (after a failure or stop).
    func retry(context: String) {
        guard !isStreaming, let last = messages.last, last.role == .assistant else { return }
        messages.removeLast()
        respond(context: context)
    }

    func stop() {
        task?.cancel()
    }

    /// A finished sample exchange for screenshots (see `Intelligence.isDemo`).
    func seedDemo() {
        let now = Date.now
        messages = [
            ChatMessage(id: UUID(), role: .user, text: "Why was my deep sleep higher last night?",
                        phase: .done, startedAt: now.addingTimeInterval(-40)),
            ChatMessage(id: UUID(), role: .assistant, text: """
            Last night you got **1h 42m of deep sleep**, about 25 minutes more than your two-week average. A few things lined up:

            - **Earlier bedtime.** You were asleep by 10:48 pm, so more of the night fell in the first cycles, where most deep sleep happens.
            - **Lower heart rate.** Your resting HR settled at 52 bpm, 3 below usual, which usually comes with deeper, steadier sleep.
            - **A quieter evening.** No workout after 6 pm, and your stress stayed low through the evening.

            If you want more nights like this, keeping the earlier bedtime is the biggest lever.
            """, reasoning: "Comparing last night's stages with the 14-day baseline\nChecking bedtime, resting heart rate and evening activity",
                        phase: .done, startedAt: now.addingTimeInterval(-36), thoughtFor: 6),
        ]
    }

    private func respond(context: String) {
        lastActivity = .now
        let history = messages.compactMap { m -> ChatTurn? in
            guard m.role == .user || m.phase == .done || (m.phase == .stopped && !m.text.isEmpty) else { return nil }
            return ChatTurn(role: m.role, text: m.text)
        }
        messages.append(ChatMessage(id: UUID(), role: .assistant, text: "", phase: .thinking, startedAt: .now))
        let index = messages.count - 1
        pendingText = ""
        pendingReasoning = ""
        task = Task { await run(index: index, history: history, context: context) }
    }

    private func run(index: Int, history: [ChatTurn], context: String) async {
        guard let intelligence, let model = intelligence.selectedModel, intelligence.isReady else {
            messages[index].phase = .failed("Sign in with ChatGPT in Settings to ask Nora.")
            return
        }
        let body = ResponsesRequestBody(
            model: model.slug,
            instructions: NoraPrompt.chatInstructions(context: context, topic: topic),
            turns: history,
            effort: ModelCatalog.effort(NoraPrompt.chatEffort, supported: model.efforts),
            serviceTier: intelligence.chatServiceTier)
        do {
            try await intelligence.stream(body) { event in
                switch event {
                case .textDelta(let d):
                    if messages[index].phase == .thinking {
                        messages[index].phase = .streaming
                        messages[index].thoughtFor = Date.now.timeIntervalSince(messages[index].startedAt)
                    }
                    pendingText += d
                case .reasoningDelta(let d):
                    pendingReasoning += d
                case .reasoningPartAdded:
                    if !(messages[index].reasoning + pendingReasoning).isEmpty { pendingReasoning += "\n\n" }
                case .incomplete:
                    pendingText += pendingText.isEmpty && messages[index].text.isEmpty
                        ? "I couldn't finish that answer. Try asking a little differently."
                        : "\n\n(Cut short.)"
                default:
                    break
                }
                scheduleFlush(index)
            }
            flush(index, final: true)
            messages[index].phase = .done
        } catch is CancellationError {
            flush(index, final: true)
            messages[index].phase = .stopped
        } catch let e as ResponsesError {
            flush(index, final: true)
            messages[index].phase = .failed(e.friendlyMessage)
            if e.kind == .usageLimit { messages[index].helpURL = ResponsesError.usageSettingsURL }
        } catch {
            flush(index, final: true)
            messages[index].phase = .failed(ResponsesError().friendlyMessage)
        }
        if messages[index].thoughtFor == nil {
            messages[index].thoughtFor = Date.now.timeIntervalSince(messages[index].startedAt)
        }
        lastActivity = .now
    }

    /// Reveals text a sentence (or a short phrase, after a pause) at a time.
    private func scheduleFlush(_ index: Int) {
        flush(index)
        guard !pendingText.isEmpty, flushTask == nil else { return }
        flushTask = Task {
            try? await Task.sleep(for: Self.phrasePause)
            guard !Task.isCancelled else { return }
            flushTask = nil
            flush(index, force: true)
        }
    }

    private func flush(_ index: Int, force: Bool = false, final: Bool = false) {
        guard messages.indices.contains(index) else { return }
        let (show, hold) = StreamChunker.split(pendingText, force: force, final: final)
        if !show.isEmpty {
            messages[index].text += show
            pendingText = hold
            flushTask?.cancel()
            flushTask = nil
        }
        if !pendingReasoning.isEmpty { messages[index].reasoning += pendingReasoning; pendingReasoning = "" }
        lastFlush = .now
    }
}
