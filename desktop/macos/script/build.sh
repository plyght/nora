#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
project="$PWD"
root="$(cd ../.. && pwd)"
staging="$project/.brisk-staging"
mkdir -p "$staging/Sources" "$staging/FFI"
rm -f "$staging/Sources/"*.swift
if command -v rustup >/dev/null; then
    rust_bin="$(dirname "$(rustup which rustc)")"
    export PATH="$rust_bin:$PATH"
fi
export CARGO_TARGET_DIR="$staging/rust"
cargo build --locked --release --lib --bin uniffi-bindgen --bin nora-mcp --manifest-path "$root/core/Cargo.toml" -p nora-core
(cd "$root/core" && "$CARGO_TARGET_DIR/release/uniffi-bindgen" generate --library "$CARGO_TARGET_DIR/release/libnora_core.dylib" --language swift --out-dir "$staging/FFI")
ln -sfn ../rust/release/libnora_core.a "$staging/FFI/libnora_core.a"
mv "$staging/FFI/nora_core.swift" "$staging/Sources/nora_core.swift"
printf 'module nora_coreFFI { header "nora_coreFFI.h" export * }\n' > "$staging/FFI/module.modulemap"
for name in HealthModels SummaryAdapter Scoring Preferences Sentences Vitals; do
    cp "$root/ios/Nora/Model/$name.swift" "$staging/Sources/$name.swift"
done
# The iPhone app's design language, shared verbatim so both apps draw rings, type,
# motion and charts the same way. These files are pure SwiftUI (no UIKit); the Mac
# supplies its own `Palette` and `NoraFont` (sized for macOS) with the same names.
for name in ArcBand Motion; do
    cp "$root/ios/Nora/Design/$name.swift" "$staging/Sources/$name.swift"
done
for name in Hypnogram Sparkline DayTimeline Scrub; do
    cp "$root/ios/Nora/Charts/$name.swift" "$staging/Sources/$name.swift"
done
# Nora Intelligence (Ask Nora): the iPhone's sign-in, protocol and chat model, shared
# verbatim. Its screens are iPhone-only; the Mac has its own (DesktopAsk.swift).
for name in ChatGPTAuth ChatGPTOAuth HealthContext IDToken Intelligence IntelligenceKeychain \
            LoopbackCallbackServer MarkdownBlocks ModelCatalog NoraMarkdown NoraPrompt ResponsesClient ResponsesProtocol; do
    cp "$root/ios/Nora/Intelligence/$name.swift" "$staging/Sources/$name.swift"
done
for name in RingLink RingService RingConnection RingPassive SyncMeter LiveHeartRateStore; do
    sed -e '/^import NoraCore$/d' \
        -e 's/let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)\[0\]/let dir = DesktopPaths.directory/' \
        "$root/ios/Nora/Ring/$name.swift" |
        awk '/^final class (RingConnection|RingService|SyncMeter) / { print "@MainActor" } { print }' > "$staging/Sources/$name.swift"
done
cp "$root/ios/Nora/Charts/LiveTrace.swift" "$staging/Sources/LiveTrace.swift"
for file in "$project"/Sources/*.swift; do
    cp "$file" "$staging/Sources/"
done
brisk build --release
app="$(brisk path --release)"
# Resources brisk doesn't bundle itself, copied in before signing: the rendered ring
# (the iPhone's app-icon art) for the Ring page.
mkdir -p "$app/Contents/Resources"
sips -Z 512 "$root/ios/Nora/Assets.xcassets/AppIcon.appiconset/icon.png" \
    --out "$app/Contents/Resources/RingArt-silver.png" >/dev/null
for set in "$root"/ios/Nora/Assets.xcassets/AppIcon-*.appiconset; do
    finish="${set##*/AppIcon-}"; finish="${finish%.appiconset}"
    sips -Z 512 "$set/icon.png" --out "$app/Contents/Resources/RingArt-$finish.png" >/dev/null
done
helper="$app/Contents/MacOS/nora-mcp"
cp "$CARGO_TARGET_DIR/release/nora-mcp" "$helper"
/usr/bin/codesign --force --sign - "$helper"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict "$app"
