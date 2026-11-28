#!/bin/bash
# Fast pre-CI check that runs on Linux (no Xcode):
#   1. syntax-parses every Swift file in the app
#   2. typechecks + runs the Swift Testing suite for the framework-independent model
#      layer (models, scoring, demo data, summary adapter) and the pure half of Nora
#      Intelligence (OAuth/PKCE, ID token, SSE, request bodies, model catalog, health
#      context, prompts, markdown blocks) under the same Swift 6 settings as the app
#      (main-actor default isolation, approachable concurrency), with tiny stand-ins
#      for the few SwiftUI/UIKit/CryptoKit types it touches.
# Requires a Swift 6.2+ toolchain on PATH (https://swift.org/install/linux).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/ios/Nora"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

echo "==> parse"
fail=0
while IFS= read -r f; do
  if ! swiftc -parse -swift-version 6 "$f" >/dev/null 2>&1; then echo "  parse error: $f"; fail=1; fi
done < <(find "$APP" "$ROOT/ios/NoraTests" "$ROOT/ios/NoraCoreSupport" -name '*.swift')
[[ $fail == 0 ]] || exit 1

echo "==> model layer: typecheck + tests"
mkdir -p "$WORK/Sources/NoraModel" "$WORK/Tests/NoraModelTests"
for f in Model/HealthModels.swift Model/Scoring.swift Model/DemoData.swift Model/SummaryAdapter.swift Model/LinkModePolicy.swift Model/Sentences.swift Model/Preferences.swift Model/Vitals.swift Design/Palette.swift \
         Intelligence/ChatGPTOAuth.swift Intelligence/IDToken.swift Intelligence/ResponsesProtocol.swift \
         Intelligence/ModelCatalog.swift Intelligence/HealthContext.swift Intelligence/NoraPrompt.swift \
         Intelligence/MarkdownBlocks.swift; do
  { echo "import Foundation"; echo "#if canImport(FoundationNetworking)"; echo "import FoundationNetworking"; echo "#endif"; sed -E '/^import (SwiftUI|UIKit|CryptoKit)$/d' "$APP/$f"; } > "$WORK/Sources/NoraModel/$(basename "$f")"
done
# CryptoKit isn't on Linux: a small SHA-256 with the same call shape (PKCE uses it).
cat > "$WORK/Sources/NoraModel/SHA256Stub.swift" <<'SWIFT'
import Foundation
nonisolated enum SHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]
    static func hash(data: Data) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var m = [UInt8](data); let bits = UInt64(m.count) * 8
        m.append(0x80); while m.count % 64 != 56 { m.append(0) }
        for i in (0..<8).reversed() { m.append(UInt8((bits >> (UInt64(i) * 8)) & 0xff)) }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for chunk in stride(from: 0, to: m.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 { for j in 0..<4 { w[i] = (w[i] << 8) | UInt32(m[chunk + i * 4 + j]) } }
            for i in 16..<64 {
                let s0 = rotr(w[i-15], 7) ^ rotr(w[i-15], 18) ^ (w[i-15] >> 3)
                let s1 = rotr(w[i-2], 17) ^ rotr(w[i-2], 19) ^ (w[i-2] >> 10)
                w[i] = w[i-16] &+ s0 &+ w[i-7] &+ s1
            }
            var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
            for i in 0..<64 {
                let t1 = hh &+ (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) &+ ((e & f) ^ (~e & g)) &+ k[i] &+ w[i]
                let t2 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) &+ ((a & b) ^ (a & c) ^ (b & c))
                (hh, g, f, e, d, c, b, a) = (g, f, e, d &+ t1, c, b, a, t1 &+ t2)
            }
            for (i, v) in [a, b, c, d, e, f, g, hh].enumerated() { h[i] = h[i] &+ v }
        }
        return h.flatMap { v in (0..<4).map { UInt8((v >> (24 - UInt32($0) * 8)) & 0xff) } }
    }
}
SWIFT
cat > "$WORK/Sources/NoraModel/Stubs.swift" <<'SWIFT'
import Foundation
nonisolated public struct Color: Hashable, Sendable {
    public enum RGBColorSpace: Sendable { case sRGB }
    public init(_ ui: UIColor) {}
    public init(_ space: RGBColorSpace, red: Double, green: Double, blue: Double, opacity: Double = 1) {}
    public func opacity(_ o: Double) -> Color { self }
    public static let clear = Color(.sRGB, red: 0, green: 0, blue: 0)
}
nonisolated public enum UIUserInterfaceStyle: Sendable { case unspecified, light, dark }
nonisolated public final class UITraitCollection: Sendable { public let userInterfaceStyle: UIUserInterfaceStyle = .dark }
nonisolated open class UIColor: @unchecked Sendable {
    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {}
    public init(dynamicProvider: @escaping @Sendable (UITraitCollection) -> UIColor) {}
}
nonisolated extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
SWIFT
# Model tests only: transport/keychain tests need CoreBluetooth/Security (run on macOS CI).
sed -e 's/@testable import Nora$/@testable import NoraModel/' -e 's/^import Testing$/import Testing\n#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif/' "$ROOT/ios/NoraTests/IntelligenceTests.swift" \
  > "$WORK/Tests/NoraModelTests/IntelligenceTests.swift"
sed -e 's/@testable import Nora$/@testable import NoraModel/' "$ROOT/ios/NoraTests/NoraTests.swift" \
  | awk '/^struct TransportTests/{exit} {print}' > "$WORK/Tests/NoraModelTests/NoraTests.swift"
cat > "$WORK/Package.swift" <<'PKG'
// swift-tools-version: 6.2
import PackageDescription
let iso: [SwiftSetting] = [.defaultIsolation(MainActor.self),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableUpcomingFeature("InferIsolatedConformances")]
let package = Package(name: "NoraModel",
  targets: [.target(name: "NoraModel", swiftSettings: iso),
            .testTarget(name: "NoraModelTests", dependencies: ["NoraModel"], swiftSettings: iso)])
PKG
(cd "$WORK" && swift test 2>&1 | grep -E "error:|✘|✔ Test run|passed|failed" | grep -v "^✔ Test \"" || true)
(cd "$WORK" && swift test >/dev/null 2>&1) && echo "✓ linux check passed"
