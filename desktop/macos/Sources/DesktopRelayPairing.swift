import AppKit
import CoreImage
import Darwin
import Foundation
import SwiftUI

/// The pairing code of a relay running on this Mac (desktop/relay/nora_relay.py),
/// read from its private `pairing.json`, the same file desktop/core's
/// `relay_pairing` reads. The relay's data folder is `$NORA_RELAY_DATA`, or
/// `~/.nora-relay` by default.
nonisolated struct DesktopRelayPairing: Equatable {
    /// "ABCD-EFGH" while waiting for the iPhone; nil once it has paired.
    let code: String?
    /// `nora-relay://pair?endpoint=…&ipv4=…&code=…`, shown as a QR code.
    let qrPayload: String?
    /// "1A2B-3C4D": the iPhone shows the same after pairing.
    let fingerprint: String
    let expires: Date
    let paired: Bool

    static var directory: URL {
        if let custom = ProcessInfo.processInfo.environment["NORA_RELAY_DATA"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nora-relay", isDirectory: true)
    }

    private static let alphabet = Set("ABCDEFGHJKMNPQRSTUVWXYZ23456789")

    private struct File: Decodable {
        let code: String?
        let uri: String?
        let fingerprint: String
        let until: Double
        let paired: Bool?
    }

    /// The open pairing window, or nil (no relay here, pairing closed, or a file
    /// that isn't a private regular file owned by this user).
    static func read(in directory: URL = directory, now: Date = .now) -> Self? {
        let path = directory.appendingPathComponent("pairing.json").path
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_uid == geteuid(), status.st_mode & S_IFMT == S_IFREG,
              status.st_mode & 0o077 == 0, (1 ... 4096).contains(status.st_size),
              let data = try? input.read(upToCount: 4097), data.count <= 4096,
              let file = try? JSONDecoder().decode(File.self, from: data),
              file.until.isFinite, Date(timeIntervalSince1970: file.until) > now,
              file.fingerprint.count == 8, file.fingerprint.allSatisfy(\.isHexDigit) else { return nil }
        let paired = file.paired ?? false
        var code: String?
        if !paired {
            guard let raw = file.code, raw.count == 8, raw.allSatisfy(alphabet.contains) else { return nil }
            code = String(raw.prefix(4)) + "-" + String(raw.dropFirst(4))
        }
        let fingerprint = file.fingerprint.uppercased()
        return Self(
            code: code,
            qrPayload: file.uri.flatMap { code != nil && $0.hasPrefix("nora-relay://pair?") && $0.count <= 512 ? $0 : nil },
            fingerprint: String(fingerprint.prefix(4)) + "-" + String(fingerprint.dropFirst(4)),
            expires: Date(timeIntervalSince1970: file.until),
            paired: paired
        )
    }

    /// A crisp QR code image for `payload` (CoreImage's generator, scaled up
    /// without smoothing).
    static func qrImage(_ payload: String, size: CGFloat) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage, output.extent.width > 0 else { return nil }
        let scale = (size / output.extent.width).rounded(.down)
        let scaled = output.transformed(by: CGAffineTransform(scaleX: max(scale, 1), y: max(scale, 1)))
        guard let image = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}


/// Settings section: "Pair your iPhone" with the code and a QR code, while the
/// relay on this Mac has pairing open. Settings polls `DesktopRelayPairing.read()`
/// and shows this only when it returns a window.
@MainActor
struct DesktopRelayPairingSection: View {
    let pairing: DesktopRelayPairing
    @State private var qr: NSImage?

    var body: some View {
        Section {
            if let code = pairing.code {
                HStack(alignment: .center, spacing: 16) {
                    if let qr {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 132, height: 132)
                            .padding(8)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityLabel("Pairing QR code")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("In Nora on your iPhone, open Desktop and scan this code, or enter:")
                            .font(NoraFont.caption)
                            .foregroundStyle(Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(code)
                            .font(.system(size: 28, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Palette.textPrimary)
                            .textSelection(.enabled)
                            .accessibilityLabel("Pairing code \(code.map { String($0) }.joined(separator: " "))")
                        Text("Works once. Pairing closes \(pairing.expires.formatted(.relative(presentation: .named))).")
                            .font(NoraFont.caption)
                            .foregroundStyle(Palette.textSecondary)
                    }
                }
                .padding(.vertical, 4)
            } else {
                Text("Your iPhone is paired.").foregroundStyle(Palette.textPrimary)
            }
            LabeledContent("Relay fingerprint") {
                Text(pairing.fingerprint)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }
        } header: {
            Text("Pair your iPhone")
        } footer: {
            Text("After pairing, your iPhone shows the same fingerprint.")
                .font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
        }
        .task(id: pairing.qrPayload) {
            qr = pairing.qrPayload.flatMap { DesktopRelayPairing.qrImage($0, size: 264) }
        }
    }
}
