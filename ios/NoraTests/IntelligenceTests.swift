import Foundation
import Testing
@testable import Nora

// Nora Intelligence: the pure parts (OAuth/PKCE, ID token, SSE, request bodies,
// model catalog, health context, prompts, markdown blocks). Also run on Linux by
// scripts/linux-check.sh.

struct OAuthTests {
    @Test func `PKCE challenge is base64url SHA-256 without padding`() {
        // sha256("dBjftJeZ…sGmE") = c4e1d960006b821f…1ded3a4f (checked with sha256sum).
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mJ0K75s7DIbvAI1pJB8jZ0pkF7sGmE")
        #expect(pkce.challenge == "xOHZYABrgh-Qw8pNNCyXXjBT1IdIJJqJ9EVpqh3tOk8")
        #expect(PKCE(verifier: "abc").challenge == "ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0")
    }

    @Test func `random tokens are url safe and fresh`() {
        let a = RandomToken.make(), b = RandomToken.make()
        #expect(a.count == 43)
        #expect(a != b)
        #expect(a.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        #expect(PKCE.random().verifier.count >= 43)
    }

    @Test func `base64url round trips without padding`() {
        let data = Data([0xFB, 0xFF, 0x00, 0x10])
        let s = Base64URL.encode(data)
        #expect(!s.contains("=") && !s.contains("+") && !s.contains("/"))
        #expect(Base64URL.decode(s) == data)
    }

    private func attempt(clientID: String? = nil) -> AuthorizationAttempt {
        AuthorizationAttempt(port: 1455, issuedClientID: clientID, hostID: "urn:uuid:1234",
                             state: "st", nonce: "nn", pkce: PKCE(verifier: "v".padding(toLength: 43, withPad: "v", startingAt: 0)))
    }

    private func query(_ url: URL) -> [String: String] {
        var q: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { q[item.name] = item.value }
        return q
    }

    @Test func `first registration asks for the dynamic client and plan scopes`() {
        let url = attempt().authorizeURL()
        #expect(url.absoluteString.hasPrefix("https://auth.openai.com/api/accounts/authorize?"))
        let q = query(url)
        #expect(q["client_id"] == "dynamic_agent_client")
        #expect(q["agent_name_hint"] == "Nora")
        #expect(q["ext_agent_host_id"] == "urn:uuid:1234")
        #expect(q["response_type"] == "code")
        #expect(q["redirect_uri"] == "http://127.0.0.1:1455/auth/callback")
        #expect(q["scope"] == "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
        #expect(q["resource"] == "https://api.openai.com/v1")
        #expect(q["state"] == "st" && q["nonce"] == "nn")
        #expect(q["code_challenge_method"] == "S256")
        #expect(q["code_challenge"] == attempt().pkce.challenge)
        #expect(q["id_token_hint"] == nil)
        // Spaces are %20, not +; the redirect is fully escaped.
        #expect(url.absoluteString.contains("scope=openid%20profile"))
        #expect(url.absoluteString.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback"))
    }

    @Test func `returning sign-in reuses the issued client without the name hint`() {
        let q = query(attempt(clientID: "oaiapp_abc").authorizeURL(idTokenHint: "tok", loginHint: "a@b.c"))
        #expect(q["client_id"] == "oaiapp_abc")
        #expect(q["agent_name_hint"] == nil)
        #expect(q["id_token_hint"] == "tok")
        #expect(q["login_hint"] == "a@b.c")
    }

    @Test func `callback validation`() throws {
        let reg = attempt()
        let ok = try reg.validateCallback("/auth/callback?code=c1&state=st&client_id=oaiapp_new&scope=openid")
        #expect(ok.code == "c1" && ok.clientID == "oaiapp_new")
        #expect(throws: SignInError.stateMismatch) { try reg.validateCallback("/auth/callback?code=c1&state=other") }
        #expect(throws: SignInError.denied) { try reg.validateCallback("/auth/callback?error=access_denied&state=st") }
        #expect(throws: SignInError.registrationIncomplete) { try reg.validateCallback("/auth/callback?code=c1&state=st") }
        #expect(throws: SignInError.registrationIncomplete) {
            try reg.validateCallback("/auth/callback?code=c1&state=st&client_id=dynamic_agent_client")
        }
        #expect(throws: SignInError.invalidCallback) { try reg.validateCallback("/callback?code=c1&state=st") }

        let back = attempt(clientID: "oaiapp_abc")
        #expect(try back.validateCallback("/auth/callback?code=c2&state=st").clientID == "oaiapp_abc")
        #expect(throws: SignInError.clientMismatch) {
            try back.validateCallback("/auth/callback?code=c2&state=st&client_id=oaiapp_zzz")
        }
    }

    @Test func `token requests are form encoded with the resource`() throws {
        let r = TokenRequests.authorizationCode(code: "a b", clientID: "oaiapp_1", verifier: "ver",
                                                redirectURI: "http://127.0.0.1:1455/auth/callback")
        #expect(r.httpMethod == "POST")
        #expect(r.url == OpenAIAuth.tokenURL)
        #expect(r.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let body = try #require(r.httpBody.flatMap { String(data: $0, encoding: .utf8) })
        #expect(body == "grant_type=authorization_code&client_id=oaiapp_1&code=a%20b&code_verifier=ver"
                + "&redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback&resource=https%3A%2F%2Fapi.openai.com%2Fv1")
        let refresh = try #require(TokenRequests.refresh(refreshToken: "rt", clientID: "c").httpBody.flatMap { String(data: $0, encoding: .utf8) })
        #expect(refresh == "grant_type=refresh_token&client_id=c&refresh_token=rt&resource=https%3A%2F%2Fapi.openai.com%2Fv1")
        #expect(!refresh.contains("scope"))
    }

    @Test func `token response scopes and rotation`() throws {
        let json = #"{"access_token":"at2","refresh_token":"rt2","id_token":"x.y.z","token_type":"Bearer","expires_in":3600,"scope":"openid email chatgpt.tokens.use.direct"}"#
        let token = try JSONDecoder().decode(TokenResponse.self, from: Data(json.utf8))
        #expect(token.grantsPlanUsage)
        let noPlan = try JSONDecoder().decode(TokenResponse.self, from: Data(#"{"access_token":"a","scope":"openid email"}"#.utf8))
        #expect(!noPlan.grantsPlanUsage)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = ChatGPTCredentials(clientID: "c", subject: "s", email: nil, idToken: "i", accessToken: "at1",
                                     refreshToken: "rt1", scopes: ["openid"], expiresAt: now, savedAt: now)
        #expect(old.needsRefresh(at: now.addingTimeInterval(-100)))
        #expect(!old.needsRefresh(at: now.addingTimeInterval(-600)))
        let new = old.refreshed(with: token, now: now)
        #expect(new.accessToken == "at2" && new.refreshToken == "rt2")
        #expect(new.grantsPlanUsage)
        #expect(new.expiresAt == now.addingTimeInterval(3600))
    }

    @Test func `terminal refresh errors`() throws {
        let e = try JSONDecoder().decode(OAuthErrorBody.self, from: Data(#"{"error":"refresh_token_reused"}"#.utf8))
        #expect(e.isTerminalRefreshError)
        let t = try JSONDecoder().decode(OAuthErrorBody.self, from: Data(#"{"error":"temporarily_unavailable"}"#.utf8))
        #expect(!t.isTerminalRefreshError)
    }

    @Test func `loopback request parsing`() {
        let req = Data("GET /auth/callback?code=x&state=y HTTP/1.1\r\nHost: 127.0.0.1:1455\r\n\r\n".utf8)
        #expect(LoopbackHTTP.requestTarget(req) == "/auth/callback?code=x&state=y")
        #expect(LoopbackHTTP.requestTarget(Data("GET /auth/callback HTTP/1.1\r\nHost".utf8)) == nil) // incomplete head
        #expect(LoopbackHTTP.requestTarget(Data("POST /auth/callback HTTP/1.1\r\n\r\n".utf8)) == nil)
        #expect(LoopbackHTTP.isCallback("/auth/callback?code=x"))
        #expect(!LoopbackHTTP.isCallback("/favicon.ico"))
        let reply = String(decoding: LoopbackHTTP.response(body: "hi"), as: UTF8.self)
        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n") && reply.contains("Content-Length: 2\r\n") && reply.hasSuffix("\r\n\r\nhi"))
    }
}

struct IDTokenTests {
    private func token(_ claims: String, header: String = #"{"alg":"RS256","kid":"k1"}"#) -> String {
        [header, claims].map { Base64URL.encode(Data($0.utf8)) }.joined(separator: ".") + "." + Base64URL.encode(Data([1, 2, 3]))
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func `parses header and claims`() throws {
        let jwt = try JWT(token(#"{"iss":"https://auth.openai.com","sub":"user-1","aud":"oaiapp_1","exp":1800000600,"nonce":"n1","email":"a@b.c"}"#))
        #expect(jwt.header.alg == "RS256" && jwt.header.kid == "k1")
        #expect(jwt.claims.aud == ["oaiapp_1"])
        #expect(jwt.claims.email == "a@b.c")
        #expect(jwt.signature == Data([1, 2, 3]))
        try jwt.validateClaims(issuer: "https://auth.openai.com", audience: "oaiapp_1", nonce: "n1", now: now)
    }

    @Test func `rejects bad claims`() throws {
        let good = #""sub":"u","aud":["x","oaiapp_1"],"exp":1800000600,"nonce":"n1""#
        let iss = "\"iss\":\"https://auth.openai.com\""
        #expect(throws: IDTokenError.issuer) {
            try JWT(token("{\"iss\":\"https://evil\",\(good)}")).validateClaims(issuer: OpenAIAuth.issuer, audience: "oaiapp_1", nonce: "n1", now: now)
        }
        #expect(throws: IDTokenError.audience) {
            try JWT(token("{\(iss),\(good)}")).validateClaims(issuer: OpenAIAuth.issuer, audience: "oaiapp_2", nonce: "n1", now: now)
        }
        #expect(throws: IDTokenError.nonce) {
            try JWT(token("{\(iss),\(good)}")).validateClaims(issuer: OpenAIAuth.issuer, audience: "oaiapp_1", nonce: "n2", now: now)
        }
        #expect(throws: IDTokenError.expired) {
            try JWT(token("{\(iss),\(good)}")).validateClaims(issuer: OpenAIAuth.issuer, audience: "oaiapp_1", nonce: "n1",
                                                           now: now.addingTimeInterval(3600))
        }
        #expect(throws: IDTokenError.malformed) { try JWT("not-a-jwt") }
    }

    @Test func `RSA public key DER matches openssl`() throws {
        // `openssl rsa -RSAPublicKey_out -outform DER` for a 1024-bit key.
        let expected = try #require(Data(base64Encoded: "MIGJAoGBANc4+rY1l2rCfEi7PhDwzVPGeD9CdbKcIaNd6RU1GsWcTOIA1GJPD9TLlf7ju8dK0T4W7k16MkNcWF/O6ck14pfnj9UiDdAgzi3vl2wVY1CIEkiqXgYIB1NNEWCBA6ymXM8xMU9X39MaIzlEspaT66gFKT0F/+x6ac5w6GouG+LpAgMBAAE="))
        let hex = "D738FAB635976AC27C48BB3E10F0CD53C6783F4275B29C21A35DE915351AC59C4CE200D4624F0FD4CB95FEE3BBC74AD13E16EE4D7A32435C585FCEE9C935E297E78FD5220DD020CE2DEF976C156350881248AA5E060807534D11608103ACA65CCF31314F57DFD31A233944B29693EBA805293D05FFEC7A69CE70E86A2E1BE2E9"
        var modulus = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            modulus.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        #expect(RSAPublicKeyDER.pkcs1(modulus: modulus, exponent: Data([0x01, 0x00, 0x01])) == expected)
    }
}

struct SSETests {
    private func lines(_ s: String) -> [String] {
        var buffer = SSELineBuffer()
        var out = s.utf8.compactMap { buffer.append($0) }
        if let last = buffer.finish() { out.append(last) }
        return out
    }

    @Test func `line buffer keeps blank lines across line endings`() {
        #expect(lines("a\n\nb\r\n\r\nc\rd") == ["a", "", "b", "", "c", "d"])
    }

    @Test func `parser dispatches on blank lines and joins data`() {
        var p = SSEParser()
        var out: [SSEMessage] = []
        for line in [": keepalive", "event: x", "data: one", "data:two", "", "data: {\"a\":1}", ""] {
            if let m = p.feed(line) { out.append(m) }
        }
        #expect(out == [SSEMessage(event: "x", data: "one\ntwo"), SSEMessage(event: nil, data: "{\"a\":1}")])
        #expect(p.finish() == nil)
    }

    private func event(_ json: String) -> ResponsesEvent? { ResponsesEvent(SSEMessage(event: nil, data: json)) }

    @Test func `decodes responses events`() {
        #expect(event(#"{"type":"response.output_text.delta","delta":"Hi"}"#) == .textDelta("Hi"))
        #expect(event(#"{"type":"response.reasoning_summary_text.delta","delta":"Hm"}"#) == .reasoningDelta("Hm"))
        #expect(event(#"{"type":"response.reasoning_summary_part.added"}"#) == .reasoningPartAdded)
        #expect(event(#"{"type":"response.completed","response":{"usage":{}}}"#) == .completed)
        #expect(event(#"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#)
                == .incomplete(reason: "max_output_tokens"))
        #expect(event(#"{"type":"response.created"}"#) == .other("response.created"))
        #expect(event("[DONE]") == nil)
        #expect(event("not json") == nil)
        #expect(event(#"{"type":"response.completed"}"#)?.isTerminal == true)
    }

    @Test func `plan errors become friendly`() throws {
        let failed = try #require(event(#"{"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"limit"}}}"#))
        guard case .failed(let e) = failed else { Issue.record("not failed"); return }
        #expect(e.kind == .usageLimit)
        #expect(e.friendlyMessage.contains("usage limit"))
        #expect(!e.friendlyMessage.contains("subscription_sharing"))

        guard case .failed(let e2)? = event(#"{"type":"error","code":"subscription_sharing_unsupported_capability","param":"service_tier"}"#)
        else { Issue.record("not error"); return }
        #expect(e2.kind == .unsupported && e2.param == "service_tier")

        let admission = ResponsesError.http(status: 503, body: Data(#"{"detail":"Direct routing unavailable"}"#.utf8))
        #expect(admission.kind == .temporarilyUnavailable && admission.message == "Direct routing unavailable")
        #expect(ResponsesError.http(status: 401, body: Data()).kind == .reauthenticate)
        #expect(ResponsesError.http(status: 403, body: Data(#"{"error":{"code":"subscription_sharing_user_not_eligible"}}"#.utf8)).kind == .notEligible)
        #expect(ResponsesError.offline().kind == .offline)
    }
}

struct RequestBodyTests {
    private let body = ResponsesRequestBody(
        model: "gpt-x", instructions: "Be Nora.",
        turns: [ChatTurn(role: .user, text: "Hi"), ChatTurn(role: .assistant, text: "Hello"), ChatTurn(role: .user, text: "Sleep?")],
        effort: "high", serviceTier: "priority", verbosity: "low")

    @Test func `follows the plan route's rules`() throws {
        let obj = try #require(try JSONSerialization.jsonObject(with: body.jsonData()) as? [String: Any])
        #expect(obj["store"] as? Bool == false)
        #expect(obj["stream"] as? Bool == true)
        #expect(obj["instructions"] as? String == "Be Nora.")
        #expect(obj["service_tier"] as? String == "priority")
        for rejected in ["temperature", "max_output_tokens", "metadata", "user", "previous_response_id", "top_p", "truncation"] {
            #expect(obj[rejected] == nil)
        }
        let reasoning = try #require(obj["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "high" && reasoning["summary"] as? String == "auto")
        let input = try #require(obj["input"] as? [[String: Any]])
        #expect(input.map { $0["role"] as? String } == ["user", "assistant", "user"])
        #expect(!input.contains { $0["role"] as? String == "system" })
        let first = try #require((input[0]["content"] as? [[String: Any]])?.first)
        #expect(first["type"] as? String == "input_text" && first["text"] as? String == "Hi")
        let reply = try #require((input[1]["content"] as? [[String: Any]])?.first)
        #expect(reply["type"] as? String == "output_text")
        let request = body.urlRequest(accessToken: "tok")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer tok")
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
    }

    @Test func `drops exactly what the server rejected`() {
        #expect(body.removing(param: "service_tier")?.serviceTier == nil)
        #expect(body.removing(param: "service_tier")?.effort == "high")
        #expect(body.removing(param: "reasoning.effort")?.effort == nil)
        #expect(body.removing(param: "reasoning.summary")?.reasoningSummary == false)
        #expect(body.removing(param: "text.verbosity")?.verbosity == nil)
        #expect(body.removing(param: "model") == nil)
        #expect(body.removing(param: nil) == nil)
    }
}

struct ModelCatalogTests {
    private let json = """
    {"models":[
      {"slug":"gpt-6.2-sol","display_name":"GPT-6.2 Sol","visibility":"list",
       "supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"}],
       "default_reasoning_level":"low","service_tiers":[{"id":"priority","name":"Fast"}],"additional_speed_tiers":["fast"]},
      {"slug":"internal-thing","display_name":"Hidden","visibility":"hide"},
      {"slug":"gpt-6.2-astra","display_name":"GPT-6.2 Astra","visibility":"list","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"}]},
      {"slug":"gpt-6-sol","display_name":"GPT-6 Sol","visibility":"list"},
      {"slug":"gpt-6-luna","display_name":"","visibility":"list","service_tiers":[{"id":"priority"},{"id":"flex"},{"id":"ultra_priority","name":"Ultra fast"}]},
      {"slug":"gpt-5.6-luna","display_name":"GPT-5.6 Luna","visibility":"list"}
    ]}
    """

    @Test func `keeps listed models in server order, newest few`() throws {
        let all = try ModelCatalog.parse(Data(json.utf8))
        #expect(all.count == 6)
        let recent = ModelCatalog.recent(all)
        #expect(recent.map(\.slug) == ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6-sol", "gpt-6-luna"])
        #expect(recent[3].displayName == "gpt-6-luna") // empty display name falls back to the slug
        #expect(recent[0].efforts == ["low", "medium", "high", "xhigh"])
        #expect(ModelCatalog.recent(all, limit: 2).count == 2)
    }

    @Test func `falls back to the standard list shape`() throws {
        let all = try ModelCatalog.parse(Data(#"{"object":"list","data":[{"id":"gpt-a"},{"id":"gpt-b"}]}"#.utf8))
        #expect(ModelCatalog.recent(all).map(\.slug) == ["gpt-a", "gpt-b"])
        #expect(throws: (any Error).self) { try ModelCatalog.parse(Data("{}".utf8)) }
    }

    @Test func `effort goes to the nearest supported level`() {
        #expect(ModelCatalog.effort("high", supported: ["low", "medium", "high", "xhigh"]) == "high")
        #expect(ModelCatalog.effort("high", supported: ["low", "medium"]) == "medium")
        #expect(ModelCatalog.effort("medium", supported: ["low", "high"]) == "low")
        #expect(ModelCatalog.effort("medium", supported: ["xhigh", "max"]) == "xhigh")
        #expect(ModelCatalog.effort("high", supported: []) == "high")
    }

    @Test func `speeds follow the model's tiers`() throws {
        let all = try ModelCatalog.parse(Data(json.utf8))
        let sol = all[0], astra = all[2], luna = all[4]
        #expect(SpeedTiers.options(for: sol, rejected: []).map(\.0) == [.standard, .fast])
        #expect(SpeedTiers.tier(for: .fast, model: sol, rejected: []) == "priority")
        #expect(SpeedTiers.tier(for: .ultraFast, model: sol, rejected: []) == nil)
        #expect(!SpeedTiers.needsProbe(.fast, model: sol))
        // Unlisted tiers: Fast is offered as a candidate to probe.
        #expect(SpeedTiers.options(for: astra, rejected: []).map(\.0) == [.standard, .fast])
        #expect(SpeedTiers.needsProbe(.fast, model: astra))
        // Rejected by the server: hidden.
        let rejected: Set = [SpeedTiers.key(astra.slug, "priority")]
        #expect(SpeedTiers.options(for: astra, rejected: rejected).map(\.0) == [.standard])
        #expect(SpeedTiers.tier(for: .fast, model: astra, rejected: rejected) == nil)
        // A listed faster tier becomes Ultra fast; flex never does.
        #expect(SpeedTiers.options(for: luna, rejected: []).map(\.1) == [nil, "priority", "ultra_priority"])
        #expect(SpeedTiers.tier(for: .standard, model: luna, rejected: []) == nil)
    }
}

struct HealthContextTests {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    @Test func `context is compact, specific and private`() {
        let snap = DemoData.snapshot(now: now)
        let live = LiveReading(bpm: 71.6, at: now.addingTimeInterval(-120), isLive: true)
        let text = HealthContext.build(snapshot: snap, live: live, now: now, calendar: calendar)
        #expect(text.contains("Baselines (personal"))
        #expect(text.contains("Heart rate right now: 72 bpm (live, 2 min ago)"))
        #expect(text.contains("Ring: battery 72%"))
        #expect(text.contains("Last 14 days"))
        #expect(text.contains("Readiness \(snap.today!.readiness.value!)"))
        #expect(!text.contains("DEMO-0001"))
        #expect(!text.contains("2.1.3"))
        #expect(!text.contains("Nora Demo Ring"))
        #expect(text.count < 6_000)
    }

    @Test func `says when baselines are population defaults and sleep is estimated`() throws {
        var snap = DemoData.snapshot(days: 3, now: now)
        snap.baselines = .population
        let day = try #require(snap.today)
        let night = try #require(day.night)
        let estimated = SleepNight(id: night.id, start: night.start, end: night.end, segments: night.segments,
                                   heartRate: [], hrv: [], restingHR: 55, averageHRV: 40, temperatureDelta: nil,
                                   respiratoryRate: nil, spo2: nil, coreScore: nil, stagingSource: "signals")
        snap.days[snap.days.count - 1] = DayRecord(id: day.id, date: day.date, night: estimated, activity: day.activity,
                                                   heartRate: [], stress: [])
        let text = HealthContext.build(snapshot: snap, now: now, calendar: calendar)
        #expect(!HealthContext.isPersonalBaseline(snap))
        #expect(text.contains("population defaults"))
        #expect(text.contains("Sleep: about "))
        #expect(text.contains("estimated from heart rate and motion"))
    }

    @Test func `fingerprint is stable and tracks new data`() throws {
        let snap = DemoData.snapshot(now: now)
        let day = try #require(snap.today)
        #expect(HealthContext.fingerprint(day) == HealthContext.fingerprint(day))
        var changed = day
        changed.readiness = Score(value: (day.readiness.value ?? 0) + 7, contributors: [])
        #expect(HealthContext.fingerprint(changed) != HealthContext.fingerprint(day))
    }

    @Test func `topics seed suggestions`() {
        for topic in AskTopic.allCases { #expect(!topic.suggestions.isEmpty) }
        #expect(AskTopic.sleep.buttonTitle == "Ask about sleep")
        #expect(AskTopic.general.focusNote == nil)
    }
}

struct PromptTests {
    @Test func `summary prompt holds the voice and the shape`() {
        let s = NoraPrompt.summaryInstructions()
        #expect(s.contains("ONE short sentence"))
        #expect(s.contains("Never diagnose"))
        #expect(s.contains("Good afternoon. You slept {sleep} **5h 56m**"))
        #expect(NoraPrompt.summaryInstructions(topic: .sleep).contains("{hrv} HRV"))
        let input = NoraPrompt.summaryInput(context: "CTX", greeting: "Good morning")
        #expect(input.contains("CTX") && input.contains("Start with \"Good morning.\""))
        #expect(NoraPrompt.summaryInput(context: "CTX", greeting: nil).contains("no greeting"))
        #expect(NoraPrompt.summaryEffort == "low" && NoraPrompt.chatEffort == "high")
    }

    @Test func `chat prompt carries context and topic`() {
        let s = NoraPrompt.chatInstructions(context: "DATA", topic: .sleep)
        #expect(s.hasSuffix("DATA"))
        #expect(s.contains("Sleep screen"))
    }

    @Test func `greeting follows the clock`() {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        let day = Date(timeIntervalSince1970: 1_790_035_200) // 00:00 UTC
        #expect(NoraPrompt.greeting(day.addingTimeInterval(9 * 3600), calendar: c) == "Good morning")
        #expect(NoraPrompt.greeting(day.addingTimeInterval(14 * 3600), calendar: c) == "Good afternoon")
        #expect(NoraPrompt.greeting(day.addingTimeInterval(20 * 3600), calendar: c) == "Good evening")
    }

    @Test func `summaries are tidied to two sentences`() {
        #expect(NoraPrompt.cleanSummary("  \"Good morning. You slept {sleep} **7h 2m**.\"  ") == "Good morning. You slept {sleep} **7h 2m**.")
        #expect(NoraPrompt.cleanSummary("One. Two at 6.4 km! Three.") == "One. Two at 6.4 km!")
        #expect(NoraPrompt.cleanSummary("ok") == nil)
        #expect(NoraPrompt.cleanSummary("Good evening.\n\nRest   well tonight.") == "Good evening. Rest well tonight.")
    }

    @Test func `summary markup splits figures and icons`() {
        let s = SummaryMarkup.segments("You slept {sleep} **6h 12m**, {nope} ok.")
        #expect(s == [.plain("You slept "), .icon("sleep"), .plain("\u{00A0}"), .strong("6h\u{00A0}12m"), .plain(", {nope} ok.")])
        #expect(SummaryMarkup.plain("You slept {sleep} **6h 12m**.") == "You slept 6h 12m.")
    }

    @Test func `streams reveal sentences, then phrases on a pause`() {
        #expect(StreamChunker.split("Last night you got 1h 42m. Deep sl") == ("Last night you got 1h 42m. ", "Deep sl"))
        #expect(StreamChunker.split("Your pace was 6.4 km") == ("", "Your pace was 6.4 km"))
        #expect(StreamChunker.split("Your resting heart rate settled", force: true) == ("Your resting heart rate ", "settled"))
        #expect(StreamChunker.split("Two words", force: true) == ("", "Two words"))
        #expect(StreamChunker.split("- one\n- tw") == ("- one\n", "- tw"))
        #expect(StreamChunker.split("tail", final: true) == ("tail", ""))
    }

    @Test func `no lone last word`() {
        #expect(Typesetting.avoidingOrphan("keep today easy.") == "keep today\u{00A0}easy.")
        #expect(Typesetting.avoidingOrphan("Hello.") == "Hello.")
    }
}

struct MarkdownBlockTests {
    @Test func `splits paragraphs, lists, headings and code`() {
        let md = """
        # Sleep
        You slept **7h**.
        Nice.

        - Deep 1h
          - nested
        * REM 2h
        1. First
        2) Second
        ```
        code
        ```
        ---
        Done
        """
        #expect(MarkdownBlocks.parse(md) == [
            .heading("Sleep"),
            .paragraph("You slept **7h**.\nNice."),
            .bullet("Deep 1h", level: 0), .bullet("nested", level: 1), .bullet("REM 2h", level: 0),
            .numbered("First", marker: "1.", level: 0), .numbered("Second", marker: "2)", level: 0),
            .code("code"),
            .paragraph("Done"),
        ])
    }

    @Test func `an open fence mid-stream stays simple`() {
        #expect(MarkdownBlocks.parse("Hi\n```\nlet x") == [.paragraph("Hi"), .code("let x")])
        #expect(MarkdownBlocks.parse("") == [])
    }
}
