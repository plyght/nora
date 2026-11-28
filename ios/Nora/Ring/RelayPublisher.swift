import Foundation
import Network
import Observation
import Security
import SwiftUI
import UniformTypeIdentifiers

@Observable
final class RelayPublisher {
    static let shared = RelayPublisher()

    struct Configuration: Codable {
        let endpoint: String
        let token: String

        var url: URL? {
            guard let pieces = URLComponents(string: endpoint),
                  pieces.scheme == "https",
                  let host = pieces.host?.lowercased(), host.hasSuffix(".ts.net"),
                  pieces.user == nil, pieces.password == nil, pieces.query == nil, pieces.fragment == nil,
                  pieces.path.isEmpty || pieces.path == "/" else { return nil }
            return pieces.url
        }

        var valid: Bool {
            url != nil && token.count >= 32 && token.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }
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
    private var previousState: String?
    private var lastSend: Date = .distantPast
    private var retryAt: Date = .distantPast
    private var liveTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var pendingHistory: Data?
    private var pendingLive: LivePayload?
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

    func discoverConfiguration(at endpoint: String) async throws -> Configuration {
        guard let url = Configuration(endpoint: endpoint, token: "").url, url.port == 8443 else {
            throw RelayError.invalidConfiguration
        }
        var request = URLRequest(url: url.appendingPathComponent("v1").appendingPathComponent("setup"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"role":"publish"}"#.utf8)
        let (data, response) = try await network.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 8_192,
              let configuration = try? JSONDecoder().decode(Configuration.self, from: data),
              configuration.valid,
              configuration.url?.host?.lowercased() == url.host?.lowercased(),
              configuration.url?.port == url.port else {
            throw RelayError.setupRejected
        }
        return configuration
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
        guard configuration != nil else { return }
        pendingLive = LivePayload(bpm: bpm, hrv: hrv, stress: stress,
                                  updatedAtMs: Self.milliseconds(date ?? .now), state: state)
        sendPendingLiveIfPossible()
        sendPendingHistoryIfPossible()
    }

    private func sendPendingLiveIfPossible() {
        guard let configuration, let payload = pendingLive, Date.now >= retryAt, liveTask == nil,
              payload.state != previousState || Date.now.timeIntervalSince(lastSend) >= 1,
              let data = try? JSONEncoder().encode(payload) else { return }
        pendingLive = nil
        previousState = payload.state
        lastSend = .now
        liveTask = Task {
            await send(data, kind: "live", configuration: configuration)
            guard !Task.isCancelled else { return }
            liveTask = nil
            sendPendingLiveIfPossible()
        }
    }

    func offerHistory(summary: Data, hourlyHR: Data, days: [DayRecord]) {
        guard configuration != nil,
              var summaryObject = (try? JSONSerialization.jsonObject(with: summary)) as? [String: Any],
              !(summaryObject["error"] is String),
              let hourly = (try? JSONSerialization.jsonObject(with: hourlyHR)) as? [String: Any] else { return }
        if var device = summaryObject["device"] as? [String: Any] {
            device.removeValue(forKey: "serial")
            summaryObject["device"] = device
        }
        let scores = Dictionary(uniqueKeysWithValues: days.map { day in
            (day.id, ["readiness": day.readiness, "sleep": day.sleepScore, "activity": day.activityScore])
        })
        if let encoded = try? JSONEncoder().encode(scores),
           let scoreObject = try? JSONSerialization.jsonObject(with: encoded) {
            summaryObject["nora_scores"] = scoreObject
        }
        pendingHistory = try? JSONSerialization.data(withJSONObject: [
            "summary": summaryObject, "hourlyHR": hourly, "updatedAtMs": Self.milliseconds(.now),
        ])
        sendPendingHistoryIfPossible()
    }

    private func sendPendingHistoryIfPossible() {
        guard let configuration, let data = pendingHistory, historyTask == nil, Date.now >= retryAt else { return }
        pendingHistory = nil
        historyTask = Task {
            let sent = await send(data, kind: "history", configuration: configuration)
            guard !Task.isCancelled else { return }
            historyTask = nil
            if !sent, pendingHistory == nil { pendingHistory = data }
            if sent { sendPendingHistoryIfPossible() }
        }
    }

    @discardableResult
    private func send(_ body: Data, kind: String, configuration: Configuration) async -> Bool {
        guard let url = configuration.url else { return false }
        var request = URLRequest(url: url.appendingPathComponent("v1").appendingPathComponent(kind))
        request.httpMethod = "PUT"
        request.setValue("Bearer " + configuration.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (_, response) = try await network.data(for: request)
            guard !Task.isCancelled else { return false }
            guard let response = response as? HTTPURLResponse, response.statusCode == 204 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                RingTrace.record("Desktop relay publish rejected status=\(code)")
                status = code == 401 ? "Check the publishing token" : "Relay is unavailable"
                retryAt = .now.addingTimeInterval(15)
                return false
            }
            if status != "Publishing" || kind == "history" {
                RingTrace.record("Desktop relay published \(kind)")
            }
            status = "Publishing"
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            RingTrace.record("Desktop relay unavailable error=\(RingTrace.error(error))")
            retryAt = .now.addingTimeInterval(15)
            status = "Relay is unavailable"
            return false
        }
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
        retryAt = .distantPast
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private enum RelayError: LocalizedError {
        case invalidConfiguration, setupRejected, storage

        var errorDescription: String? {
            switch self {
            case .invalidConfiguration: "Enter a Tailscale HTTPS address and a valid publishing token."
            case .setupRejected: "The relay could not verify this Tailscale account. Check that Tailscale is connected."
            case .storage: "Could not save the publishing token to Keychain."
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

struct RelayPublisherView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    @State private var browser: NWBrowser?
    @State private var discovered: [String] = []
    @State private var finding = true
    @State private var connecting = false
    @State private var importing = false
    @State private var showAdvanced = false
    @State private var endpoint = RelayPublisher.shared.configuration?.endpoint ?? ""
    @State private var token = RelayPublisher.shared.configuration?.token ?? ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(discovered, id: \.self) { candidate in
                        Button("Set up on " + (URL(string: candidate)?.host ?? candidate)) {
                            connectUsingTailscale(candidate)
                        }
                        .disabled(connecting)
                    }
                    if connecting {
                        ProgressView("Connecting…")
                    } else if finding && discovered.isEmpty {
                        ProgressView("Looking for Nora relays…")
                    } else if discovered.isEmpty {
                        Button("Find nearby relays") { startDiscovery() }
                    }
                    Text(RelayPublisher.shared.status)
                    if let error { Text(error).foregroundStyle(.red) }
                } header: {
                    Text("Tailnet relay")
                } footer: {
                    Text("Share live readings and synced history with your desktop apps over Tailscale.")
                }
                DisclosureGroup("Advanced setup", isExpanded: $showAdvanced) {
                    TextField("HTTPS relay address", text: $endpoint)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Connect with Tailscale") {
                        connectUsingTailscale(endpoint.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    .disabled(connecting || endpoint.isEmpty)
                    Button("Import setup file") { importing = true }
                    SecureField("Publishing token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Connect") {
                        connect(.init(endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                                      token: token.trimmingCharacters(in: .whitespacesAndNewlines)))
                    }
                }
                if RelayPublisher.shared.configuration != nil {
                    Button("Disable relay", role: .destructive) { RelayPublisher.shared.disable(); dismiss() }
                }
            }
            .navigationTitle("Desktop relay")
            .onAppear { startDiscovery() }
            .onDisappear { browser?.cancel() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                do {
                    let file = try result.get()
                    let access = file.startAccessingSecurityScopedResource()
                    defer { if access { file.stopAccessingSecurityScopedResource() } }
                    let data = try Data(contentsOf: file, options: .mappedIfSafe)
                    guard data.count < 8_192 else { return }
                    let configuration = try JSONDecoder().decode(RelayPublisher.Configuration.self, from: data)
                    connect(configuration)
                } catch {
                    self.error = "Could not read the relay setup file."
                }
            }
        }
    }

    private func startDiscovery() {
        browser?.cancel()
        finding = true
        let service = NWBrowser(for: .bonjourWithTXTRecord(type: "_nora-relay._tcp", domain: nil), using: .tcp)
        service.browseResultsChangedHandler = { results, _ in
            let addresses = results.compactMap { result -> String? in
                guard case .bonjour(let record) = result.metadata, let endpoint = record["endpoint"],
                      let address = RelayPublisher.Configuration(endpoint: endpoint, token: "").url,
                      address.port == 8443 else { return nil }
                return address.absoluteString
            }
            Task { @MainActor in
                discovered = Set(addresses).sorted()
                if !discovered.isEmpty { finding = false }
            }
        }
        service.start(queue: .main)
        browser = service
        Task {
            try? await Task.sleep(for: .seconds(5))
            if browser === service { finding = false }
        }
    }

    private func connectUsingTailscale(_ address: String) {
        error = nil
        connecting = true
        Task {
            defer { connecting = false }
            do {
                connect(try await RelayPublisher.shared.discoverConfiguration(at: address))
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func connect(_ configuration: RelayPublisher.Configuration) {
        do {
            try RelayPublisher.shared.configure(configuration)
            dismiss()
            Task { await model.refresh() }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
