import AuthenticationServices
import Foundation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// Sign in with ChatGPT – ChatGPT plan usage, on iOS.
//
// The flow only allows a loopback redirect (http://127.0.0.1:<port>/auth/callback),
// so the authorize page is shown in an ASWebAuthenticationSession while
// LoopbackCallbackServer listens on 127.0.0.1. When the browser hits the callback
// Nora answers it, cancels the sheet and exchanges the code.

nonisolated enum ChatGPTAuthError: Error, Equatable, Sendable {
    case signedOut
    /// The refresh token is dead (revoked, expired, reused): sign in again.
    case reauthRequired
    case network(String)
    case server(String)
}

/// Holds the signed-in credentials and hands out access tokens. An actor, so
/// refreshes are serialized: refresh tokens rotate, and two concurrent refreshes
/// with the same token would invalidate the grant.
actor ChatGPTSession {
    static let shared = ChatGPTSession()

    private var credentials: ChatGPTCredentials? = IntelligenceKeychain.credentials()
    private var refreshing: Task<ChatGPTCredentials, any Error>?

    var current: ChatGPTCredentials? { credentials }

    func install(_ c: ChatGPTCredentials) {
        credentials = c
        IntelligenceKeychain.setCredentials(c)
    }

    /// Forgets the tokens (the issued client id and host id stay, for the next sign-in).
    @discardableResult
    func clear() -> ChatGPTCredentials? {
        let old = credentials
        credentials = nil
        refreshing?.cancel()
        refreshing = nil
        IntelligenceKeychain.delete(.credentials)
        return old
    }

    /// A usable access token, refreshing first when it's about to expire.
    func accessToken(forceRefresh: Bool = false) async throws -> String {
        guard let c = credentials else { throw ChatGPTAuthError.signedOut }
        if !forceRefresh, !c.needsRefresh() { return c.accessToken }
        if let refreshing { return try await refreshing.value.accessToken }
        let task = Task { try await Self.refresh(c) }
        refreshing = task
        defer { refreshing = nil }
        do {
            let fresh = try await task.value
            install(fresh)
            return fresh.accessToken
        } catch ChatGPTAuthError.reauthRequired {
            credentials = nil
            IntelligenceKeychain.delete(.credentials)
            throw ChatGPTAuthError.reauthRequired
        }
    }

    private static func refresh(_ c: ChatGPTCredentials) async throws -> ChatGPTCredentials {
        let request = TokenRequests.refresh(refreshToken: c.refreshToken, clientID: c.clientID)
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) }
        catch { throw ChatGPTAuthError.network(error.localizedDescription) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if let e = try? JSONDecoder().decode(OAuthErrorBody.self, from: data), e.isTerminalRefreshError {
                throw ChatGPTAuthError.reauthRequired
            }
            if status == 401 { throw ChatGPTAuthError.reauthRequired }
            throw ChatGPTAuthError.server("refresh failed (\(status))")
        }
        guard let token = try? JSONDecoder().decode(TokenResponse.self, from: data) else {
            throw ChatGPTAuthError.server("unreadable refresh response")
        }
        return c.refreshed(with: token)
    }

    /// Best-effort revocation on sign-out. Success is an empty 200.
    nonisolated static func revoke(_ c: ChatGPTCredentials) async {
        _ = try? await URLSession.shared.data(for: TokenRequests.revoke(refreshToken: c.refreshToken, clientID: c.clientID))
    }
}

/// One interactive sign-in. Keep it alive until `run` returns.
final class ChatGPTSignInFlow: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var webSession: ASWebAuthenticationSession?

    /// Signs in and returns validated credentials. Plan usage may still be missing
    /// (`grantsPlanUsage`): the caller decides what to show.
    func run(idTokenHint: String? = nil) async throws -> ChatGPTCredentials {
        let server = LoopbackCallbackServer()
        let port: UInt16
        do { port = try await server.start() } catch { throw SignInError.portUnavailable }
        defer { server.stop() }

        let savedClientID = IntelligenceKeychain.string(.clientID)
        let attempt = AuthorizationAttempt(port: port, issuedClientID: savedClientID,
                                           hostID: IntelligenceKeychain.hostID())
        let url = attempt.authorizeURL(idTokenHint: idTokenHint, loginHint: IntelligenceKeychain.string(.loginHint))

        // The callback URL never matches this scheme: the loopback listener catches
        // the redirect instead and the sheet is cancelled. If the user closes the
        // sheet first, stopping the server ends the wait.
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme("nora-intelligence")) { @Sendable _, _ in
            server.stop()
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        webSession = session
        defer { webSession = nil }
        guard session.start() else { throw SignInError.cancelled }

        let target: String
        do { target = try await server.waitForCallback() } catch {
            session.cancel()
            throw SignInError.cancelled
        }
        session.cancel()

        let (code, clientID) = try attempt.validateCallback(target)
        if attempt.isRegistration { IntelligenceKeychain.setString(clientID, for: .clientID) }

        let token: TokenResponse
        do {
            token = try await Self.post(TokenRequests.authorizationCode(
                code: code, clientID: clientID, verifier: attempt.pkce.verifier, redirectURI: attempt.redirectURI))
        } catch SignInError.oauth("invalid_client", let d) {
            // The registration is gone (e.g. disconnected in ChatGPT settings): register anew next time.
            IntelligenceKeychain.delete(.clientID)
            throw SignInError.oauth("invalid_client", d)
        }
        guard let idToken = token.idToken, let refreshToken = token.refreshToken else {
            throw SignInError.oauth("incomplete_token_response", nil)
        }

        let jwks: JWKSet = try await Self.get(OpenAIAuth.jwksURL)
        let jwt: JWT
        do {
            jwt = try IDTokenVerifier.verify(idToken, jwks: jwks, issuer: OpenAIAuth.issuer,
                                             audience: clientID, nonce: attempt.nonce)
        } catch { throw SignInError.idToken(error.code) }

        let now = Date.now
        let credentials = ChatGPTCredentials(
            clientID: clientID, subject: jwt.claims.sub ?? "", email: jwt.claims.email,
            idToken: idToken, accessToken: token.accessToken, refreshToken: refreshToken,
            scopes: token.scopes, expiresAt: now.addingTimeInterval(token.expiresIn ?? 3600), savedAt: now)
        if let email = jwt.claims.email { IntelligenceKeychain.setString(email, for: .loginHint) }
        return credentials
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if canImport(UIKit)
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            if let key = scenes.flatMap(\.windows).first(where: \.isKeyWindow) { return key }
            if let scene = scenes.first { return scenes.first?.windows.first ?? UIWindow(windowScene: scene) }
            return ASPresentationAnchor()
            #else
            // The Mac app shares this file: sign in over its key window.
            return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
            #endif
        }
    }

    // MARK: HTTP

    nonisolated private static func post<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) }
        catch { throw SignInError.network(error.localizedDescription) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if let e = try? JSONDecoder().decode(OAuthErrorBody.self, from: data) {
                throw SignInError.oauth(e.error, e.errorDescription)
            }
            throw SignInError.oauth("http_\(status)", nil)
        }
        guard let value = try? JSONDecoder().decode(T.self, from: data) else {
            throw SignInError.oauth("unreadable_response", nil)
        }
        return value
    }

    nonisolated private static func get<T: Decodable>(_ url: URL) async throws -> T {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) }
        catch { throw SignInError.network(error.localizedDescription) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let value = try? JSONDecoder().decode(T.self, from: data) else {
            throw SignInError.idToken("jwks_unavailable")
        }
        return value
    }
}
