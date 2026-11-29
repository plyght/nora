import Darwin
import Foundation
import Network
import Observation
import Security
import UIKit

@Observable
final class PhoneRelayHost {
    static let shared = PhoneRelayHost()

    private(set) var isEnabled = UserDefaults.standard.bool(forKey: "nora.phoneRelayEnabled")
    private(set) var pairingLink: String?
    private(set) var problem: String?
    private var listener: NWListener?
    private var listeningAddress: String?
    private var generation = UUID()
    private var token: String?
    private var clients: [UUID: NWConnection] = [:]
    private var timeouts: [UUID: Task<Void, Never>] = [:]
    /// Each open connection's tailnet address, to remember the desktops that read.
    private var peers: [UUID: String] = [:]
    /// Desktops that read from this iPhone with the token, and when they last did.
    /// Nora pushes to them on every wake, so they stay current while the app is in
    /// the background, when iOS won't let it accept connections.
    private var desktops: [String: Date] = (UserDefaults.standard.dictionary(forKey: "nora.phoneRelayDesktops")
        as? [String: Date]) ?? [:] {
        didSet { UserDefaults.standard.set(desktops, forKey: "nora.phoneRelayDesktops") }
    }
    private var lastLivePush = Date.distantPast
    nonisolated static let desktopPort: UInt16 = 8744
    var live: Data?
    var history: Data?

    private init() {}

    func start() {
        guard let address = Self.tailnetAddress() else {
            closeListener()
            problem = "Connect Tailscale on this iPhone and try again."
            return
        }
        guard let token = token ?? (isEnabled ? Self.loadToken() : nil) ?? Self.createToken() else {
            problem = "Couldn’t save the pairing key on this iPhone."
            return
        }
        self.token = token
        isEnabled = true
        UserDefaults.standard.set(true, forKey: "nora.phoneRelayEnabled")
        listen(at: address, token: token)
    }

    func resume() {
        endGrace()
        if isEnabled { start() }
    }

    /// Called whenever Nora runs, including background wakes for the ring (each live
    /// sample or sync): if iOS reclaimed the listener while Nora was suspended, open
    /// it again, so desktops can read whenever the app is awake.
    func keepAlive() {
        guard isEnabled, listener == nil else { return }
        start()
    }

    /// Leaving the foreground no longer closes the listener: iOS keeps Nora running
    /// while the ring wakes it, and for a short grace period after backgrounding, and
    /// the listener serves desktops whenever that is the case. A reclaimed socket
    /// fails and is reopened by `keepAlive()` on the next wake.
    func suspend() {
        guard isEnabled, listener != nil, backgroundGrace == .invalid else { return }
        backgroundGrace = UIApplication.shared.beginBackgroundTask(withName: "Desktop sharing") { [weak self] in
            self?.endGrace()
        }
    }

    func endGrace() {
        guard backgroundGrace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundGrace)
        backgroundGrace = .invalid
    }

    private var backgroundGrace: UIBackgroundTaskIdentifier = .invalid

    func stop() {
        isEnabled = false
        UserDefaults.standard.removeObject(forKey: "nora.phoneRelayEnabled")
        closeListener()
        SecItemDelete(Self.keychainQuery as CFDictionary)
        token = nil
        live = nil
        history = nil
        problem = nil
    }

    private func listen(at address: String, token: String) {
        guard listener == nil || listeningAddress != address else { return }
        closeListener()
        problem = nil
        let parameters = NWParameters.tcp
        guard let host = IPv4Address(address), let port = NWEndpoint.Port(rawValue: 8743) else { return }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(host), port: port)
        do {
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listeningAddress = address
            let generation = generation
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation else { return }
                    switch state {
                    case .ready:
                        self.problem = nil
                        self.pairingLink = "nora-phone://pair?ipv4=\(address)&token=\(token)"
                    case .waiting, .failed:
                        self.closeListener()
                        // In the background this is iOS reclaiming the socket, not a
                        // fault: keepAlive() reopens it on the next wake.
                        if UIApplication.shared.applicationState == .active {
                            self.problem = "Couldn’t listen on the Tailscale address. Check Tailscale and retry."
                        }
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation else { connection.cancel(); return }
                    self.accept(connection)
                }
            }
            listener.start(queue: .main)
        } catch {
            problem = "Couldn’t open a relay on this iPhone."
        }
    }

    private func closeListener() {
        generation = UUID()
        listener?.cancel()
        listener = nil
        listeningAddress = nil
        pairingLink = nil
        for id in Array(clients.keys) { finish(id) }
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < 12,
              case .hostPort(let peer, _) = connection.endpoint,
              case .ipv4(let address) = peer,
              DirectRelayHTTPS.isTailnetIPv4(address.debugDescription) else {
            connection.cancel()
            return
        }
        let id = UUID()
        clients[id] = connection
        peers[id] = address.debugDescription
        timeouts[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.finish(id)
        }
        connection.start(queue: .main)
        receive(id, header: Data())
    }

    private func receive(_ id: UUID, header: Data) {
        let limit = 8192
        guard header.count < limit, let connection = clients[id] else { finish(id); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: limit - header.count) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self, self.clients[id] != nil else { return }
                var combined = header
                if let data { combined.append(data) }
                if let end = combined.range(of: Data("\r\n\r\n".utf8)) {
                    self.reply(id, request: combined.prefix(end.lowerBound))
                } else if complete || error != nil {
                    self.finish(id)
                } else {
                    self.receive(id, header: combined)
                }
            }
        }
    }

    private func reply(_ id: UUID, request: Data) {
        guard let connection = clients[id], let token else { finish(id); return }
        let response = Self.response(to: request, token: token, live: live, history: history)
        // A desktop that reads with the token gets pushes from now on.
        if response.authorized, let peer = peers[id] { desktops[peer] = .now }
        let header = Data("HTTP/1.1 \(response.status)\r\nContent-Type: application/json\r\nContent-Length: \(response.body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        connection.send(content: header, isComplete: false, completion: .idempotent)
        connection.send(content: response.body, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor [weak self] in self?.finish(id) }
        })
    }

    nonisolated static func response(to request: Data, token: String, live: Data?, history: Data?)
        -> (status: String, body: Data, authorized: Bool) {
        guard let text = String(data: request, encoding: .utf8) else { return ("400 Bad Request", Data(), false) }
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ", omittingEmptySubsequences: false) ?? []
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else {
            return ("400 Bad Request", Data(), false)
        }
        guard parts[0] == "GET" else { return ("405 Method Not Allowed", Data(), false) }
        if parts[1] == "/health" {
            return ("200 OK", Data(#"{"service":"nora-phone"}"#.utf8), false)
        }
        guard parts[1] == "/v1/live" || parts[1] == "/v1/history" else { return ("404 Not Found", Data(), false) }
        let supplied = lines.dropFirst().compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "authorization" else { return nil }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let expected = "Bearer " + token
        guard supplied.count == 1, supplied[0].utf8.count == expected.utf8.count,
              zip(supplied[0].utf8, expected.utf8).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else {
            return ("401 Unauthorized", Data(), false)
        }
        guard let body = parts[1] == "/v1/live" ? live : history else { return ("404 Not Found", Data(), true) }
        return ("200 OK", body, true)
    }

    private func finish(_ id: UUID) {
        timeouts.removeValue(forKey: id)?.cancel()
        clients.removeValue(forKey: id)?.cancel()
        peers.removeValue(forKey: id)
    }

    // MARK: Pushing to desktops

    /// The latest live reading, to every desktop that has read in the last two
    /// weeks (at most every 2 s). Runs on any wake, foreground or background.
    func pushLive() {
        guard isEnabled, let live, Date.now.timeIntervalSince(lastLivePush) >= 2 else { return }
        lastLivePush = .now
        push(live, path: "/v1/live")
    }

    /// The synced history, when it changes.
    func pushHistory() {
        guard isEnabled, let history else { return }
        push(history, path: "/v1/history")
    }

    private func push(_ body: Data, path: String) {
        guard let token else { return }
        let recent = desktops.filter { Date.now.timeIntervalSince($0.value) < 14 * 86_400 }
        if recent.count != desktops.count { desktops = recent }
        for address in recent.keys {
            Self.post(body, path: path, to: address, token: token)
        }
    }

    /// One short POST over the tailnet (WireGuard-encrypted), fire and forget:
    /// the desktop still polls, so a missed push only means a slower update.
    nonisolated private static func post(_ body: Data, path: String, to address: String, token: String) {
        guard DirectRelayHTTPS.isTailnetIPv4(address), let host = IPv4Address(address),
              let port = NWEndpoint.Port(rawValue: desktopPort) else { return }
        let connection = NWConnection(host: .ipv4(host), port: port, using: .tcp)
        let header = "POST \(path) HTTP/1.1\r\nHost: \(address):\(desktopPort)\r\nAuthorization: Bearer \(token)\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        let queue = DispatchQueue(label: "com.plyght.nora.push")
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 512) { _, _, _, _ in
                        connection.cancel()
                    }
                })
            case .failed, .waiting:
                connection.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 6) { connection.cancel() }
    }

    private static var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.plyght.nora.relay",
         kSecAttrAccount as String: "phone-read-token"]
    }

    private static func loadToken() -> String? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, data.count == 64,
              data.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func createToken() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let data = Data(token.utf8)
        let update = SecItemUpdate(keychainQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return token }
        guard update == errSecItemNotFound else { return nil }
        var item = keychainQuery
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess ? token : nil
    }

    private static func tailnetAddress() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var addresses: Set<String> = []
        for current in sequence(first: interfaces, next: { $0.pointee.ifa_next }) {
            let interface = current.pointee
            guard interface.ifa_flags & UInt32(IFF_UP) != 0,
                  String(cString: interface.ifa_name).hasPrefix("utun"),
                  let address = interface.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let value = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if DirectRelayHTTPS.isTailnetIPv4(value) { addresses.insert(value) }
        }
        return addresses.count == 1 ? addresses.first : nil
    }
}
