#!/bin/bash
# Fast pre-CI check that runs on Linux (no Xcode):
#   1. syntax-parses every Swift file in the app
#   2. typechecks + runs the Swift Testing suite for the framework-independent model
#      layer (models, scoring, demo data, summary adapter) under the same Swift 6
#      settings as the app (main-actor default isolation, approachable concurrency),
#      with tiny stand-ins for the few SwiftUI/UIKit types it touches.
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
for f in Model/HealthModels.swift Model/Scoring.swift Model/DemoData.swift Model/SummaryAdapter.swift Model/SleepLivePolicy.swift Design/Palette.swift; do
  { echo "import Foundation"; sed -E '/^import (SwiftUI|UIKit)$/d' "$APP/$f"; } > "$WORK/Sources/NoraModel/$(basename "$f")"
done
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
