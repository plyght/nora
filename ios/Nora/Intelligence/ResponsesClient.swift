import Foundation

/// Streams one POST /v1/responses as `ResponsesEvent`s. Bytes are read and parsed
/// off the main actor; the stream ends after the first terminal event
/// (`response.completed` is the only success). Cancelling the consumer cancels the
/// request.
nonisolated enum ResponsesClient {
    static func events(for request: URLRequest) -> AsyncThrowingStream<ResponsesEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var body = Data()
                        for try await byte in bytes {
                            body.append(byte)
                            if body.count > 65_536 { break }
                        }
                        throw ResponsesError.http(status: status, body: body)
                    }
                    var lines = SSELineBuffer()
                    var parser = SSEParser()
                    var ended = false
                    for try await byte in bytes {
                        guard let line = lines.append(byte), let message = parser.feed(line),
                              let event = ResponsesEvent(message) else { continue }
                        continuation.yield(event)
                        if event.isTerminal { ended = true; break }
                    }
                    if !ended {
                        if let line = lines.finish() { _ = parser.feed(line) }
                        if let message = parser.finish(), let event = ResponsesEvent(message) {
                            continuation.yield(event)
                        }
                    }
                    continuation.finish()
                } catch let error as URLError {
                    let mapped: any Error = error.code == .cancelled
                        ? CancellationError() : ResponsesError.offline(error.localizedDescription)
                    continuation.finish(throwing: mapped)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// GET /v1/models with the user's token. Returns the raw body for caching.
    static func models(accessToken: String, etag: String?) async throws -> (data: Data?, etag: String?, status: Int) {
        var request = URLRequest(url: ModelCatalog.modelsURL)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        request.timeoutInterval = 30
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) }
        catch { throw ResponsesError.offline(error.localizedDescription) }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 304 { return (nil, etag, status) }
        guard status == 200 else { throw ResponsesError.http(status: status, body: data) }
        return (data, http?.value(forHTTPHeaderField: "ETag"), status)
    }
}
