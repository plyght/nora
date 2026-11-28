# Nora

A local-first client for smart rings on iPhone, macOS, and Linux. Connect the ring over Bluetooth, or share its readings privately from an iPhone to your desktop apps.

<p align="center">
  <img src="docs/screenshots/hero.png" alt="Nora on iPhone: Today, Sleep, Activity, Live and Settings" width="100%">
</p>

- **Today, Sleep, Activity, Trends.** Readiness, sleep and activity scores whose contributors you can see, a day written up in a sentence, a timeline of the whole day, sleep stages, overnight signals, and trends measured against your own baselines. Every chart scrubs: drag across it to read any moment.
- **Vitals, opened up.** Tap resting heart rate, HRV, temperature, blood oxygen or breathing for a bigger chart over 7, 30 or 90 days, a short read of what the trend is doing, and what the number means.
- **Live tracking.** Beat-by-beat heart rate, rolling HRV and a live stress index stream straight from the ring, in the header and as a full-screen view.
- **Ask Nora.** Optional: sign in with ChatGPT and ask about your own data in plain language. Answers stream in and nothing is sent until you ask.
- **Your ring, rendered.** A real-time 3D ring built from each model's published dimensions and your ring size, with physically based materials for each finish (titanium, DLC black, PVD gold and rose gold, ceramic). The app icon and accent follow the finish you pick.
- **Goals and units.** Active-calorie and step goals; Calories, kcal or kJ; °C or °F; km or miles.
- **Ring battery and Find my ring.** A seven-day battery chart with charging stretches, the last place the ring was seen, and a signal-strength finder for when it's nearby.
- **Native iOS 26.** SwiftUI and Liquid Glass, with Dynamic Type, Reduce Motion and light and dark mode.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/today.png" width="200"><br><sub>Today</sub></td>
    <td align="center"><img src="docs/screenshots/sleep.png" width="200"><br><sub>Sleep</sub></td>
    <td align="center"><img src="docs/screenshots/activity.png" width="200"><br><sub>Activity</sub></td>
    <td align="center"><img src="docs/screenshots/trends.png" width="200"><br><sub>Trends</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/live.png" width="200"><br><sub>Live</sub></td>
    <td align="center"><img src="docs/screenshots/chat.png" width="200"><br><sub>Ask Nora</sub></td>
    <td align="center"><img src="docs/screenshots/ring.png" width="200"><br><sub>Your ring</sub></td>
    <td align="center"><img src="docs/screenshots/onboarding.png" width="200"><br><sub>Pairing</sub></td>
  </tr>
</table>

<p align="center">
  <img src="docs/screenshots/light.png" alt="Nora in light mode" width="100%">
</p>

## Install

Download `Nora.ipa` from the [latest release](https://github.com/plyght/nora/releases/latest) and sideload it, or add the SideStore / AltStore source `https://github.com/plyght/nora/releases/latest/download/source.json` to get updates in one tap.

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
  linux/               Linux app on zui (GPUI)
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

## Share from your iPhone

Keep the ring connected to the iPhone. On the same Tailscale account, the Mac and Linux apps can read live heart rate, HRV, estimated stress, and synced history directly from Nora on the iPhone.

1. On iPhone, open **Ring → Share with your desktop → Start sharing from iPhone**, then copy the pairing link.
2. On your Mac or Linux device, paste the link into Nora’s relay settings and connect. Keep the link private. **Stop sharing from iPhone** revokes it.
3. Keep Nora open on the iPhone while you want fresh readings. When iOS suspends Nora, desktop apps can show previously cached readings until the phone is reachable again.

Phone sharing uses the iPhone’s Tailscale IPv4 address on port 8743. It works independently of Tailscale DNS.

## Optional separate relay

A separate relay accepts updates from the iPhone and serves them to the Mac and Linux apps over authenticated HTTPS.

1. On a dedicated tailnet host, run `python3 desktop/relay/nora_relay.py init --data ~/.nora-relay` once. Then run `python3 desktop/relay/nora_relay.py serve --data ~/.nora-relay --endpoint https://<host>.ts.net:8443 --owner <Tailscale-login>`. Serve it privately with `tailscale serve --bg --https=8443 http://127.0.0.1:8732`. `~/.nora-relay` is the folder the desktop apps look in for the pairing code. Any private (0700) folder works.
2. When the relay starts, it opens pairing for 10 minutes (`--pair MINUTES`, or `--pair 0` for none) and prints a one-time code such as `ABCD-EFGH`, a `nora-relay://pair?endpoint=…&ipv4=…&code=…` QR payload, and the relay fingerprint. To pair later, run `python3 desktop/relay/nora_relay.py pair --data ~/.nora-relay --minutes 10` for a new code. The relay takes its Tailscale IPv4 for the QR payload from `tailscale ip -4`. Pass `--ipv4 <host-Tailscale-IPv4>` to set it yourself. On the same Mac, Nora shows the code and a QR code in **Settings → Pair your iPhone**. Desktop apps built on `desktop/core` can read the code with `local_relay_pairing()`.
3. To make the relay discoverable on the iPhone’s local network, advertise `_nora-relay._tcp` with TXT fields `endpoint=https://<host>.ts.net:8443` and `ipv4=<host-Tailscale-IPv4>`. For example, run `avahi-publish-service Nora-Relay _nora-relay._tcp 8732 endpoint=https://<host>.ts.net:8443 ipv4=<host-Tailscale-IPv4>` on Linux. Bonjour advertises connection addresses.
4. On iPhone, open **Ring → Share with your desktop**. Scan the QR code, or pick the discovered host and enter the pairing code. If the phone is on a different network, enter the HTTPS address and the relay’s Tailscale IPv4 under **Enter details manually**, then enter the code. After pairing, check that the fingerprint on the iPhone matches the one the relay printed.
5. On Mac or Linux, open **Settings → Developer Options → Find Relay** while pairing is open. A single match connects automatically. Sign in to the same Tailscale account on each device. iPhone and Linux can use the relay’s Tailnet IP with a custom DNS resolver such as NextDNS. HTTPS still validates the relay hostname. macOS discovery uses MagicDNS.

Bonjour only suggests a relay. The iPhone shares nothing until the relay proves that it knows the pairing code. The relay answers a challenge with an HMAC keyed by the code, and the phone answers only after checking it. A look-alike relay on the same network therefore can’t collect data. Each code works once. Five attempts, or the end of the window, close pairing. The relay keeps the open code in `pairing.json` (mode 0600) in its data folder. Desktop setup, which discovers relays only among your own tailnet devices, needs an open pairing window but no code. Run the relay tests with `python3 -m unittest desktop/relay/test_nora_relay.py`.

The relay listens on loopback and accepts automatic setup only for its configured Tailscale user. Keep the HTTPS proxy tailnet-only. The relay holds the latest live sample in memory and the latest history snapshot on disk. Desktop clients keep their previous readings when the iPhone goes offline. iOS can wake Nora for eligible ring events, so a locked or suspended phone can publish when it receives data. Continuous delivery after swiping Nora away depends on Bluetooth state restoration and on the ring sending an eligible event.

Launch arguments for demos and screenshots: `-NoraDemo YES`, `-NoraTab sleep|activity|trends`, `-NoraLive YES`, `-NoraRing YES`, `-NoraFinish gold`, `-NoraOnboarding YES`, and `-NoraFilm YES` for a scripted one-take tour of the app (see `docs/film/BRIEF.md`).

## CI

`.github/workflows/ios.yml` runs the Rust tests, builds and tests the app in the simulator, captures every screen in dark and light mode (the **screenshots** artifact; `tools/readme/compose.py` turns them into the images above), and builds an **unsigned IPA** (the **Nora-unsigned-ipa** artifact) for re-signing and sideloading.

## Pairing

- **New ring:** factory-reset it, then use *Pair a ring*. Nora mints a key and stores it in the Keychain. The ring will then no longer sync with other apps.
- **Existing key:** use *I have a key* and paste the 32-character hex key.
- **No ring:** use *Explore with demo data*.

Nora is independent and isn't affiliated with or endorsed by Oura.
