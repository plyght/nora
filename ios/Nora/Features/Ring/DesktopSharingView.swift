import Network
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// "Share with your desktop": sends live readings and synced history to Nora on the
/// user's own computer over their private Tailscale network. Plain-language status
/// up top; connection details stay tucked away unless someone asks for them.
///
/// Pairing needs the one-time code the desktop shows (typed, pasted or scanned as
/// a QR code). Bonjour only suggests relays: nothing is shared until the relay
/// proves it knows the code.
struct DesktopSharingView: View {
    @Environment(AppModel.self) private var model
    @State private var browser: NWBrowser?
    @State private var discovered: [RelayCandidate] = []
    @State private var finding = true
    @State private var connecting = false
    @State private var importing = false
    @State private var scanning = false
    @State private var showManual = false
    @State private var showExternal = RelayPublisher.shared.configuration != nil
    @State private var copiedPhoneLink = false
    @State private var confirmStop = false
    @State private var endpoint = RelayPublisher.shared.configuration?.endpoint ?? ""
    @State private var token = ""
    @State private var ipv4 = RelayPublisher.shared.configuration?.ipv4 ?? ""
    /// The relay being paired with, once picked; the code entry shows for it.
    @State private var target: PairingTarget?
    @State private var code = ""
    @State private var error: String?
    @FocusState private var codeFocused: Bool

    private struct PairingTarget: Equatable {
        let endpoint: String
        let ipv4: String?
    }

    private var relay: RelayPublisher { RelayPublisher.shared }
    private var phoneRelay: PhoneRelayHost { PhoneRelayHost.shared }

    var body: some View {
        List {
            phoneSection
            Toggle("Use a separate relay", isOn: $showExternal)
                .listRowBackground(Palette.surface)
            if showExternal { externalRelaySections }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.canvas)
        .font(NoraFont.body)
        .navigationTitle("Desktop")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if showExternal && relay.configuration == nil { startDiscovery() } }
        .onChange(of: showExternal) { _, enabled in
            if enabled, relay.configuration == nil { startDiscovery() }
            if !enabled { browser?.cancel(); browser = nil }
        }
        .onDisappear { browser?.cancel(); browser = nil }
        .confirmationDialog("Stop sharing with your desktop?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop sharing", role: .destructive) {
                relay.disable()
                if showExternal { startDiscovery() }
            }
        }
        .sheet(isPresented: $scanning) { scannerSheet }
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

    private var phoneSection: some View {
        Section {
            if let link = phoneRelay.pairingLink {
                Button(copiedPhoneLink ? "Pairing link copied" : "Copy pairing link") {
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: link]],
                                                  options: [.expirationDate: Date.now.addingTimeInterval(600)])
                    copiedPhoneLink = true
                }
                Button("Stop sharing from iPhone", role: .destructive) {
                    phoneRelay.stop()
                    copiedPhoneLink = false
                }
            } else {
                if let problem = phoneRelay.problem {
                    Text(problem).foregroundStyle(Palette.attention)
                }
                if !phoneRelay.isEnabled || phoneRelay.problem != nil {
                    Button(phoneRelay.isEnabled ? "Retry sharing" : "Start sharing from iPhone") {
                        phoneRelay.start()
                        if phoneRelay.isEnabled { model.prepareDesktopSharing() }
                    }
                    .disabled(model.mode != .ring)
                } else {
                    ProgressView("Starting sharing…")
                }
                if phoneRelay.isEnabled {
                    Button("Stop sharing from iPhone", role: .destructive) { phoneRelay.stop() }
                }
            }
        } header: {
            Text("Share from this iPhone")
        } footer: {
            Text(phoneRelay.pairingLink == nil
                 ? "Your ring stays paired to this iPhone. Turn on Tailscale on both devices. Desktops read from Nora whenever it is open or the ring wakes it in the background."
                 : "Paste the pairing link into Nora on your Mac or Linux device. Share the link only with devices you trust.")
        }
        .listRowBackground(Palette.surface)
        .onChange(of: phoneRelay.pairingLink) { _, _ in copiedPhoneLink = false }
    }

    @ViewBuilder
    private var externalRelaySections: some View {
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

        if let configuration = relay.configuration {
            Section {
                LabeledContent("Relay fingerprint") {
                    Text(configuration.fingerprint)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(Palette.textPrimary)
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
                Button("Set up again") {
                    relay.disable()
                    target = nil
                    startDiscovery()
                }
                .foregroundStyle(Palette.textPrimary)
                Button("Stop sharing", role: .destructive) { confirmStop = true }
            } footer: {
                Text("This should match the fingerprint your desktop showed when you paired.")
            }
            .listRowBackground(Palette.surface)
        } else if let target {
            pairSection(target)
        } else {
            setupSection
            manualSection
        }
    }

    // MARK: Sections

    private var setupSection: some View {
        Section("Set up") {
            if PairingCodeScanner.isAvailable {
                Button {
                    error = nil
                    scanning = true
                } label: {
                    Label("Scan pairing code", systemImage: "qrcode.viewfinder")
                }
                .foregroundStyle(Palette.textPrimary)
            }
            ForEach(discovered, id: \.self) { candidate in
                Button {
                    choose(PairingTarget(endpoint: candidate.endpoint, ipv4: candidate.ipv4))
                } label: {
                    LabeledContent {
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                            .foregroundStyle(Palette.textTertiary)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(Self.displayName(candidate.endpoint), systemImage: "desktopcomputer")
                            Text(candidate.displayHost)
                                .font(.footnote)
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                }
                .foregroundStyle(Palette.textPrimary)
            }
            if finding && discovered.isEmpty {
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

    private func pairSection(_ target: PairingTarget) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Enter the pairing code")
                    .font(NoraFont.body.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                Text("\(Self.displayName(target.endpoint)) shows it while pairing is open.")
                    .font(NoraFont.caption)
                    .foregroundStyle(Palette.textSecondary)
            }
            .padding(.vertical, 2)
            TextField("ABCD-EFGH", text: $code)
                .font(.system(.title2, design: .monospaced).weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .submitLabel(.go)
                .focused($codeFocused)
                .disabled(connecting)
                .onSubmit(pair)
                .onChange(of: code) { _, value in codeChanged(value) }
                .accessibilityLabel("Pairing code")
            if connecting {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Pairing…").foregroundStyle(Palette.textSecondary)
                }
            } else {
                Button("Pair", action: pair)
                    .disabled(PairingCode.normalize(code) == nil)
                    .foregroundStyle(Palette.textPrimary)
                if PairingCodeScanner.isAvailable {
                    Button {
                        error = nil
                        scanning = true
                    } label: {
                        Label("Scan the QR code instead", systemImage: "qrcode.viewfinder")
                    }
                    .foregroundStyle(Palette.textPrimary)
                }
                Button("Choose another desktop") {
                    self.target = nil
                    code = ""
                    error = nil
                }
                .foregroundStyle(Palette.textSecondary)
            }
        } footer: {
            Text("Nothing is shared until the code matches the one on \(URL(string: target.endpoint)?.host ?? "your desktop").")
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
                Button("Continue") { chooseManual() }
                    .disabled(endpoint.isEmpty)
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

    private var scannerSheet: some View {
        NavigationStack {
            PairingCodeScanner { link in
                scanning = false
                use(link)
            }
            .ignoresSafeArea()
            .navigationTitle("Scan pairing code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { scanning = false }
                }
            }
        }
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
            return "Start pairing on your computer, then scan its code or pick it below."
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
            // Only relays at a Tailnet address on *.ts.net:8443 qualify; setup then
            // connects straight to that address, never by public name.
            let addresses = results.compactMap { result -> RelayCandidate? in
                guard case .bonjour(let record) = result.metadata else { return nil }
                return RelayCandidate(endpoint: record["endpoint"], ipv4: record["ipv4"])
            }
            Task { @MainActor in
                discovered = Dictionary(grouping: addresses, by: \.endpoint).values
                    .compactMap(\.first)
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

    private func choose(_ relay: PairingTarget) {
        error = nil
        code = ""
        target = relay
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            codeFocused = true
        }
    }

    private func chooseManual() {
        let address = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = RelayPublisher.Configuration(endpoint: address, token: "").url, url.port == 8443 else {
            error = "Enter the relay address, like https://name.ts.net:8443."
            return
        }
        guard givenIPv4.map(DirectRelayHTTPS.isTailnetIPv4) ?? true else {
            error = "The Tailscale IP should start with 100."
            return
        }
        choose(PairingTarget(endpoint: url.absoluteString, ipv4: givenIPv4))
    }

    /// Typing and pasting: keeps the code uppercase as ABCD-EFGH. A pasted
    /// nora-relay:// link is used as if it had been scanned.
    private func codeChanged(_ value: String) {
        if value.contains("://"), let link = RelayPairingLink(value) {
            use(link)
            return
        }
        let formatted = PairingCode.formatted(value)
        if formatted != value { code = formatted }
    }

    private func use(_ link: RelayPairingLink) {
        error = nil
        target = PairingTarget(endpoint: link.endpoint, ipv4: link.ipv4)
        code = PairingCode.formatted(link.code)
        pair()
    }

    private func pair() {
        guard let target, !connecting else { return }
        guard PairingCode.normalize(code) != nil else {
            error = "Enter the 8-character code shown on your desktop."
            return
        }
        error = nil
        connecting = true
        codeFocused = false
        let code = code
        Task {
            defer { connecting = false }
            do {
                connect(try await RelayPublisher.shared.discoverConfiguration(at: target.endpoint, ipv4: target.ipv4,
                                                                              code: code))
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
            code = ""
            target = nil
            showManual = false
            browser?.cancel()
            browser = nil
            Task { await model.refresh() }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
