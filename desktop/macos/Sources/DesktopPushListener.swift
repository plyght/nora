import Foundation
import Network

/// Receives what Nora on the iPhone pushes on every wake (live readings, synced
/// history), so the Mac stays current while the iPhone app is in the background,
/// when iOS won't let it answer polls. Listens only on this Mac's tailnet address,
/// accepts only the paired iPhone's address and pairing token, and caps sizes.
/// Polling continues alongside; a push only makes updates arrive sooner.
@MainActor
final class DesktopPushListener {
    static let port: UInt16 = 8744

    private var listener: NWListener?
    private var phone: String?
    private var token: String?
    private var onLive: ((Data) -> Void)?
    private var onHistory: ((Data) -> Void)?

    func start(phone: String, token: String, onLive: @escaping (Data) -> Void, onHistory: @escaping (Data) -> Void) {
        self.onLive = onLive
        self.onHistory = onHistory
        guard listener == nil || self.phone != phone || self.token != token else { return }
        stop()
        self.phone = phone
        self.token = token
        Task {
            guard let routes = try? await DesktopPhoneRoutes.shared.get(),
                  let local = IPv4Address(routes.source),
                  let port = NWEndpoint.Port(rawValue: Self.port) else { return }
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .other
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: port)
            guard self.phone == phone, let listener = try? NWListener(using: parameters) else { return }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed = state { Task { @MainActor in self?.stop() } }
            }
            listener.start(queue: .main)
            self.listener = listener
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        phone = nil
        token = nil
    }

    private func accept(_ connection: NWConnection) {
        guard case .hostPort(let host, _) = connection.endpoint, case .ipv4(let address) = host,
              address.debugDescription == phone, let token else {
            connection.cancel()
            return
        }
        connection.start(queue: .main)
        DesktopPushRequest(connection: connection, token: token) { [weak self] path, body in
            switch path {
            case "/v1/live": self?.onLive?(body)
            case "/v1/history": self?.onHistory?(body)
            default: break
            }
        }.read()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { connection.cancel() }
    }
}

/// One pushed POST: header, then exactly Content-Length bytes.
private final class DesktopPushRequest {
    private let connection: NWConnection
    private let token: String
    private let deliver: (String, Data) -> Void
    private var buffer = Data()
    private var path: String?
    private var length: Int?

    init(connection: NWConnection, token: String, deliver: @escaping (String, Data) -> Void) {
        self.connection = connection
        self.token = token
        self.deliver = deliver
    }

    func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [self] data, _, complete, error in
            if let data { buffer.append(data) }
            if path == nil, let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                guard end.lowerBound <= 8192, parseHeader(buffer.subdata(in: 0..<end.lowerBound)) else {
                    return respond("401 Unauthorized")
                }
                buffer.removeSubrange(0..<end.upperBound)
            } else if path == nil, buffer.count > 8192 {
                return respond("400 Bad Request")
            }
            if let path, let length, buffer.count >= length {
                deliver(path, buffer.prefix(length))
                return respond("204 No Content")
            }
            if complete || error != nil { connection.cancel(); return }
            read()
        }
    }

    private func parseHeader(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let lines = text.components(separatedBy: "\r\n")
        let request = lines.first?.split(separator: " ") ?? []
        guard request.count == 3, request[0] == "POST",
              ["/v1/live", "/v1/history"].contains(String(request[1])) else { return false }
        var authorized = false
        var length: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "authorization" {
                let expected = "Bearer " + token
                authorized = value.utf8.count == expected.utf8.count
                    && zip(value.utf8, expected.utf8).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0
            } else if key == "content-length" {
                length = Int(value)
            }
        }
        let limit = request[1] == "/v1/live" ? 4096 : 32 * 1024 * 1024
        guard authorized, let length, (0...limit).contains(length) else { return false }
        self.path = String(request[1])
        self.length = length
        return true
    }

    private func respond(_ status: String) {
        let reply = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { [connection] _ in connection.cancel() })
    }
}
