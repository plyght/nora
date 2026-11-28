import Foundation

// The wire format for POST https://api.openai.com/v1/responses on the ChatGPT plan
// route: request bodies, server-sent events and errors. Pure Foundation; the
// network half is ResponsesClient.swift.

// MARK: - SSE

/// Splits a byte stream into lines, keeping empty lines (they end an SSE event).
/// Handles \n, \r\n and a bare \r.
nonisolated struct SSELineBuffer: Sendable {
    private var bytes: [UInt8] = []
    private var lastWasCR = false

    mutating func append(_ byte: UInt8) -> String? {
        if byte == 0x0A {
            if lastWasCR { lastWasCR = false; return nil }
            return flush()
        }
        if byte == 0x0D { lastWasCR = true; return flush() }
        lastWasCR = false
        bytes.append(byte)
        return nil
    }

    /// Whatever is left when the stream ends without a final newline.
    mutating func finish() -> String? { bytes.isEmpty ? nil : flush() }

    private mutating func flush() -> String {
        defer { bytes.removeAll(keepingCapacity: true) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

nonisolated struct SSEMessage: Equatable, Sendable {
    var event: String?
    var data: String
}

/// The text/event-stream grammar: `event:` / `data:` fields, `:` comments, and a
/// blank line to dispatch.
nonisolated struct SSEParser: Sendable {
    private var event: String?
    private var data: [String] = []

    mutating func feed(_ line: String) -> SSEMessage? {
        if line.isEmpty { return dispatch() }
        if line.hasPrefix(":") { return nil }
        let field: Substring, value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            var v = line[line.index(after: colon)...]
            if v.first == " " { v = v.dropFirst() }
            value = v
        } else {
            field = Substring(line); value = ""
        }
        switch field {
        case "event": event = String(value)
        case "data": data.append(String(value))
        default: break // id, retry
        }
        return nil
    }

    mutating func finish() -> SSEMessage? { dispatch() }

    private mutating func dispatch() -> SSEMessage? {
        defer { event = nil; data = [] }
        guard !data.isEmpty else { return nil }
        return SSEMessage(event: event, data: data.joined(separator: "\n"))
    }
}

// MARK: - Events

nonisolated enum ResponsesEvent: Equatable, Sendable {
    case textDelta(String)
    case reasoningDelta(String)
    /// A new reasoning-summary part began (separate it from the previous one).
    case reasoningPartAdded
    case completed
    case incomplete(reason: String?)
    case failed(ResponsesError)
    case other(String)

    var isTerminal: Bool {
        switch self {
        case .completed, .incomplete, .failed: true
        default: false
        }
    }

    init?(_ message: SSEMessage) {
        let trimmed = message.data.trimmingCharacters(in: .whitespaces)
        if trimmed == "[DONE]" { return nil }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else { return nil }
        let type = obj["type"] as? String ?? message.event ?? ""
        switch type {
        case "response.output_text.delta":
            self = .textDelta(obj["delta"] as? String ?? "")
        case "response.reasoning_summary_text.delta":
            self = .reasoningDelta(obj["delta"] as? String ?? "")
        case "response.reasoning_summary_part.added":
            self = .reasoningPartAdded
        case "response.completed", "response.done":
            self = .completed
        case "response.incomplete":
            let details = (obj["response"] as? [String: Any])?["incomplete_details"] as? [String: Any]
            self = .incomplete(reason: details?["reason"] as? String)
        case "response.failed":
            let error = (obj["response"] as? [String: Any])?["error"] as? [String: Any]
            self = .failed(ResponsesError(error ?? [:], status: nil))
        case "error":
            self = .failed(ResponsesError(obj["error"] as? [String: Any] ?? obj, status: nil))
        default:
            self = .other(type)
        }
    }
}

// MARK: - Errors

nonisolated struct ResponsesError: Error, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case usageLimit, temporarilyUnavailable, notEligible, reauthenticate, unsupported, rateLimited, offline, other
    }

    var code: String?
    var message: String?
    var param: String?
    var status: Int?

    init(code: String? = nil, message: String? = nil, param: String? = nil, status: Int? = nil) {
        self.code = code; self.message = message; self.param = param; self.status = status
    }

    init(_ object: [String: Any], status: Int?) {
        self.init(code: object["code"] as? String, message: object["message"] as? String,
                  param: object["param"] as? String, status: status)
    }

    /// From a non-200 response before the stream opened. The body may be a standard
    /// `{"error":{…}}`, a direct-admission `{"detail":"…"}`, or anything.
    static func http(status: Int, body: Data) -> ResponsesError {
        let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        if let error = obj?["error"] as? [String: Any] { return ResponsesError(error, status: status) }
        let detail = obj?["detail"] as? String ?? String(data: body.prefix(300), encoding: .utf8)
        return ResponsesError(message: detail, status: status)
    }

    var kind: Kind {
        switch code {
        case "subscription_sharing_usage_limit_exceeded": return .usageLimit
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable": return .temporarilyUnavailable
        case "subscription_sharing_user_not_eligible", "subscription_sharing_route_not_supported",
             "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context": return .notEligible
        case "subscription_sharing_invalid_user", "invalid_api_key", "token_expired": return .reauthenticate
        case "subscription_sharing_unsupported_capability", "unsupported_parameter", "unsupported_value": return .unsupported
        case "rate_limit_exceeded": return .rateLimited
        case ResponsesError.offlineCode: return .offline
        default: break
        }
        switch status ?? 0 {
        case 401: return .reauthenticate
        case 429: return .rateLimited
        case 500...599: return .temporarilyUnavailable
        case 400 where param != nil: return .unsupported
        default: return .other
        }
    }

    /// What the user reads. Calm, specific, no codes.
    var friendlyMessage: String {
        switch kind {
        case .usageLimit: "You've reached your ChatGPT usage limit for now. You can check it in ChatGPT settings under Usage."
        case .temporarilyUnavailable: "ChatGPT is busy right now. Try again in a little while."
        case .notEligible: "Your ChatGPT plan can't be used by Nora. Plan usage needs ChatGPT Plus or Pro."
        case .reauthenticate: "Sign in with ChatGPT again to keep using Nora Intelligence."
        case .rateLimited: "That was a lot at once. Give it a moment and try again."
        case .unsupported: "That option isn't available for this model."
        case .offline: "You're offline. Nora will pick this up when you're back."
        case .other: "Something went wrong talking to ChatGPT. Try again."
        }
    }

    /// Not from the server: the request never got there.
    static let offlineCode = "nora_offline"
    static func offline(_ detail: String? = nil) -> ResponsesError { ResponsesError(code: offlineCode, message: detail) }

    static let usageSettingsURL = URL(string: "https://chatgpt.com/settings/usage")!
}

// MARK: - Typesetting

/// A summary sentence as Nora draws it: muted text, **bright figures**, and
/// {icon} tokens for metrics. Unknown tokens are dropped; stray markers stay text.
nonisolated enum SummaryMarkup {
    enum Segment: Equatable, Sendable {
        case plain(String)
        case strong(String)
        case icon(String)
    }

    static let icons: Set<String> = ["sleep", "heart", "hrv", "readiness", "activity", "steps", "temp", "stress", "oxygen"]

    static func segments(_ text: String) -> [Segment] {
        let text = keepingFiguresTogether(text)
        var out: [Segment] = []
        var buffer = ""
        var strong = false
        var i = text.startIndex
        func flush() {
            guard !buffer.isEmpty else { return }
            out.append(strong ? .strong(buffer) : .plain(buffer))
            buffer = ""
        }
        while i < text.endIndex {
            if text[i...].hasPrefix("**") {
                flush()
                strong.toggle()
                i = text.index(i, offsetBy: 2)
                continue
            }
            if text[i] == "{", let close = text[i...].firstIndex(of: "}") {
                let name = String(text[text.index(after: i)..<close]).lowercased()
                if icons.contains(name) {
                    flush()
                    out.append(.icon(name))
                    i = text.index(after: close)
                    continue
                }
            }
            buffer.append(text[i])
            i = text.index(after: i)
        }
        flush()
        return out
    }

    /// Figures never break across lines: spaces inside **…** become no-break
    /// spaces, and an icon stays on the line of the figure after it.
    static func keepingFiguresTogether(_ text: String) -> String {
        var out = ""
        var strong = false
        var i = text.startIndex
        while i < text.endIndex {
            if text[i...].hasPrefix("**") {
                strong.toggle()
                out += "**"
                i = text.index(i, offsetBy: 2)
                continue
            }
            let c = text[i]
            if c == " ", strong || (out.hasSuffix("}") && text[text.index(after: i)...].hasPrefix("**")) {
                out.append("\u{00A0}")
            } else {
                out.append(c)
            }
            i = text.index(after: i)
        }
        return out
    }

    /// Roughly how many glyphs `markdown` draws: characters minus whitespace and
    /// inline markers (the text renderer counts drawn glyphs).
    static func visibleCount(_ markdown: String) -> Int {
        markdown.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .filter { !$0.isWhitespace }.count
    }

    /// The text with markup removed (for accessibility and plain contexts).
    static func plain(_ text: String) -> String {
        segments(text).map { seg -> String in
            switch seg {
            case .plain(let s), .strong(let s): s
            case .icon: ""
            }
        }.joined()
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
    }
}

/// Decides how much streamed text to reveal at once: whole sentences (or a line)
/// as soon as they close, otherwise a phrase of a few words when the stream
/// pauses, so replies arrive in readable pieces rather than word by word.
nonisolated enum StreamChunker {
    /// Splits `pending` into what to show now and what to hold back.
    /// `force`: the stream has paused long enough; show whole words if there are
    /// at least `minWords`. `final`: show everything.
    static func split(_ pending: String, force: Bool = false, final: Bool = false,
                      minWords: Int = 4) -> (show: String, hold: String) {
        if final { return (pending, "") }
        if let end = lastSentenceEnd(in: pending) {
            return (String(pending[..<end]), String(pending[end...]))
        }
        if force, let space = pending.lastIndex(where: \.isWhitespace),
           pending[..<space].split(whereSeparator: \.isWhitespace).count >= minWords {
            let cut = pending.index(after: space)
            return (String(pending[..<cut]), String(pending[cut...]))
        }
        return ("", pending)
    }

    /// The index just past the last sentence end (". ", "! ", "? ", ": " or a
    /// newline), including the whitespace after it.
    static func lastSentenceEnd(in s: String) -> String.Index? {
        var found: String.Index?
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            let next = s.index(after: i)
            if c == "\n" {
                found = next
            } else if ".!?:".contains(c), next < s.endIndex, s[next] == " " || s[next] == "\n" {
                found = s.index(after: next)
            }
            i = next
        }
        return found
    }
}

nonisolated enum Typesetting {
    /// Joins the last two words with a no-break space so a short sentence never
    /// ends on a lone word (SwiftUI has no `text-wrap: pretty`).
    static func avoidingOrphan(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard let space = trimmed.lastIndex(of: " "),
              trimmed[trimmed.index(after: space)...].count <= 12,
              trimmed[..<space].contains(" ") else { return trimmed }
        return trimmed.replacingCharacters(in: space...space, with: "\u{00A0}")
    }
}

// MARK: - Request

nonisolated struct ChatTurn: Codable, Hashable, Sendable {
    enum Role: String, Codable, Sendable { case user, assistant }
    var role: Role
    var text: String
}

/// A /v1/responses body within the plan route's rules: `store:false`,
/// `stream:true`, the full history in `input`, the system prompt in `instructions`
/// (no system-role items), none of the rejected fields (temperature,
/// max_output_tokens, metadata, user, …).
nonisolated struct ResponsesRequestBody: Sendable, Equatable {
    var model: String
    var instructions: String
    var turns: [ChatTurn]
    /// A reasoning effort the model supports, or nil to leave it to the server.
    var effort: String?
    var reasoningSummary = true
    /// `service_tier` override for a speed tier; nil is standard.
    var serviceTier: String?
    var verbosity: String?

    func jsonObject() -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "input": turns.map { turn -> [String: Any] in
                [
                    "type": "message",
                    "role": turn.role.rawValue,
                    "content": [["type": turn.role == .user ? "input_text" : "output_text", "text": turn.text]],
                ]
            },
            "store": false,
            "stream": true,
        ]
        var reasoning: [String: Any] = [:]
        if let effort { reasoning["effort"] = effort }
        if reasoningSummary { reasoning["summary"] = "auto" }
        if !reasoning.isEmpty { body["reasoning"] = reasoning }
        if let serviceTier { body["service_tier"] = serviceTier }
        if let verbosity { body["text"] = ["verbosity": verbosity] }
        return body
    }

    func jsonData() -> Data {
        (try? JSONSerialization.data(withJSONObject: jsonObject(), options: [.sortedKeys])) ?? Data()
    }

    /// The body with whatever `error.param` names removed, for one retry after
    /// `subscription_sharing_unsupported_capability` (never resend the same body).
    /// Nil when nothing removable matches.
    func removing(param: String?) -> ResponsesRequestBody? {
        let p = (param ?? "").lowercased()
        var copy = self
        if p.contains("service_tier"), serviceTier != nil { copy.serviceTier = nil; return copy }
        if p.contains("summary"), reasoningSummary { copy.reasoningSummary = false; return copy }
        if p.contains("reasoning") || p.contains("effort") {
            if effort != nil { copy.effort = nil; return copy }
            if reasoningSummary { copy.reasoningSummary = false; return copy }
        }
        if p.contains("text") || p.contains("verbosity"), verbosity != nil { copy.verbosity = nil; return copy }
        return nil
    }

    func urlRequest(accessToken: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = jsonData()
        request.timeoutInterval = 120
        return request
    }
}
