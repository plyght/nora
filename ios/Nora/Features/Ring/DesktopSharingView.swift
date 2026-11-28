import Network
import SwiftUI
import UniformTypeIdentifiers

/// "Share with your desktop": sends live readings and synced history to Nora on the
/// user's own computer over their private Tailscale network. Plain-language status
/// up top; connection details stay tucked away unless someone asks for them.
struct DesktopSharingView: View {
    @Environment(AppModel.self) private var model
    @State private var browser: NWBrowser?
    @State private var discovered: [DesktopRelayCandidate] = []
    @State private var finding = true
    @State private var connecting = false
    @State private var importing = false
    @State private var showManual = false
    @State private var confirmStop = false
    @State private var endpoint = RelayPublisher.shared.configuration?.endpoint ?? ""
    @State private var token = ""
    @State private var ipv4 = RelayPublisher.shared.configuration?.ipv4 ?? ""
    @State private var error: String?

    private var relay: RelayPublisher { RelayPublisher.shared }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(headline).font(NoraFont.body.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                    Text(detail).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                if let error {
                    Text(error).font(NoraFont.caption).foregroundStyle(Palette.attention)
                }
            } footer: {
                Text("Shares live readings and synced history with Nora on your computer, over your private Tailscale network.")
            }
            .listRowBackground(Palette.surface)

            if relay.configuration == nil {
                setupSection
                manualSection
            } else {
                Section {
                    Button("Set up again") { relay.disable(); startDiscovery() }
                        .foregroundStyle(Palette.textPrimary)
                    Button("Stop sharing", role: .destructive) { confirmStop = true }
                }
                .listRowBackground(Palette.surface)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.canvas)
        .font(NoraFont.body)
        .navigationTitle("Desktop")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if relay.configuration == nil { startDiscovery() } }
        .onDisappear { browser?.cancel(); browser = nil }
        .confirmationDialog("Stop sharing with your desktop?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop sharing", role: .destructive) {
                relay.disable()
                startDiscovery()
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let file = try result.get()
                let access = file.startAccessingSecurityScopedResource()
                defer { if access { file.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: file, options: .mappedIfSafe)
                guard data.count < 8_192 else { return }
                connect(try JSONDecoder().decode(RelayPublisher.Configuration.self, from: data))
            } catch {
                self.error = "That setup file couldn't be read."
            }
        }
    }

    // MARK: Sections

    private var setupSection: some View {
        Section("Set up") {
            ForEach(discovered, id: \.self) { candidate in
                Button {
                    connectUsingTailscale(candidate.endpoint, ipv4: candidate.ipv4)
                } label: {
                    LabeledContent {
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                            .foregroundStyle(Palette.textTertiary)
                    } label: {
                        Label(Self.displayName(candidate.endpoint), systemImage: "desktopcomputer")
                    }
                }
                .foregroundStyle(Palette.textPrimary)
                .disabled(connecting)
            }
            if connecting {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Connecting…").foregroundStyle(Palette.textSecondary)
                }
            } else if finding && discovered.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for your desktop…").foregroundStyle(Palette.textSecondary)
                }
            } else if discovered.isEmpty {
                Button("Look again") { startDiscovery() }
                    .foregroundStyle(Palette.textPrimary)
            }
        }
        .listRowBackground(Palette.surface)
    }

    private var manualSection: some View {
        Section {
            DisclosureGroup("Enter details manually", isExpanded: $showManual) {
                TextField("Relay address (https://…ts.net:8443)", text: $endpoint)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Tailscale IP (optional)", text: $ipv4)
                    .keyboardType(.decimalPad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Connect") {
                    connectUsingTailscale(endpoint.trimmingCharacters(in: .whitespacesAndNewlines), ipv4: givenIPv4)
                }
                .disabled(connecting || endpoint.isEmpty)
                SecureField("Access key (if your relay gave you one)", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !token.isEmpty {
                    Button("Connect with key") {
                        connect(.init(endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                                      token: token.trimmingCharacters(in: .whitespacesAndNewlines), ipv4: givenIPv4))
                    }
                    .disabled(endpoint.isEmpty)
                }
                Button("Import setup file") { importing = true }
            }
            .foregroundStyle(Palette.textPrimary)
        }
        .listRowBackground(Palette.surface)
    }

    // MARK: Status copy

    private var host: String? {
        relay.configuration?.url?.host.map { Self.displayName("https://" + $0) }
    }

    private var headline: String {
        guard relay.configuration != nil else { return "Not set up" }
        let name = host ?? "your desktop"
        switch relay.status {
        case "Publishing": return "Sharing with \(name)"
        case "Relay is unavailable": return "Can't reach \(name)"
        case "Check the publishing token": return "\(name) needs setting up again"
        default: return "Connected to \(name)"
        }
    }

    private var detail: String {
        guard relay.configuration != nil else {
            return "Open Nora on your computer, then pick it below."
        }
        switch relay.status {
        case "Publishing": return "Live readings and history are up to date."
        case "Relay is unavailable": return "Check that Tailscale is on, here and on your computer."
        case "Check the publishing token": return "Your computer didn't accept this iPhone. Set it up again."
        default: return "Sharing starts with your next reading."
        }
    }

    /// "https://nora-relay.tailnet-1234.ts.net:8443" → "nora-relay.tailnet-1234".
    static func displayName(_ endpoint: String) -> String {
        let host = URL(string: endpoint)?.host ?? endpoint
        return host.hasSuffix(".ts.net") ? String(host.dropLast(".ts.net".count)) : host
    }

    // MARK: Actions

    private var givenIPv4: String? {
        let value = ipv4.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func startDiscovery() {
        browser?.cancel()
        finding = true
        let service = NWBrowser(for: .bonjourWithTXTRecord(type: "_nora-relay._tcp", domain: nil), using: .tcp)
        service.browseResultsChangedHandler = { results, _ in
            let addresses = results.compactMap { result -> DesktopRelayCandidate? in
                guard case .bonjour(let record) = result.metadata, let endpoint = record["endpoint"],
                      let address = RelayPublisher.Configuration(endpoint: endpoint, token: "").url,
                      address.port == 8443 else { return nil }
                let ip = record["ipv4"].flatMap { DirectRelayHTTPS.isTailnetIPv4($0) ? $0 : nil }
                return DesktopRelayCandidate(endpoint: address.absoluteString, ipv4: ip)
            }
            Task { @MainActor in
                discovered = Dictionary(grouping: addresses, by: \.endpoint).values
                    .compactMap { $0.first(where: { $0.ipv4 != nil }) ?? $0.first }
                    .sorted { $0.endpoint < $1.endpoint }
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

    private func connectUsingTailscale(_ address: String, ipv4: String?) {
        error = nil
        connecting = true
        Task {
            defer { connecting = false }
            do {
                connect(try await RelayPublisher.shared.discoverConfiguration(at: address, ipv4: ipv4))
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func connect(_ configuration: RelayPublisher.Configuration) {
        do {
            try RelayPublisher.shared.configure(configuration)
            error = nil
            token = ""
            showManual = false
            browser?.cancel()
            browser = nil
            Task { await model.refresh() }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private nonisolated struct DesktopRelayCandidate: Hashable, Sendable {
    let endpoint: String
    let ipv4: String?
}
