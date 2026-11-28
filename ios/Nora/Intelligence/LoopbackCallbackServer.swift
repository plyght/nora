import Foundation
import Network

/// The `http://127.0.0.1:<port>/auth/callback` end of Sign in with ChatGPT. The flow
/// only allows a loopback redirect (no custom scheme), so while the sign-in sheet
/// is up Nora listens on the loopback interface itself and catches the browser's
/// redirect. Only local connections are accepted; anything but GET /auth/callback
/// gets a 404. All state lives on one serial queue.
nonisolated final class LoopbackCallbackServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.plyght.nora.intelligence.loopback")
    private var listener: NWListener?
    private var waiter: CheckedContinuation<String, any Error>?
    private var received: String?
    private var stopped = false

    private final class Once: @unchecked Sendable { var done = false }

    /// Binds 127.0.0.1 on `preferredPort`, or any free port if that one is taken
    /// (only the port may vary in the redirect URI). Returns the bound port.
    func start(preferredPort: UInt16 = OpenAIAuth.defaultPort) async throws -> UInt16 {
        if let port = NWEndpoint.Port(rawValue: preferredPort), let bound = try? await bind(port) {
            return bound
        }
        return try await bind(.any)
    }

    private func bind(_ port: NWEndpoint.Port) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: port)
        let once = Once()
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard !once.done else { return }
                    once.done = true
                    continuation.resume(returning: self?.listener?.port?.rawValue ?? 0)
                case .failed(let error), .waiting(let error):
                    self?.listener?.cancel()
                    guard !once.done else { return }
                    once.done = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            queue.sync { self.listener = listener }
            listener.start(queue: queue)
        }
    }

    /// The callback's request target ("/auth/callback?code=…"), once the browser arrives.
    func waitForCallback() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let received = self.received { continuation.resume(returning: received) }
                    else if self.stopped { continuation.resume(throwing: CancellationError()) }
                    else { self.waiter = continuation }
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.listener?.cancel()
            self.listener = nil
            self.waiter?.resume(throwing: CancellationError())
            self.waiter = nil
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let target = LoopbackHTTP.requestTarget(buffer) {
                self.respond(connection, target: target)
            } else if error != nil || complete || buffer.count > 16_384 {
                connection.cancel()
            } else {
                self.read(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, target: String) {
        let isCallback = LoopbackHTTP.isCallback(target)
        let reply = isCallback
            ? LoopbackHTTP.response(body: LoopbackHTTP.donePage)
            : LoopbackHTTP.response(status: "404 Not Found", body: "")
        connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
        guard isCallback, received == nil else { return }
        received = target
        waiter?.resume(returning: target)
        waiter = nil
    }
}
