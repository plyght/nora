# Nora

A local-first client for smart rings on iPhone, macOS, and Linux. Connect the ring over Bluetooth, or share its readings privately from an iPhone to your desktop apps.

- **Live tracking.** Beat-by-beat heart rate, rolling HRV and a live stress index stream straight from the ring. It shows in the tab bar's accessory slot, and as a full-screen view.
- **Today, Sleep, Activity, Trends.** Readiness, sleep and activity scores whose contributors you can see, a timeline of the whole day, sleep stages, overnight signals, and trends measured against your own baselines.
- **Ring battery.** A seven-day chart shows synced battery readings and highlights periods when the level rises. Recent, consistent readings can give an estimate to full or empty.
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
desktop/
  macos/               Native SwiftUI and Core Bluetooth app
  core/                Desktop Bluetooth, ring sessions, and storage
  linux/               Lightweight egui app for Linux
  relay/               Private relay for live readings and history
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

On macOS, install Brisk, Xcode, and Rust, then run `./script/build_and_run.sh`. Direct ring mode requires Bluetooth permission.

On Linux, install Rust 1.95+, the BlueZ service, D-Bus development headers, and the system libraries for OpenGL and Wayland or X11. Run `./script/build_and_run.sh` from a graphical session. BlueZ needs a local Bluetooth adapter and a running system D-Bus service.

## Private desktop relay

Keep the ring connected to the iPhone when using the relay. The Mac and Linux apps read live heart rate, HRV, estimated stress, and synced history over an authenticated HTTPS connection.

1. On a dedicated tailnet host, run `python3 desktop/relay/nora_relay.py init --data <private-directory>` once. Run the same script with `serve --data <private-directory> --endpoint https://<host>.ts.net:8443 --owner <Tailscale-login>`. Serve it privately with `tailscale serve --bg --https=8443 http://127.0.0.1:8732`.
2. To make the relay discoverable on the iPhone’s local network, advertise `_nora-relay._tcp` with TXT fields `endpoint=https://<host>.ts.net:8443` and `ipv4=<host-Tailscale-IPv4>`. For example, run `avahi-publish-service Nora-Relay _nora-relay._tcp 8732 endpoint=https://<host>.ts.net:8443 ipv4=<host-Tailscale-IPv4>` on Linux. Bonjour advertises connection addresses.
3. On iPhone, open **Ring → Developer Options → Desktop relay** and select the host. If the phone is on a different network, enter the HTTPS address and the relay’s Tailscale IPv4 under **Advanced setup**, then tap **Connect with Tailscale**.
4. On Mac or Linux, open **Settings → Developer Options → Find Relay**. A single match connects automatically. Sign in to the same Tailscale account on each device. iPhone and Linux can use the relay’s Tailnet IP with a custom DNS resolver such as NextDNS. HTTPS still validates the relay hostname. macOS discovery uses MagicDNS.

The relay listens on loopback and accepts automatic setup only for its configured Tailscale user. Keep the HTTPS proxy tailnet-only. The relay holds the latest live sample in memory and the latest history snapshot on disk. Desktop clients keep their previous readings when the iPhone goes offline. iOS can wake Nora for eligible ring events, so a locked or suspended phone can publish when it receives data. Continuous delivery after swiping Nora away depends on Bluetooth state restoration and on the ring sending an eligible event.

Launch arguments for demos and screenshots: `-NoraDemo YES`, `-NoraTab sleep|activity|trends`, `-NoraLive YES`, `-NoraRing YES`, `-NoraFinish gold`, `-NoraOnboarding YES`.

## CI

`.github/workflows/ios.yml` runs the Rust tests, builds and tests the app in the simulator, captures every screen in dark and light mode (the **screenshots** artifact), and builds an **unsigned IPA** (the **Nora-unsigned-ipa** artifact) for re-signing and sideloading.

## Pairing

- **New ring:** factory-reset it, then use *Pair a ring*. Nora mints a key and stores it in the Keychain. The ring will then no longer sync with other apps.
- **Existing key:** use *I have a key* and paste the 32-character hex key.
- **No ring:** use *Explore with demo data*.

Nora is independent and isn't affiliated with or endorsed by Oura.
