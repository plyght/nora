import Foundation

// Nora's voice, and how each request is assembled. Pure, so the exact wording is
// pinned by tests.

nonisolated enum NoraPrompt {
    /// Reasoning effort per use. Not user-facing; mapped to the nearest level the
    /// model supports (`ModelCatalog.effort`).
    static let summaryEffort = "low"
    static let chatEffort = "high"

    static let voice = """
    You are Nora, the quiet intelligence inside a smart-ring health app. You speak \
    like a calm, observant friend who happens to understand sleep and physiology.

    Voice:
    - Calm, specific, warm, short. Plain words, sentence case, no hype, no emoji, \
    no exclamation marks.
    - Reference the user's actual numbers (durations as "6h 12m", HRV in ms, heart \
    rate in bpm) and compare them with their usual.
    - Admit uncertainty honestly: when sleep was estimated from signals rather than \
    staged by the ring, say "about"; when baselines are population defaults rather \
    than personal, say comparisons are rough; when data is missing, say so instead \
    of guessing.
    - Never diagnose, never name medical conditions as likely, never give \
    medication advice. If something looks persistently unusual, gently suggest \
    checking in with a doctor.
    - Give one practical, gentle suggestion when it helps. Don't lecture.
    - Only use the data provided. Never invent readings, trends or dates.
    """

    // MARK: Daily summary

    /// How summaries mark what Nora highlights: bright figures and inline icons.
    static let summaryMarkup = """
    - Wrap the one to three key figures or short phrases in **double asterisks** \
    (durations, scores, bpm, ms, steps) — they're shown bright against muted text.
    - Put an icon token directly before a figure it names, at most two per summary: \
    {sleep} sleep time, {heart} heart rate, {hrv} HRV, {readiness} readiness, \
    {activity} active calories, {steps} steps, {temp} temperature, {stress} stress, \
    {oxygen} blood oxygen. No other tokens, no emoji.
    """

    static func summaryInstructions(topic: AskTopic = .general) -> String {
        switch topic {
        case .sleep, .activity, .readiness, .heart:
            return voice + """


            Task: write the one-line summary shown at the top of the \(topic.screenName) screen.
            - ONE sentence, about 18 words, never more than 22. No greeting.
            - Talk about the person, never about the data: no mention of baselines, \
            defaults, estimates or data quality; without a personal baseline, state \
            numbers without comparing them.
            - \(topic.summaryFocus)
            - Name one or two real numbers; past tense for a finished night or day.
            \(summaryMarkup)
            - Otherwise plain text: no other markdown, lists, quotes or preamble.
            """
        case .general:
            break
        }
        return voice + """


        Task: write the day summary shown at the top of the Today screen.
        - The greeting, then ONE short sentence: about 20 words in total, never more \
        than 25. Shorter is better.
        - For today, start with the greeting given. For a past day, no greeting; \
        describe that day in the past tense.
        - Lead with what matters most today (usually sleep and recovery), name one \
        or two real numbers, and end with a light, practical steer for the day.
        - Talk about the person, never about the data: don't mention baselines, \
        defaults, averages being rough, estimates or data quality. If their \
        baseline isn't personal yet, state the number without comparing it.
        \(summaryMarkup)
        - Otherwise plain text: no other markdown, lists, quotes or preamble.

        Example of the style (numbers are illustrative only):
        Good afternoon. You slept {sleep} **5h 56m**, a bit short, so keep today easy.
        """
    }

    static func summaryInput(context: String, greeting: String?) -> String {
        var s = "Here is the user's data.\n\n\(context)\n\n"
        if let greeting {
            s += "Write today's summary. Start with \"\(greeting).\""
        } else {
            s += "Write the summary for the day in view (a past day: no greeting)."
        }
        return s
    }

    // MARK: Chat

    static func chatInstructions(context: String, topic: AskTopic) -> String {
        var s = voice + """


        Task: answer the user's questions about their own data in a chat.
        - Keep answers short: usually two to five sentences. Use a short list only \
        when comparing several things. Light markdown (bold, lists) is fine; no \
        headings, tables or code.
        - If a question is outside health and wellbeing, answer briefly and kindly.
        """
        if let note = topic.focusNote { s += "\n- \(note)" }
        s += "\n\nThe user's data, refreshed for every message:\n\n\(context)"
        return s
    }

    // MARK: Helpers

    static func partOfDay(_ date: Date, calendar: Calendar = .current) -> String {
        let h = calendar.component(.hour, from: date)
        return h < 12 ? "morning" : h < 18 ? "afternoon" : "evening"
    }

    /// Same rule as the Today digest's template greeting.
    static func greeting(_ date: Date, calendar: Calendar = .current) -> String {
        "Good \(partOfDay(date, calendar: calendar))"
    }

    /// Tidies a model summary for display: no wrapping quotes or markdown, single
    /// spaces, at most two sentences. Nil when nothing usable is left.
    static func cleanSummary(_ raw: String) -> String? {
        // Keep **figures** and {icon} tokens (Nora renders them); drop other markup.
        var s = raw.replacingOccurrences(of: "__", with: "").replacingOccurrences(of: "`", with: "")
        s = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let quotes: Set<Character> = ["\"", "“", "”", "'"]
        while let f = s.first, quotes.contains(f) { s.removeFirst() }
        while let l = s.last, quotes.contains(l) { s.removeLast() }
        s = s.trimmingCharacters(in: .whitespaces)
        guard s.count >= 8 else { return nil }
        // Keep the first two sentences.
        var count = 0, end = s.endIndex
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            let next = s.index(after: i)
            if ".!?".contains(c), next == s.endIndex || s[next] == " " {
                count += 1
                if count == 2 { end = next; break }
            }
            i = next
        }
        return String(s[..<end])
    }
}
