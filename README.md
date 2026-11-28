# Nora

A native iOS client for smart rings that talks to the ring directly over Bluetooth. No account, no cloud: your data stays on your iPhone.

- **Live tracking.** Beat-by-beat heart rate, rolling HRV and a live stress index stream straight from the ring. It shows in the tab bar's accessory slot, and as a full-screen view.
- **Today, Sleep, Activity, Trends.** Readiness, sleep and activity scores whose contributors you can see, a timeline of the whole day, sleep stages, overnight signals, and trends measured against your own baselines.
- **Your ring, rendered.** A real-time 3D ring built from each model's published dimensions and your ring size, with physically based materials for each finish (titanium, DLC black, PVD gold and rose gold, ceramic). The whole app takes its accent colour and atmosphere from the finish you pick.
- **Native iOS 26.** SwiftUI and Liquid Glass chrome, with support for Dynamic Type, Reduce Motion and light/dark mode.

## Architecture

```
core/                 Rust workspace
  crates/oura-*       protocol, BLE link, analysis, storage, summaries (vendored, MIT — see NOTICE.md)
  crates/nora-core    UniFFI surface for iOS: pair · sync · live streaming · summaries
ios/
  project.yml         XcodeGen spec
  Nora/               SwiftUI app (Swift 6, main-actor by default)
  NoraCoreSupport/    Sendable conformances for the generated bindings
scripts/
  build-core.sh       Rust → NoraCoreFFI.xcframework + Swift bindings
  screenshots.sh      simulator screenshots in demo mode
```

CoreBluetooth moves bytes. All protocol work, including auth, the incremental history drain and live HR decoding, happens in Rust. Screens see only Nora's own model (`HealthSnapshot`), which comes from either the deterministic demo generator or the core's summary JSON.

## Build

Requirements: Xcode 26, Rust (`rustup`), XcodeGen (`brew install xcodegen`).

```sh
scripts/build-core.sh --device    # simulator + device slices
cd ios && xcodegen generate
open Nora.xcodeproj               # set your team, run
```

Launch arguments for demos and screenshots: `-NoraDemo YES`, `-NoraTab sleep|activity|trends`, `-NoraLive YES`, `-NoraRing YES`, `-NoraFinish gold`, `-NoraOnboarding YES`.

## CI

`.github/workflows/ios.yml` runs the Rust tests, builds and tests the app in the simulator, captures every screen in dark and light mode (the **screenshots** artifact), and builds an **unsigned IPA** (the **Nora-unsigned-ipa** artifact) for re-signing and sideloading.

## Pairing

- **New ring:** factory-reset it, then use *Pair a ring*. Nora mints a key and stores it in the Keychain. The ring will then no longer sync with other apps.
- **Existing key:** use *I have a key* and paste the 32-character hex key.
- **No ring:** use *Explore with demo data*.

Nora is independent and isn't affiliated with or endorsed by Oura.
