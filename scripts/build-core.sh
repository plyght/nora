#!/bin/bash
# Build the Rust ring core for iOS and package it for the Xcode project.
#
#   scripts/build-core.sh            # simulator slice only (CI, local dev)
#   scripts/build-core.sh --device   # simulator + device slices (archives)
#
# Outputs (gitignored):
#   ios/Generated/NoraCoreFFI.xcframework   static lib + C header + module map
#   ios/Generated/Bindings/nora_core.swift  UniFFI Swift bindings
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE="$ROOT/core"
GEN="$ROOT/ios/Generated"
HEADERS="$GEN/headers"
LIB=libnora_core.a

TARGETS=(aarch64-apple-ios-sim)
if [[ "${1:-}" == "--device" ]]; then TARGETS+=(aarch64-apple-ios); fi

for t in "${TARGETS[@]}"; do
  rustup target list --installed | grep -qx "$t" || rustup target add "$t"
done

echo "==> Swift bindings"
rm -rf "$GEN" && mkdir -p "$HEADERS" "$GEN/Bindings"
(cd "$CORE" && cargo build -p nora-core --lib)
HOSTLIB="$CORE/target/debug/libnora_core.dylib"
[[ -f "$HOSTLIB" ]] || HOSTLIB="$CORE/target/debug/libnora_core.so"
(cd "$CORE" && cargo run -q -p nora-core --bin uniffi-bindgen -- generate \
  --library "$HOSTLIB" --language swift --out-dir "$GEN/uniffi")
mv "$GEN/uniffi/nora_core.swift" "$GEN/Bindings/nora_core.swift"
mv "$GEN/uniffi/nora_coreFFI.h" "$HEADERS/nora_coreFFI.h"
cat > "$HEADERS/module.modulemap" <<'MAP'
module nora_coreFFI {
    header "nora_coreFFI.h"
    export *
}
MAP
rm -rf "$GEN/uniffi"

ARGS=()
for t in "${TARGETS[@]}"; do
  echo "==> cargo build --release --target $t"
  (cd "$CORE" && cargo build -p nora-core --lib --release --target "$t")
  ARGS+=(-library "$CORE/target/$t/release/$LIB" -headers "$HEADERS")
done

echo "==> xcframework"
xcodebuild -create-xcframework "${ARGS[@]}" -output "$GEN/NoraCoreFFI.xcframework"
echo "✓ $GEN"
