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
    let url: URL

    init?(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, let url = parts.url else { return nil }
        self.url = url
    }
}

nonisolated struct DesktopRelaySetup: Decodable {
    let url: String
    let readToken: String

    static let file = DesktopPaths.directory.appendingPathComponent("relay-setup.json")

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

    private static func origins() throws -> [URL] {
        let candidates = ["/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/usr/bin/tailscale",
                          "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
        for executable in candidates where FileManager.default.isExecutableFile(atPath: executable) {
            if let results = try? origins(from: runStatus(executable)), !results.isEmpty { return results }
        }
        throw DesktopRelayError.tailscaleUnavailable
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
        }
    }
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
        var request = URLRequest(url: endpoint.url.appendingPathComponent("v1").appendingPathComponent(path))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 200: return data
        case 404: return nil
        case 401, 403: throw DesktopRelayError.unauthorized
        default: throw DesktopRelayError.http(http.statusCode)
        }
    }

    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void)
    {
        completionHandler(nil)
    }
}

nonisolated enum DesktopRelayError: LocalizedError {
    case unauthorized, http(Int), setupFile, tailscaleUnavailable

    var errorDescription: String? {
        switch self {
        case .unauthorized: "The relay rejected the read token. Check it in Ring settings."
        case let .http(status): "The relay returned HTTP \(status)."
        case .setupFile: "Relay setup requires a private file owned by this Mac user."
        case .tailscaleUnavailable: "Open Tailscale and connect to your tailnet, then try again."
        }
    }
}
