import CryptoKit
import Foundation

/// The one-time code the desktop relay shows while pairing is open (e.g. ABCD-EFGH).
/// Matches desktop/relay/nora_relay.py: 8 characters from an alphabet without 0/O
/// or 1/I/L.
nonisolated enum PairingCode {
    static let alphabet = Set("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
    static let length = 8

    /// Canonical form of what the user typed, pasted or scanned (uppercase, no
    /// separators or spaces), or nil unless it is a whole valid code.
    static func normalize(_ text: String) -> String? {
        let characters = text.uppercased().filter { $0 != "-" && !$0.isWhitespace }
        guard characters.count == length, characters.allSatisfy(alphabet.contains) else { return nil }
        return String(characters)
    }

    /// Display form while typing: uppercase, unknown characters dropped, a hyphen
    /// after the first four, at most eight characters.
    static func formatted(_ text: String) -> String {
        let characters = String(text.uppercased().filter(alphabet.contains).prefix(length))
        guard characters.count > 4 else { return characters }
        return String(characters.prefix(4)) + "-" + String(characters.dropFirst(4))
    }

    /// HMAC-SHA256 over the pairing transcript, keyed by the code; the same
    /// message as the relay's `pair_proof`.
    static func proof(code: String, side: String, host: String, clientNonce: String, serverNonce: String) -> String {
        let message = ["nora-pair-v1", side, host.lowercased(), clientNonce, serverNonce, "publish"]
            .joined(separator: "\n")
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(code.utf8)))
        return Data(mac).hex
    }

    /// 16 random bytes as 32 lowercase hex characters.
    static func nonce() -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0 ..< 16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).hex
    }

    static func isNonce(_ value: String) -> Bool { isHex(value, count: 32) }
    static func isProof(_ value: String) -> Bool { isHex(value, count: 64) }

    /// Compares two hex proofs without stopping at the first difference.
    static func matches(_ left: String, _ right: String) -> Bool {
        let left = Array(left.utf8), right = Array(right.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// First 8 hex of SHA-256 over the publish token, shown as "1A2B-3C4D". The
    /// relay prints the same value, so the user can check both match.
    static func fingerprint(token: String) -> String {
        let digest = Data(SHA256.hash(data: Data(("nora-relay-fingerprint\n" + token).utf8))).hex
        return (String(digest.prefix(4)) + "-" + String(digest.dropFirst(4).prefix(4))).uppercased()
    }

    private static func isHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }
}

/// What the desktop's QR code holds:
/// `nora-relay://pair?endpoint=https%3A%2F%2Fhost.ts.net%3A8443&ipv4=100.x.y.z&code=ABCDEFGH`.
/// The endpoint (and Tailnet IPv4, if present) get the same vetting as a Bonjour
/// advert or a hand-entered address.
nonisolated struct RelayPairingLink: Equatable, Sendable {
    let endpoint: String
    let ipv4: String?
    let code: String

    init?(_ text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "nora-relay", parts.host?.lowercased() == "pair",
              parts.path.isEmpty || parts.path == "/" else { return nil }
        var fields: [String: String] = [:]
        for item in parts.queryItems ?? [] {
            guard fields[item.name] == nil, let value = item.value else { return nil }
            fields[item.name] = value
        }
        guard let endpoint = fields["endpoint"], let code = fields["code"].flatMap(PairingCode.normalize),
              let url = RelayPublisher.Configuration(endpoint: endpoint, token: "").url, url.port == 8443 else {
            return nil
        }
        if let ipv4 = fields["ipv4"] {
            guard let candidate = RelayCandidate(endpoint: endpoint, ipv4: ipv4) else { return nil }
            self.endpoint = candidate.endpoint
            self.ipv4 = candidate.ipv4
        } else {
            self.endpoint = url.absoluteString
            self.ipv4 = nil
        }
        self.code = code
    }
}

nonisolated extension Data {
    fileprivate var hex: String { map { String(format: "%02x", $0) }.joined() }
}
