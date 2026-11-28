import Foundation
import Observation
import SwiftUI

/// Checks GitHub Releases for a newer Nora (it's sideloaded, so there's no App
/// Store to do it). At most once a day; never blocks anything.
@Observable
final class UpdateChecker {
    struct Release: Equatable {
        let version: String
        let notes: String
        let pageURL: URL
    }

    static let repo = "plyght/nora"
    /// Stable URL of the AltStore/SideStore source published with each release.
    static let sourceURL = URL(string: "https://github.com/\(repo)/releases/latest/download/source.json")!

    private(set) var available: Release?
    private(set) var checking = false

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func checkIfDue() async {
        let last = UserDefaults.standard.object(forKey: "update.lastCheck") as? Date ?? .distantPast
        guard Date.now.timeIntervalSince(last) > 24 * 3600 else { return }
        await check()
    }

    func check() async {
        checking = true
        defer { checking = false }
        UserDefaults.standard.set(Date.now, forKey: "update.lastCheck")
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let page = (json["html_url"] as? String).flatMap(URL.init) else { return }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        if Self.isNewer(version, than: currentVersion) {
            available = Release(version: version, notes: json["body"] as? String ?? "", pageURL: page)
        } else {
            available = nil
        }
    }

    /// Numeric dotted-version compare: 0.10.0 > 0.9.3.
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// Opens the source in SideStore (or AltStore), which can then install updates.
    static var sideStoreURL: URL {
        var c = URLComponents(string: "sidestore://source")!
        c.queryItems = [URLQueryItem(name: "url", value: sourceURL.absoluteString)]
        return c.url!
    }
}

/// Ring settings card: Nora's version and, when there is one, the update.
struct AppUpdateCard: View {
    let checker: UpdateChecker
    @Environment(\.openURL) private var openURL

    var body: some View {
        Card(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(checker.available.map { "Nora \($0.version) is available" } ?? "Nora \(checker.currentVersion)")
                            .font(.body.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                        Text(checker.available == nil ? "You're on the latest version." : "You have \(checker.currentVersion).")
                            .font(.footnote).foregroundStyle(Palette.textSecondary)
                    }
                    Spacer()
                    if checker.available == nil {
                        Button(checker.checking ? "Checking…" : "Check") { Task { await checker.check() } }
                            .buttonStyle(.glass)
                            .disabled(checker.checking)
                    }
                }
                if let release = checker.available {
                    if !release.notes.isEmpty {
                        Text(release.notes)
                            .font(.footnote).foregroundStyle(Palette.textSecondary)
                            .lineLimit(5)
                    }
                    HStack(spacing: 10) {
                        Button("Update in SideStore") { openURL(UpdateChecker.sideStoreURL) }
                            .foregroundStyle(Palette.canvas)
                            .buttonStyle(.glassProminent)
                        Button("Release notes") { openURL(release.pageURL) }
                            .buttonStyle(.glass)
                    }
                }
            }
        }
    }
}

/// Ring firmware: read-only. Nora shows what's installed and how to update safely;
/// it does not flash firmware (see docs/updates.md for why).
struct FirmwareCard: View {
    let firmware: String?
    @State private var showHelp = false

    var body: some View {
        Card(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ring firmware").font(.body.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                        Text(firmware.map { "Version \($0)" } ?? "Read on next sync")
                            .font(.footnote.monospacedDigit()).foregroundStyle(Palette.textSecondary)
                    }
                    Spacer()
                    Button(showHelp ? "Hide" : "How to update") {
                        withAnimation(Motion.standard) { showHelp.toggle() }
                    }
                    .buttonStyle(.glass)
                }
                if showHelp {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Firmware updates come from Oura and are installed by its app. To update:")
                        Text("1. Open the Oura app and let it connect to your ring.")
                        Text("2. Install any update it offers, with the ring on its charger.")
                        Text("3. Come back to Nora. If it can't connect, use the key from that pairing in Ring settings.")
                    }
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .transition(.opacity)
                }
            }
        }
    }
}
