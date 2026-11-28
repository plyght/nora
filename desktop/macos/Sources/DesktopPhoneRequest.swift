import Foundation
import Network

actor DesktopPhoneRoutes {
    static let shared = DesktopPhoneRoutes()

    struct Peer: Sendable {
        let address: String
        let name: String
        let online: Bool
    }

    struct Routes: Sendable {
        let source: String
        let phones: [Peer]
    }

    private let clock = ContinuousClock()
    private var cached: (Routes, ContinuousClock.Instant)?
    private var loading: Task<Routes, Error>?

    func get() async throws -> Routes {
        if let cached, cached.1 > clock.now { return cached.0 }
        if let loading { return try await loading.value }
        let task = Task.detached(priority: .utility) {
            try DesktopRelayDiscovery.phoneRoutes(from: DesktopRelayDiscovery.localStatus())
        }
        loading = task
        defer { loading = nil }
        let routes = try await task.value
        cached = (routes, clock.now.advanced(by: .seconds(10)))
        return routes
    }
}

private nonisolated struct DesktopPhoneResponseHeader {
    static let maxBytes = 8192
    static let delimiter = Data("\r\n\r\n".utf8)

    let length: Int
    let status: Int

    init?(data: Data, limit: Int) {
        guard let text = String(data: data, encoding: .ascii) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let statusLine = lines.first?.split(separator: " ") ?? []
        guard statusLine.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(statusLine[0]),
              let status = Int(statusLine[1]), (200...599).contains(status) else { return nil }
        var length: Int?
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { return nil }
            let key = line[..<separator].lowercased()
            if key == "transfer-encoding" { return nil }
            if key == "content-length" {
                guard length == nil,
                      let value = Int(line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)),
                      (0...limit).contains(value) else { return nil }
                length = value
            }
        }
        guard let length else { return nil }
        self.length = length
        self.status = status
    }
}

final nonisolated class DesktopPhoneRequest: @unchecked Sendable {
    struct Response: Sendable {
        let status: Int
        let body: Data
    }

    private let queue = DispatchQueue(label: "com.plyght.nora.phone-request")
    private let connection: NWConnection
    private let request: Data
    private let maximumBody: Int
    private var continuation: CheckedContinuation<Response, Error>?
    private var cancelled = false
    private var buffer = Data()
    private var header: DesktopPhoneResponseHeader?

    static func get(_ path: String, peer: String, source: String, token: String? = nil) async throws -> Response {
        let maximumBody: Int
        switch path {
        case "/health":
            guard token == nil else { throw DesktopRelayError.invalidPhoneLink }
            maximumBody = 1024
        case "/v1/live":
            guard let token, DesktopRelayEndpoint.isPhoneToken(token) else { throw DesktopRelayError.invalidPhoneLink }
            maximumBody = 4096
        case "/v1/history":
            guard let token, DesktopRelayEndpoint.isPhoneToken(token) else { throw DesktopRelayError.invalidPhoneLink }
            maximumBody = 32 * 1024 * 1024
        default:
            throw URLError(.unsupportedURL)
        }
        guard DesktopRelayEndpoint.isTailnetIPv4(peer), DesktopRelayEndpoint.isTailnetIPv4(source),
              let local = IPv4Address(source), let remote = IPv4Address(peer),
              let port = NWEndpoint.Port(rawValue: DesktopRelayEndpoint.phonePort) else {
            throw DesktopRelayError.tailscaleUnavailable
        }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .other
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: .any)
        let connection = NWConnection(host: .ipv4(remote), port: port, using: parameters)

        var lines = ["GET \(path) HTTP/1.1", "Host: \(peer):\(port.rawValue)", "Accept: application/json", "Connection: close"]
        if let token { lines.append("Authorization: Bearer \(token)") }
        let request = Self(connection: connection, request: Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8), maximumBody: maximumBody)
        return try await withTaskCancellationHandler {
            try await request.run(timeout: path == "/v1/history" ? 12 : 4)
        } onCancel: {
            request.queue.async {
                request.cancelled = true
                request.finish(.failure(CancellationError()))
            }
        }
    }

    private init(connection: NWConnection, request: Data, maximumBody: Int) {
        self.connection = connection
        self.request = request
        self.maximumBody = maximumBody
    }

    private func run(timeout: Double) async throws -> Response {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard !self.cancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                self.connection.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        guard self.connection.currentPath?.availableInterfaces.contains(where: {
                            $0.type == .other && $0.name.hasPrefix("utun")
                        }) == true else {
                            self.finish(.failure(DesktopRelayError.tailscaleUnavailable))
                            return
                        }
                        self.connection.send(content: self.request, completion: .contentProcessed { [weak self] error in
                            if let error { self?.finish(.failure(error)) }
                            else { self?.receive() }
                        })
                    case .waiting(let error), .failed(let error):
                        self.finish(.failure(error))
                    case .cancelled:
                        self.finish(.failure(CancellationError()))
                    default:
                        break
                    }
                }
                self.connection.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.finish(.failure(URLError(.timedOut)))
                }
            }
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self, self.continuation != nil else { return }
            if let error { self.finish(.failure(error)); return }
            if let data { self.buffer.append(data) }
            if self.header == nil {
                if let delimiter = self.buffer.range(of: DesktopPhoneResponseHeader.delimiter) {
                    guard delimiter.upperBound <= DesktopPhoneResponseHeader.maxBytes,
                          let header = DesktopPhoneResponseHeader(data: self.buffer.subdata(in: 0..<delimiter.lowerBound),
                                                                  limit: self.maximumBody) else {
                        self.finish(.failure(URLError(.badServerResponse)))
                        return
                    }
                    self.buffer.removeSubrange(0..<delimiter.upperBound)
                    self.header = header
                } else if self.buffer.count > DesktopPhoneResponseHeader.maxBytes {
                    self.finish(.failure(URLError(.badServerResponse)))
                    return
                }
            }
            if let header = self.header, self.buffer.count >= header.length {
                if self.buffer.count == header.length { self.finish(.success(.init(status: header.status, body: self.buffer))) }
                else { self.finish(.failure(URLError(.badServerResponse))) }
            } else if complete {
                self.finish(.failure(URLError(.badServerResponse)))
            } else {
                self.receive()
            }
        }
    }

    private func finish(_ result: Result<Response, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(with: result)
    }
}
