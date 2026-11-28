import CryptoKit
import Foundation

// The pure half of "Sign in with ChatGPT – ChatGPT plan usage" (OpenAI's official
// flow for open-source, locally hosted apps): constants, PKCE, the authorize URL,
// callback validation, token requests and responses. No UI, no Keychain, no
// network, so it runs (and is tested) anywhere Foundation does.
//
// Docs: https://developers.openai.com/siwc/token-sharing-open-source/sign-in

nonisolated enum OpenAIAuth {
    static let issuer = "https://auth.openai.com"
    static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let revokeURL = URL(string: "https://auth.openai.com/api/accounts/oauth/revoke")!
    static let jwksURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
    static let resource = "https://api.openai.com/v1"
    /// Identity scopes plus the ChatGPT plan usage scopes.
    static let scopes = ["openid", "profile", "email", "offline_access", "resource.invoke", "chatgpt.tokens.use.direct"]
    /// Without this granted scope the sign-in is valid but can't use the plan.
    static let planScope = "chatgpt.tokens.use.direct"
    /// First-time registration entry point. Never saved as the client id.
    static let registrationClientID = "dynamic_agent_client"
    static let agentName = "Nora"
    static let defaultPort: UInt16 = 1455
    static let callbackPath = "/auth/callback"

    /// Only the port may vary; scheme, host (not `localhost`) and path are fixed.
    static func redirectURI(port: UInt16) -> String { "http://127.0.0.1:\(port)\(callbackPath)" }
}

// MARK: - Encoding

nonisolated enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ string: String) -> Data? {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
}

nonisolated enum RandomToken {
    /// `bytes` of cryptographically secure randomness, base64url (32 bytes → 43 chars).
    static func make(bytes: Int = 32) -> String {
        var rng = SystemRandomNumberGenerator()
        return Base64URL.encode(Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max, using: &rng) }))
    }
}

/// RFC 7636 proof key, S256.
nonisolated struct PKCE: Hashable, Sendable {
    let verifier: String
    let challenge: String

    init(verifier: String) {
        self.verifier = verifier
        challenge = Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func random() -> PKCE { PKCE(verifier: RandomToken.make(bytes: 32)) }
}

/// application/x-www-form-urlencoded, strict (only RFC 3986 unreserved characters pass).
nonisolated enum FormEncoding {
    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    static func encode(_ pairs: [(String, String)]) -> Data {
        Data(pairs.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&").utf8)
    }
}

// MARK: - Authorization attempt

/// One sign-in attempt: fresh state, nonce and PKCE, and the exact redirect URI.
nonisolated struct AuthorizationAttempt: Sendable {
    let state: String
    let nonce: String
    let pkce: PKCE
    let redirectURI: String
    /// The saved issued `oaiapp_…` id for a returning registration; nil registers anew.
    let issuedClientID: String?
    let hostID: String

    init(port: UInt16, issuedClientID: String?, hostID: String,
         state: String = RandomToken.make(), nonce: String = RandomToken.make(), pkce: PKCE = .random()) {
        self.state = state
        self.nonce = nonce
        self.pkce = pkce
        self.redirectURI = OpenAIAuth.redirectURI(port: port)
        self.issuedClientID = issuedClientID
        self.hostID = hostID
    }

    var isRegistration: Bool { issuedClientID == nil }

    func authorizeURL(idTokenHint: String? = nil, loginHint: String? = nil) -> URL {
        var items: [(String, String)] = [
            ("client_id", issuedClientID ?? OpenAIAuth.registrationClientID),
        ]
        if isRegistration { items.append(("agent_name_hint", OpenAIAuth.agentName)) }
        items += [
            ("ext_agent_host_id", hostID),
            ("response_type", "code"),
            ("redirect_uri", redirectURI),
            ("scope", OpenAIAuth.scopes.joined(separator: " ")),
            ("resource", OpenAIAuth.resource),
            ("state", state),
            ("nonce", nonce),
            ("code_challenge", pkce.challenge),
            ("code_challenge_method", "S256"),
        ]
        if !isRegistration, let idTokenHint { items.append(("id_token_hint", idTokenHint)) }
        if !isRegistration, let loginHint { items.append(("login_hint", loginHint)) }
        let query = items.map { "\($0.0)=\(FormEncoding.escape($0.1))" }.joined(separator: "&")
        return URL(string: OpenAIAuth.authorizeURL.absoluteString + "?" + query)!
    }

    /// Validates the loopback callback (`/auth/callback?code&state&client_id&scope`)
    /// and returns the code plus the client id to exchange it with.
    func validateCallback(_ target: String) throws(SignInError) -> (code: String, clientID: String) {
        guard let components = URLComponents(string: "http://127.0.0.1" + target),
              components.path == OpenAIAuth.callbackPath else { throw .invalidCallback }
        var q: [String: String] = [:]
        for item in components.queryItems ?? [] { q[item.name] = item.value ?? "" }
        guard q["state"] == state else { throw .stateMismatch }
        if let error = q["error"] {
            throw error == "access_denied" ? .denied : .oauth(error, q["error_description"])
        }
        guard let code = q["code"], !code.isEmpty else { throw .invalidCallback }
        let returned = q["client_id"].flatMap { $0.isEmpty ? nil : $0 }
        if let issuedClientID {
            // A returning sign-in keeps its registration; a different id is rejected.
            if let returned, returned != issuedClientID { throw .clientMismatch }
            return (code, issuedClientID)
        }
        guard let returned, returned != OpenAIAuth.registrationClientID else { throw .registrationIncomplete }
        return (code, returned)
    }
}

nonisolated enum SignInError: Error, Equatable, Sendable {
    case cancelled
    case denied
    case stateMismatch
    case invalidCallback
    case clientMismatch
    case registrationIncomplete
    case portUnavailable
    case planNotGranted
    case idToken(String)
    case oauth(String, String?)
    case network(String)

    var message: String {
        switch self {
        case .cancelled: "Sign-in was cancelled."
        case .denied: "ChatGPT access wasn't allowed. You can try again any time."
        case .planNotGranted: "Signed in, but ChatGPT plan usage wasn't granted. Try again and allow it, or check that your plan is Plus or Pro."
        case .portUnavailable: "Nora couldn't start its sign-in listener. Close other apps using port 1455 and try again."
        case .network(let m): "Couldn't reach ChatGPT. \(m)"
        case .oauth(let code, let description): description ?? "Sign-in failed (\(code))."
        case .idToken: "ChatGPT's sign-in response couldn't be verified. Please try again."
        case .stateMismatch, .invalidCallback, .clientMismatch, .registrationIncomplete:
            "Sign-in didn't complete. Please try again."
        }
    }
}

// MARK: - Token endpoint

nonisolated struct TokenResponse: Decodable, Sendable {
    let accessToken: String
    let refreshToken: String?
    let idToken: String?
    let tokenType: String?
    let expiresIn: Double?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", refreshToken = "refresh_token", idToken = "id_token"
        case tokenType = "token_type", expiresIn = "expires_in", scope
    }

    var scopes: [String] { (scope ?? "").split(separator: " ").map(String.init) }
    var grantsPlanUsage: Bool { scopes.contains(OpenAIAuth.planScope) }
}

nonisolated struct OAuthErrorBody: Decodable, Sendable {
    let error: String
    let errorDescription: String?
    enum CodingKeys: String, CodingKey { case error, errorDescription = "error_description" }

    /// Refresh errors that mean the refresh token is dead: sign in again.
    var isTerminalRefreshError: Bool {
        ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
         "refresh_token_invalidated", "refresh_token_reused"].contains(error)
    }
}

nonisolated enum TokenRequests {
    static func authorizationCode(code: String, clientID: String, verifier: String, redirectURI: String) -> URLRequest {
        form(OpenAIAuth.tokenURL, [
            ("grant_type", "authorization_code"), ("client_id", clientID), ("code", code),
            ("code_verifier", verifier), ("redirect_uri", redirectURI), ("resource", OpenAIAuth.resource),
        ])
    }

    /// No `scope`: the grant keeps its scopes. Refresh tokens rotate.
    static func refresh(refreshToken: String, clientID: String) -> URLRequest {
        form(OpenAIAuth.tokenURL, [
            ("grant_type", "refresh_token"), ("client_id", clientID),
            ("refresh_token", refreshToken), ("resource", OpenAIAuth.resource),
        ])
    }

    static func revoke(refreshToken: String, clientID: String) -> URLRequest {
        form(OpenAIAuth.revokeURL, [
            ("token", refreshToken), ("token_type_hint", "refresh_token"), ("client_id", clientID),
        ])
    }

    private static func form(_ url: URL, _ pairs: [(String, String)]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = FormEncoding.encode(pairs)
        request.timeoutInterval = 30
        return request
    }
}

// MARK: - Stored credentials

/// One signed-in ChatGPT account. Lives in the Keychain as JSON.
nonisolated struct ChatGPTCredentials: Codable, Hashable, Sendable {
    var clientID: String
    var subject: String
    var email: String?
    var idToken: String
    var accessToken: String
    var refreshToken: String
    var scopes: [String]
    var expiresAt: Date
    var savedAt: Date

    var grantsPlanUsage: Bool { scopes.contains(OpenAIAuth.planScope) }

    /// Refresh a few minutes early so a long stream doesn't start on a dying token.
    func needsRefresh(at now: Date = .now, leeway: TimeInterval = 180) -> Bool {
        now.addingTimeInterval(leeway) >= expiresAt
    }

    /// Replace access token, refresh token, scopes and expiry together.
    func refreshed(with response: TokenResponse, now: Date = .now) -> ChatGPTCredentials {
        var c = self
        c.accessToken = response.accessToken
        if let r = response.refreshToken { c.refreshToken = r }
        if let id = response.idToken { c.idToken = id }
        if response.scope != nil { c.scopes = response.scopes }
        c.expiresAt = now.addingTimeInterval(response.expiresIn ?? 3600)
        c.savedAt = now
        return c
    }
}

// MARK: - Loopback HTTP

/// The few bytes of HTTP the loopback callback listener needs.
nonisolated enum LoopbackHTTP {
    /// Request target ("/auth/callback?code=…") from a GET request head, once complete.
    static func requestTarget(_ data: Data) -> String? {
        guard let head = String(data: data, encoding: .utf8), head.contains("\r\n\r\n") || head.contains("\n\n"),
              let line = head.split(whereSeparator: \.isNewline).first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else { return nil }
        return String(parts[1])
    }

    static func isCallback(_ target: String) -> Bool {
        URLComponents(string: "http://127.0.0.1" + target)?.path == OpenAIAuth.callbackPath
    }

    static func response(status: String = "200 OK", body: String) -> Data {
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bytes.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + bytes
    }

    static let donePage = """
    <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">\
    <title>Nora</title></head><body style="font:17px -apple-system,system-ui;background:#0f0f0f;color:#f2f1ee;\
    display:flex;align-items:center;justify-content:center;height:90vh;margin:0">\
    <p>You're signed in. You can return to Nora.</p></body></html>
    """
}
