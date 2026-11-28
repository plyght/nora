import AppKit
import Foundation
import SwiftUI

enum DesktopMCP {
    private static let marker = DesktopPaths.directory.appendingPathComponent("local-mcp.enabled")

    static var enabled: Bool {
        guard let values = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let attributes = try? FileManager.default.attributesOfItem(atPath: marker.path),
              let permissions = attributes[.posixPermissions] as? NSNumber else { return false }
        return permissions.intValue & 0o077 == 0
    }

    static func setEnabled(_ value: Bool) throws {
        let filesystem = FileManager.default
        if value {
            if enabled { return }
            try filesystem.createDirectory(at: DesktopPaths.directory, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
            try Data().write(to: marker, options: .atomic)
            do {
                try filesystem.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
            } catch {
                try? filesystem.removeItem(at: marker)
                throw error
            }
        } else {
            do { try filesystem.removeItem(at: marker) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {}
        }
    }

    static func clientConfiguration() throws -> String {
        guard let executable = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("nora-mcp"),
            FileManager.default.isExecutableFile(atPath: executable.path)
        else {
            throw SetupError.missingHelper
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "mcpServers": [
                "nora": [
                    "command": executable.path,
                    "args": ["--data-dir", DesktopPaths.directory.path],
                ],
            ],
        ], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        guard let configuration = String(data: data, encoding: .utf8) else { throw SetupError.invalidConfiguration }
        return configuration
    }

    private enum SetupError: LocalizedError {
        case missingHelper, invalidConfiguration

        var errorDescription: String? {
            switch self {
            case .missingHelper: "This copy of Nora is missing its Local MCP helper. Reinstall Nora to use it."
            case .invalidConfiguration: "Nora couldn't prepare the app setup."
            }
        }
    }
}

@MainActor
struct DesktopMCPSettings: View {
    @State private var enabled = DesktopMCP.enabled
    @State private var copied = false
    @State private var error: String?

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { enabled }, set: { setEnabled($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Local MCP")
                    Text("Lets AI apps on this Mac read your Nora history. Read-only.")
                        .font(NoraFont.caption)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            if enabled {
                HStack {
                    Spacer()
                    Button(copied ? "Copied" : "Copy app setup", action: copyConfiguration)
                }
            }
            if let error { Text(error).font(NoraFont.caption).foregroundStyle(Palette.textSecondary) }
        }
        .onAppear { enabled = DesktopMCP.enabled }
    }

    private func setEnabled(_ value: Bool) {
        copied = false
        error = nil
        do { try DesktopMCP.setEnabled(value) }
        catch { self.error = error.localizedDescription }
        enabled = DesktopMCP.enabled
    }

    private func copyConfiguration() {
        do {
            let configuration = try DesktopMCP.clientConfiguration()
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(configuration, forType: .string)
            error = copied ? nil : "Nora couldn't copy the app setup."
        } catch {
            self.error = error.localizedDescription
        }
    }
}
