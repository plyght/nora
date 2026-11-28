import CryptoKit
import Foundation
import Network
import Observation
import Security

@Observable
final class RelayPublisher {
    static let shared = RelayPublisher()

    nonisolated struct Configuration: Codable, Sendable {
        let endpoint: String
        let token: String
        var ipv4: String? = nil

        var url: URL? {
            guard let pieces = URLComponents(string: endpoint),
                  pieces.scheme == "https",
                  let host = pieces.host?.lowercased(), host.hasSuffix(".ts.net"),
                  pieces.user == nil, pieces.password == nil, pieces.query == nil, pieces.fragment == nil,
                  pieces.path.isEmpty || pieces.path == "/" else { return nil }
            return pieces.url
        }

        /// Imported and hand-entered configurations get the same checks as discovered
        /// ones: a Tailscale HTTPS host on the relay's port 8443.
        var valid: Bool {
            url?.port == 8443 && (ipv4.map(DirectRelayHTTPS.isTailnetIPv4) ?? true)
                && token.count >= 32 && token.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }

        /// The relay's fingerprint ("1A2B-3C4D"), to compare with the desktop's.
        var fingerprint: String { PairingCode.fingerprint(token: token) }
    }

    private struct LivePayload: Encodable {
        let bpm: Double?
        let hrv: Double?
        let stress: Double?
        let updatedAtMs: Int64
        let state: String

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(bpm, forKey: .bpm)
            try values.encode(hrv, forKey: .hrv)
            try values.encode(stress, forKey: .stress)
            try values.encode(updatedAtMs, forKey: .updatedAtMs)
            try values.encode(state, forKey: .state)
        }

        enum CodingKeys: String, CodingKey { case bpm, hrv, stress, updatedAtMs, state }
    }

    private(set) var configuration: Configuration?
    private(set) var status = "Off"
    /// A history upload, with a digest of its content (minus the timestamp) so an
    /// unchanged history isn't uploaded again on every sync.
    nonisolated struct HistoryPayload: Sendable {
        let body: Data
        let digest: String
    }

    /// Live readings go out at most this often (state changes go out right away).
    static let liveInterval: TimeInterval = 10
    /// Larger histories are not relayed.
    static let maxHistoryBytes = 8 * 1024 * 1024

    private var previousState: String?
    private var lastSend: Date = .distantPast
    private var liveRetryAt: Date = .distantPast
    private var historyRetryAt: Date = .distantPast
    private var liveTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var pendingHistory: HistoryPayload?
    private var sendingHistoryDigest: String?
    private var sentHistoryDigest: String?
    private var rejectedHistoryDigest: String?
    private var pendingLive: LivePayload?
    /// Live is paused for sleep check-ins: don't relay readings meanwhile.
    private var liveSuspended = false
    private let network: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 10
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: RelayNetworkDelegate(), delegateQueue: nil)
    }()

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.plyght.nora.relay",
            kSecAttrAccount as String: "publisher",
        ]
    }

    private init() {
        var lookup = Self.query
        lookup[kSecReturnData as String] = true
        var item: CFTypeRef?
        if SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let saved = try? JSONDecoder().decode(Configuration.self, from: data),
           saved.valid {
            configuration = saved
            status = "Waiting for ring data"
        }
    }

    /// Pairs with the relay using the code shown on the desktop. The relay must
    /// prove it knows the code (an HMAC over both nonces, keyed by the code) before
    /// this phone answers with its own proof, so a look-alike relay found over
    /// Bonjour gets nothing: neither the code nor anything to test guesses against.
    func discoverConfiguration(at endpoint: String, ipv4: String?, code: String) async throws -> Configuration {
        guard let url = Configuration(endpoint: endpoint, token: "").url, url.port == 8443,
              let host = url.host?.lowercased(),
              ipv4.map(DirectRelayHTTPS.isTailnetIPv4) ?? true else {
            throw RelayError.invalidConfiguration
        }
        guard let code = PairingCode.normalize(code) else { throw RelayError.codeFormat }
        let setup = url.appendingPathComponent("v1").appendingPathComponent("setup")
        let clientNonce = PairingCode.nonce()

        let (challengeData, challengeStatus) = try await perform(
            Self.setupRequest(setup, SetupRequest(nonce: clientNonce)), ipv4: ipv4)
        guard challengeStatus == 200 else { throw Self.setupError(challengeStatus, challengeData) }
        guard challengeData.count < 1_024,
              let challenge = try? JSONDecoder().decode(SetupChallenge.self, from: challengeData),
              PairingCode.isNonce(challenge.nonce), PairingCode.isProof(challenge.proof) else {
            // A relay from before pairing codes hands out its token without one.
            // Nothing code-derived was sent; just don't use it.
            let outdated = (try? JSONDecoder().decode(Configuration.self, from: challengeData)) != nil
            throw outdated ? RelayError.relayOutdated : RelayError.setupRejected
        }
        let relayProof = PairingCode.proof(code: code, side: "relay", host: host,
                                           clientNonce: clientNonce, serverNonce: challenge.nonce)
        guard PairingCode.matches(relayProof, challenge.proof) else { throw RelayError.codeMismatch }

        let answer = SetupRequest(nonce: clientNonce, serverNonce: challenge.nonce,
                                  proof: PairingCode.proof(code: code, side: "phone", host: host,
                                                           clientNonce: clientNonce, serverNonce: challenge.nonce))
        let (data, status) = try await perform(Self.setupRequest(setup, answer), ipv4: ipv4)
        guard status == 200 else { throw Self.setupError(status, data) }
        guard data.count < 8_192,
              var configuration = try? JSONDecoder().decode(Configuration.self, from: data),
              configuration.valid,
              configuration.url?.host?.lowercased() == host,
              configuration.url?.port == url.port else {
            throw RelayError.setupRejected
        }
        configuration.ipv4 = ipv4
        return configuration
    }

    nonisolated private struct SetupRequest: Encodable {
        var role = "publish"
        let nonce: String
        var serverNonce: String? = nil
        var proof: String? = nil
    }

    nonisolated private struct SetupChallenge: Decodable {
        let nonce: String
        let proof: String
    }

    nonisolated private struct SetupFailure: Decodable {
        let error: String
    }

    private static func setupRequest(_ url: URL, _ body: SetupRequest) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private static func setupError(_ status: Int, _ data: Data) -> RelayError {
        let reason = data.count < 1_024 ? (try? JSONDecoder().decode(SetupFailure.self, from: data))?.error : nil
        switch (status, reason) {
        case (403, "not-pairing"): return .notPairing
        case (403, "mismatch"): return .codeMismatch
        case (429, _): return .locked
        default: return .setupRejected
        }
    }

    func configure(_ value: Configuration) throws {
        guard value.valid else { throw RelayError.invalidConfiguration }
        let data = try JSONEncoder().encode(value)
        var result = SecItemUpdate(Self.query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if result == errSecItemNotFound {
            var item = Self.query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            result = SecItemAdd(item as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw RelayError.storage }
        stopTasks()
        configuration = value
        status = "Waiting for ring data"
        RingTrace.record("Desktop relay publishing configured")
    }

    func disable() {
        SecItemDelete(Self.query as CFDictionary)
        stopTasks()
        configuration = nil
        status = "Off"
    }

    func importLocalProvisioning() {
        #if NORA_RING_TRACE
        let file = URL.documentsDirectory.appendingPathComponent("NoraRelayPublisher.json")
        guard let data = try? Data(contentsOf: file) else { return }
        do {
            let value = try JSONDecoder().decode(Configuration.self, from: data)
            try configure(value)
            UserDefaults.standard.set(true, forKey: "nora.developerOptions")
            try FileManager.default.removeItem(at: file)
        } catch {
            RingTrace.record("Desktop relay setup file could not be imported")
        }
        #endif
    }

    func offerLive(bpm: Double?, hrv: Double?, stress: Double?, at date: Date?, state: String) {
        let host = PhoneRelayHost.shared
        host.keepAlive()
        guard configuration != nil || host.isEnabled else { return }
        // While live is slowed for sleep, only state changes (e.g. "idle") go out.
        if liveSuspended && state == "streaming" { return }
        let payload = LivePayload(bpm: bpm, hrv: hrv, stress: stress,
                                  updatedAtMs: Self.milliseconds(date ?? .now), state: state)
        if host.isEnabled {
            host.live = try? JSONEncoder().encode(payload)
            host.pushLive()
        }
        guard configuration != nil else { return }
        pendingLive = payload
        sendPendingLiveIfPossible()
        sendPendingHistoryIfPossible()
    }

    /// Set by the ring connection while live is slowed to sleep check-ins.
    func setLiveSuspended(_ suspended: Bool) {
        liveSuspended = suspended
        if suspended, pendingLive?.state == "streaming" { pendingLive = nil }
    }

    private func sendPendingLiveIfPossible() {
        guard let configuration, let payload = pendingLive, Date.now >= liveRetryAt, liveTask == nil,
              payload.state != previousState || Date.now.timeIntervalSince(lastSend) >= Self.liveInterval,
              let data = try? JSONEncoder().encode(payload) else { return }
        pendingLive = nil
        previousState = payload.state
        lastSend = .now
        liveTask = Task {
            let outcome = await send(data, kind: "live", configuration: configuration)
            guard !Task.isCancelled else { return }
            liveTask = nil
            switch outcome {
            case .sent, .superseded: sendPendingLiveIfPossible()
            case .retry: liveRetryAt = .now.addingTimeInterval(15)
            case .rejected: liveRetryAt = .now.addingTimeInterval(300)
            }
        }
    }

    /// Queues the synced history for the relay. Called after a successful load with
    /// at least one day; only uploads when the content actually changed.
    func offerHistory(summary: Data, hourlyHR: Data, days: [DayRecord]) async {
        let host = PhoneRelayHost.shared
        host.keepAlive()
        guard configuration != nil || host.isEnabled,
              let payload = await Self.historyPayload(summary: summary, hourlyHR: hourlyHR, days: days)
        else { return }
        guard payload.body.count <= Self.maxHistoryBytes else {
            RingTrace.record("Desktop relay history too large bytes=\(payload.body.count)")
            return
        }
        if host.isEnabled, host.history != payload.body {
            host.history = payload.body
            host.pushHistory()
        }
        guard configuration != nil,
              ![sentHistoryDigest, sendingHistoryDigest, rejectedHistoryDigest, pendingHistory?.digest]
                .contains(payload.digest) else { return }
        pendingHistory = payload
        sendPendingHistoryIfPossible()
    }

    /// Only the fields the desktop apps show. Identifiers (BLE MAC, hardware id,
    /// serial), the wearer's profile, clock diagnostics, digest internals and
    /// anything else the core adds later stay on the phone.
    nonisolated private static let summaryFields = ["tz", "nights", "activity", "activity_daily", "activity_profile"]
    nonisolated private static let vitalsFields = ["hrv", "rhr", "hr"]
    nonisolated private static let hourlyFields = ["tz_offset", "minutes", "hours", "bins", "latest"]

    @concurrent
    nonisolated private static func historyPayload(summary: Data, hourlyHR: Data, days: [DayRecord]) async -> HistoryPayload? {
        guard let source = (try? JSONSerialization.jsonObject(with: summary)) as? [String: Any],
              !(source["error"] is String),
              let hourlySource = (try? JSONSerialization.jsonObject(with: hourlyHR)) as? [String: Any] else { return nil }
        var relayed: [String: Any] = [:]
        for key in summaryFields { relayed[key] = source[key] }
        if let vitals = source["vitals"] as? [String: Any] {
            relayed["vitals"] = vitals.filter { vitalsFields.contains($0.key) }
        }
        if let device = source["device"] as? [String: Any] {
            var kept: [String: Any] = [:]
            if let battery = device["battery_pct"] as? NSNumber { kept["battery_pct"] = battery }
            if let history = device["battery_history"] as? [[Double]] { kept["battery_history"] = history }
            if let firmware = device["firmware"] as? String { kept["firmware"] = firmware }
            relayed["device"] = kept
        }
        let scores = Dictionary(uniqueKeysWithValues: days.map { day in
            (day.id, ["readiness": day.readiness, "sleep": day.availableSleepScore, "activity": day.activityScore])
        })
        if let encoded = try? JSONEncoder().encode(scores),
           let scoreObject = try? JSONSerialization.jsonObject(with: encoded) {
            relayed["nora_scores"] = scoreObject
        }
        // The wearer's goals and units, so desktops show the same figures in the same
        // units. Inside the summary: the relay accepts only its fixed top-level keys.
        relayed["nora_preferences"] = [
            "energy": Preferences.energy.rawValue,
            "temperature": Preferences.temperature.rawValue,
            "distance": Preferences.distance.rawValue,
            "activeCalorieGoal": Preferences.activeCalorieGoal,
            "stepGoal": Preferences.stepGoal,
            // The ring's finish, so desktops show the ring the wearer actually has.
            "finish": UserDefaults.standard.string(forKey: "finish") ?? "silver",
        ] as [String: Any]
        let hourly = hourlySource.filter { hourlyFields.contains($0.key) }
        // Sorted keys keep the bytes (and so the digest) stable for the same content.
        guard let content = try? JSONSerialization.data(withJSONObject: ["summary": relayed, "hourlyHR": hourly],
                                                        options: [.sortedKeys]),
              content.first == UInt8(ascii: "{") else { return nil }
        let digest = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        var body = Data(#"{"updatedAtMs":\#(milliseconds(.now)),"#.utf8)
        body.append(content.dropFirst())
        return HistoryPayload(body: body, digest: digest)
    }

    private func sendPendingHistoryIfPossible() {
        guard let configuration, let payload = pendingHistory, historyTask == nil, Date.now >= historyRetryAt else { return }
        pendingHistory = nil
        sendingHistoryDigest = payload.digest
        historyTask = Task {
            let outcome = await send(payload.body, kind: "history", configuration: configuration)
            guard !Task.isCancelled else { return }
            historyTask = nil
            sendingHistoryDigest = nil
            switch outcome {
            case .sent:
                sentHistoryDigest = payload.digest
                sendPendingHistoryIfPossible()
            case .retry:
                historyRetryAt = .now.addingTimeInterval(15)
                if pendingHistory == nil { pendingHistory = payload }
            case .rejected:
                rejectedHistoryDigest = payload.digest
            case .superseded:
                // Dropped: a newer history is already there; the next change re-offers.
                sendPendingHistoryIfPossible()
            }
        }
    }

    private enum SendOutcome { case sent, retry, rejected, superseded }

    private func send(_ body: Data, kind: String, configuration: Configuration) async -> SendOutcome {
        guard let url = configuration.url else { return .rejected }
        var request = URLRequest(url: url.appendingPathComponent("v1").appendingPathComponent(kind))
        request.httpMethod = "PUT"
        request.setValue("Bearer " + configuration.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (_, code) = try await perform(request, ipv4: configuration.ipv4)
            guard !Task.isCancelled else { return .retry }
            if code == 409 {
                // The relay already holds something newer: this payload is moot.
                RingTrace.record("Desktop relay superseded kind=\(kind)")
                return .superseded
            }
            guard code == 204 else {
                RingTrace.record("Desktop relay publish rejected kind=\(kind) status=\(code)")
                status = code == 401 ? "Check the publishing token" : "Relay is unavailable"
                // A 4xx means this request won't work as sent; only auth, timeout and
                // rate-limit answers are worth trying again.
                return (400...499).contains(code) && ![401, 408, 429].contains(code) ? .rejected : .retry
            }
            if status != "Publishing" || kind == "history" {
                RingTrace.record("Desktop relay published \(kind)")
            }
            status = "Publishing"
            return .sent
        } catch {
            guard !Task.isCancelled else { return .retry }
            RingTrace.record("Desktop relay unavailable error=\(RingTrace.error(error))")
            status = "Relay is unavailable"
            return .retry
        }
    }

    private func perform(_ request: URLRequest, ipv4: String?) async throws -> (Data, Int) {
        if let ipv4 {
            return try await DirectRelayHTTPS.request(request, ipv4: ipv4, maximumResponseSize: 16_384)
        }
        let (data, response) = try await network.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response.statusCode)
    }

    private func stopTasks() {
        liveTask?.cancel()
        historyTask?.cancel()
        liveTask = nil
        historyTask = nil
        pendingHistory = nil
        pendingLive = nil
        previousState = nil
        lastSend = .distantPast
        liveRetryAt = .distantPast
        historyRetryAt = .distantPast
        sendingHistoryDigest = nil
        sentHistoryDigest = nil
        rejectedHistoryDigest = nil
    }

    nonisolated private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private enum RelayError: LocalizedError {
        case invalidConfiguration, setupRejected, storage, codeFormat, codeMismatch, notPairing, locked, relayOutdated

        var errorDescription: String? {
            switch self {
            case .invalidConfiguration: "The relay didn't accept this iPhone. Set up sharing again."
            case .setupRejected: "The relay could not verify this Tailscale account. Check that Tailscale is connected."
            case .storage: "Couldn't save the sharing setup on this iPhone. Try setting up sharing again."
            case .codeFormat: "Enter the 8-character code shown on your desktop."
            case .codeMismatch: "That code didn't match. Check the code on your desktop."
            case .notPairing: "Pairing isn't open on your desktop. Start pairing there and try again."
            case .locked: "Too many tries. Start pairing again on your desktop to get a new code."
            case .relayOutdated: "Your desktop's relay needs updating before it can pair."
            }
        }
    }
}

private final class RelayNetworkDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// A relay found over Bonjour. Only adverts carrying a Tailnet IPv4 are kept, and
/// setup always connects to that address directly, so a spoofed advert on the LAN
/// can't point the phone at a public host.
nonisolated struct RelayCandidate: Hashable, Sendable {
    let endpoint: String
    let ipv4: String

    /// Vets a Bonjour TXT record (`endpoint`, `ipv4`): nil unless it names a
    /// Tailscale HTTPS host on port 8443 and carries a Tailnet IPv4.
    init?(endpoint: String?, ipv4: String?) {
        guard let endpoint, let ipv4, DirectRelayHTTPS.isTailnetIPv4(ipv4),
              let url = RelayPublisher.Configuration(endpoint: endpoint, token: "").url,
              url.port == 8443 else { return nil }
        self.endpoint = url.absoluteString
        self.ipv4 = ipv4
    }

    /// The full host name (and Tailnet address) to show before the user confirms.
    var displayHost: String {
        let host = URL(string: endpoint)?.host ?? endpoint
        return "\(host) (\(ipv4))"
    }
}

nonisolated enum DirectRelayHTTPS {
    private static let headerLimit = 16_384
    private static let separator = Data([13, 10, 13, 10])

    static func isTailnetIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "100"
            && (UInt8(parts[1]).map { (64...127).contains($0) } ?? false)
            && IPv4Address(address) != nil && address != "100.100.100.100"
    }

    static func request(_ request: URLRequest, ipv4: String, maximumResponseSize: Int) async throws -> (Data, Int) {
        guard isTailnetIPv4(ipv4), let address = IPv4Address(ipv4),
              let url = request.url, url.scheme == "https", let host = url.host?.lowercased(),
              host.hasSuffix(".ts.net"), url.port == 8443, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              ["/health", "/v1/setup", "/v1/live", "/v1/history"].contains(url.path),
              let method = request.httpMethod, ["GET", "POST", "PUT"].contains(method) else {
            throw URLError(.badURL)
        }

        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_tls_server_name(options, host)
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let connection = NWConnection(to: .hostPort(host: .ipv4(address), port: 8443), using: parameters)
        let body = request.httpBody ?? Data()
        var headers = "\(method) \(url.path) HTTP/1.1\r\nHost: \(host):8443\r\nConnection: close\r\nContent-Length: \(body.count)\r\n"
        for field in ["Authorization", "Content-Type", "Accept"] {
            if let value = request.value(forHTTPHeaderField: field) {
                guard !value.contains("\r"), !value.contains("\n") else { throw URLError(.badURL) }
                headers += "\(field): \(value)\r\n"
            }
        }
        var packet = Data((headers + "\r\n").utf8)
        packet.append(body)
        let bytes = packet

        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: bytes, completion: .contentProcessed { error in
                    if let error { continuation.finish(throwing: error) }
                    else { receive(from: connection, into: continuation) }
                })
            case .failed(let error):
                continuation.finish(throwing: error)
            case .cancelled:
                continuation.finish(throwing: CancellationError())
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .utility))

        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: (Data, Int).self) { group in
                group.addTask { try await response(from: stream, limit: maximumResponseSize) }
                group.addTask {
                    try await Task.sleep(for: .seconds(10))
                    throw URLError(.timedOut)
                }
                defer {
                    group.cancelAll()
                    connection.cancel()
                }
                guard let result = try await group.next() else { throw URLError(.badServerResponse) }
                return result
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private static func receive(from connection: NWConnection, into stream: AsyncThrowingStream<Data, Error>.Continuation) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, complete, error in
            if let data, !data.isEmpty { stream.yield(data) }
            if let error { stream.finish(throwing: error) }
            else if complete { stream.finish() }
            else { receive(from: connection, into: stream) }
        }
    }

    private static func response(from chunks: AsyncThrowingStream<Data, Error>, limit: Int) async throws -> (Data, Int) {
        var received = Data()
        var contentOffset: Int?
        var status: Int?
        var contentLength: Int?
        for try await chunk in chunks {
            guard received.count + chunk.count <= limit + headerLimit else { throw URLError(.dataLengthExceedsMaximum) }
            received.append(chunk)
            if contentOffset == nil {
                if let range = received.range(of: separator), range.lowerBound <= headerLimit {
                    let fields = try parseHeaders(received.prefix(range.lowerBound), limit: limit)
                    contentOffset = range.upperBound
                    status = fields.status
                    contentLength = fields.length
                } else if received.count > headerLimit {
                    throw URLError(.badServerResponse)
                }
            }
            if let contentOffset, let contentLength, let status, received.count - contentOffset >= contentLength {
                return (received.subdata(in: contentOffset..<(contentOffset + contentLength)), status)
            }
        }
        guard let contentOffset, let status, contentLength == nil, received.count - contentOffset <= limit else {
            throw URLError(.badServerResponse)
        }
        return (received.subdata(in: contentOffset..<received.count), status)
    }

    private static func parseHeaders(_ bytes: Data, limit: Int) throws -> (status: Int, length: Int?) {
        guard let text = String(data: bytes, encoding: .isoLatin1) else { throw URLError(.badServerResponse) }
        let lines = text.components(separatedBy: "\r\n")
        let statusLine = lines.first?.split(separator: " ", maxSplits: 2) ?? []
        guard statusLine.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(statusLine[0]),
              let status = Int(statusLine[1]), (200...599).contains(status) else {
            throw URLError(.badServerResponse)
        }
        if status == 204 || status == 304 { return (status, 0) }
        var length: Int?
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { throw URLError(.badServerResponse) }
            let name = parts[0].lowercased()
            if name == "transfer-encoding" { throw URLError(.badServerResponse) }
            if name == "content-length" {
                guard length == nil, let parsed = Int(parts[1].trimmingCharacters(in: .whitespaces)),
                      parsed >= 0 else { throw URLError(.badServerResponse) }
                guard parsed <= limit else { throw URLError(.dataLengthExceedsMaximum) }
                length = parsed
            }
        }
        return (status, length)
    }
}
