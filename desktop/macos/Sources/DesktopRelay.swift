import Darwin
import Foundation
import Observation

nonisolated enum DesktopSource: String, CaseIterable, Identifiable {
    case relay = "iPhone Relay"
    case bluetooth = "Direct Bluetooth"

    var id: Self {
        self
    }
}

nonisolated struct DesktopRelayEndpoint: Equatable {
    static let phonePort: UInt16 = 8743
    let url: URL
    var isPhone: Bool { url.scheme == "http" }

    init?(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: value),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, let url = parts.url else { return nil }
        switch parts.scheme?.lowercased() {
        case "https":
            self.url = url
        case "http":
            guard Self.isTailnetIPv4(host), parts.port == Int(Self.phonePort),
                  parts.path.isEmpty || parts.path == "/", let origin = Self.phoneURL(host) else { return nil }
            self.url = origin
        default:
            return nil
        }
    }

    static func isTailnetIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "100" else { return false }
        let octets = parts.compactMap { UInt8($0) }
        return octets.count == 4 && (64...127).contains(octets[1])
            && zip(parts, octets).allSatisfy { $0.0 == String($0.1) }
    }

    static func isPhoneToken(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func phoneURL(_ host: String) -> URL? {
        URL(string: "http://\(host):\(phonePort)")
    }
}

nonisolated struct DesktopRelaySetup: Decodable {
    let url: String
    let readToken: String

    static let file = DesktopPaths.directory.appendingPathComponent("relay-setup.json")

    static func phoneLink(_ value: String) -> Self? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 512, let parts = URLComponents(string: value),
              parts.scheme == "nora-phone", parts.host == "pair", parts.path.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count == 2,
              let address = items.first(where: { $0.name == "ipv4" })?.value,
              let token = items.first(where: { $0.name == "token" })?.value,
              DesktopRelayEndpoint.isTailnetIPv4(address), DesktopRelayEndpoint.isPhoneToken(token),
              let url = DesktopRelayEndpoint.phoneURL(address)
        else { return nil }
        return Self(url: url.absoluteString, readToken: token)
    }

    static func read(at file: URL = file) throws -> Self? {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw DesktopRelayError.setupFile }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_uid == geteuid(), status.st_mode & S_IFMT == S_IFREG,
              status.st_mode & 0o077 == 0, (1 ... 4096).contains(status.st_size),
              let data = try input.read(upToCount: 4097), data.count <= 4096 else { throw DesktopRelayError.setupFile }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

nonisolated struct DesktopRelayLive: Decodable {
    let bpm: Double?
    let hrv: Double?
    let stress: Double?
    let updatedAtMs: Int64
    let state: String

    var date: Date {
        Date(timeIntervalSince1970: Double(updatedAtMs) / 1000)
    }
}

nonisolated struct DesktopRelayHistory {
    let summary: Data
    let hourlyHR: Data
    let date: Date

    init(_ data: Data) throws {
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let summary = payload["summary"], let hourlyHR = payload["hourlyHR"],
              let millis = payload["updatedAtMs"] as? NSNumber else { throw URLError(.cannotParseResponse) }
        self.summary = try JSONSerialization.data(withJSONObject: summary)
        self.hourlyHR = try JSONSerialization.data(withJSONObject: hourlyHR)
        date = Date(timeIntervalSince1970: millis.doubleValue / 1000)
    }
}

nonisolated struct DiscoveredRelay: Identifiable {
    let origin: URL
    let setup: DesktopRelaySetup

    var id: URL {
        origin
    }

    var label: String {
        origin.host()?.split(separator: ".").first.map(String.init) ?? "Nora relay"
    }
}

nonisolated enum DesktopRelayDiscovery {
    static func find() async throws -> [DiscoveredRelay] {
        let origins = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[URL], Error>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try Self.origins() })
            }
        }
        return await withTaskGroup(of: DiscoveredRelay?.self) { group in
            for origin in origins {
                group.addTask { try? await DesktopRelayClient.shared.discover(at: origin) }
            }
            var candidates: [DiscoveredRelay] = []
            for await result in group {
                if let result { candidates.append(result) }
            }
            return candidates.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        }
    }

    static func origins(from data: Data) throws -> [URL] {
        let status = try JSONDecoder().decode(TailnetStatus.self, from: data)
        guard status.BackendState == "Running", let selfNode = status.Self, let owner = selfNode.UserID, owner > 0,
              let localName = hostname(selfNode.DNSName), let dot = localName.firstIndex(of: ".")
        else {
            throw DesktopRelayError.tailscaleUnavailable
        }
        let suffix = localName[dot...]
        let peers = status.Peer?.values.filter { $0.UserID == owner && $0.Online == true } ?? []
        let hosts = Set(([selfNode] + peers).compactMap { hostname($0.DNSName) }.filter { $0.hasSuffix(suffix) })
        return hosts.sorted().compactMap { host in
            var origin = URLComponents()
            origin.scheme = "https"
            origin.host = host
            origin.port = 8443
            return origin.url
        }
    }

    static func findPhones() async throws -> [String] {
        let routes = try await DesktopPhoneRoutes.shared.get()
        return await withTaskGroup(of: String?.self) { group in
            for peer in routes.phones where peer.online {
                group.addTask {
                    guard let data = try? await DesktopPhoneRequest.get("/health", peer: peer.address, source: routes.source),
                          data.status == 200, let identity = try? JSONDecoder().decode(PhoneIdentity.self, from: data.body),
                          identity.service == "nora-phone" else { return nil }
                    return peer.name
                }
            }
            var phones: [String] = []
            for await name in group {
                if let name { phones.append(name) }
            }
            return phones.sorted()
        }
    }

    static func phoneRoutes(from data: Data) throws -> DesktopPhoneRoutes.Routes {
        let status = try JSONDecoder().decode(TailnetStatus.self, from: data)
        guard status.BackendState == "Running", let local = status.Self, let owner = local.UserID, owner > 0,
              let address = local.TailscaleIPs?.first(where: DesktopRelayEndpoint.isTailnetIPv4) else {
            throw DesktopRelayError.tailscaleUnavailable
        }
        let phones = (status.Peer ?? [:]).values.compactMap { node -> DesktopPhoneRoutes.Peer? in
            guard node.UserID == owner, node.OS?.lowercased() == "ios",
                  let address = node.TailscaleIPs?.first(where: DesktopRelayEndpoint.isTailnetIPv4) else { return nil }
            return .init(address: address, name: node.HostName ?? "iPhone", online: node.Online == true)
        }
        return .init(source: address, phones: phones)
    }

    static func localStatus() throws -> Data {
        let candidates = ["/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/usr/bin/tailscale",
                          "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
        for executable in candidates where FileManager.default.isExecutableFile(atPath: executable) {
            if let data = try? runStatus(executable) { return data }
        }
        throw DesktopRelayError.tailscaleUnavailable
    }

    private static func origins() throws -> [URL] {
        try origins(from: localStatus())
    }

    private static func runStatus(_ executable: String) throws -> Data {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["status", "--json"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        try output.fileHandleForWriting.close()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if process.isRunning { process.terminate() }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw DesktopRelayError.tailscaleUnavailable }
        return data
    }

    private static func hostname(_ raw: String?) -> String? {
        guard let host = raw?.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased(),
              host.hasSuffix(".ts.net"), host.count <= 253 else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 4, labels.allSatisfy({ label in
            guard label.count <= 63, let first = label.first, let last = label.last, first != "-", last != "-" else { return false }
            return label.allSatisfy { "abcdefghijklmnopqrstuvwxyz0123456789-".contains($0) }
        }) else { return nil }
        return host
    }

    private struct TailnetStatus: Decodable {
        let BackendState: String?
        let `Self`: Node?
        let Peer: [String: Node]?

        struct Node: Decodable {
            let DNSName: String?
            let UserID: UInt64?
            let Online: Bool?
            let OS: String?
            let HostName: String?
            let TailscaleIPs: [String]?
        }
    }

    private struct PhoneIdentity: Decodable { let service: String }
}

final nonisolated class DesktopRelayClient: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = DesktopRelayClient()

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.urlCache = nil
        return URLSession(configuration: config, delegate: shared, delegateQueue: nil)
    }()

    func discover(at origin: URL) async throws -> DiscoveredRelay? {
        var request = URLRequest(url: origin.appendingPathComponent("v1").appendingPathComponent("setup"), timeoutInterval: 3)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"role":"read"}"#.utf8)
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count <= 4096 else { return nil }
        let setup = try JSONDecoder().decode(DesktopRelaySetup.self, from: data)
        guard let endpoint = DesktopRelayEndpoint(setup.url), endpoint.url.host()?.lowercased() == origin.host()?.lowercased(),
              endpoint.url.port == origin.port, endpoint.url.path.isEmpty || endpoint.url.path == "/",
              !setup.readToken.isEmpty, !setup.readToken.contains(where: \.isWhitespace) else { return nil }
        return DiscoveredRelay(origin: origin, setup: setup)
    }

    func fetch(_ path: String, endpoint: DesktopRelayEndpoint, token: String) async throws -> Data? {
        if endpoint.isPhone {
            guard ["live", "history"].contains(path), DesktopRelayEndpoint.isPhoneToken(token),
                  let address = endpoint.url.host() else { throw DesktopRelayError.invalidPhoneLink }
            let routes = try await DesktopPhoneRoutes.shared.get()
            guard routes.phones.contains(where: { $0.address == address }) else {
                throw DesktopRelayError.phoneNotOnTailnet
            }
            let response = try await DesktopPhoneRequest.get("/v1/\(path)", peer: address, source: routes.source, token: token)
            if [401, 403].contains(response.status) { throw DesktopRelayError.phoneUnauthorized }
            return try Self.payload(status: response.status, data: response.body)
        }
        var request = URLRequest(url: endpoint.url.appendingPathComponent("v1").appendingPathComponent(path))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return try Self.payload(status: http.statusCode, data: data)
    }

    private static func payload(status: Int, data: Data) throws -> Data? {
        switch status {
        case 200: return data
        case 404: return nil
        case 401, 403: throw DesktopRelayError.unauthorized
        default: throw DesktopRelayError.http(status)
        }
    }

    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void)
    {
        completionHandler(nil)
    }
}

nonisolated enum DesktopRelayError: LocalizedError {
    case unauthorized, http(Int), setupFile, tailscaleUnavailable, invalidPhoneLink, phoneNotOnTailnet, phoneUnauthorized

    var errorDescription: String? {
        switch self {
        case .unauthorized: "The relay rejected this Mac’s read token. Reconnect to the relay in Settings."
        case .http: "Your iPhone's relay isn't responding right now."
        case .setupFile: "The relay settings file must be private to your Mac account."
        case .tailscaleUnavailable: "Turn on Tailscale on this Mac, then try again."
        case .invalidPhoneLink: "Paste the pairing link from Nora on your iPhone."
        case .phoneNotOnTailnet: "This iPhone isn’t on your Tailscale account. Check Tailscale on both devices."
        case .phoneUnauthorized: "This pairing link no longer works. Copy a new link from Nora on your iPhone."
        }
    }
}
