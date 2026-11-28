import CoreLocation
import SwiftUI

/// Full-screen "find nearby".
///
/// The ring has Bluetooth only — no Ultra-Wideband — so there's no true direction
/// measurement. Instead Nora uses body-shadowing: your body attenuates 2.4 GHz, so
/// the signal is strongest when you face the ring with the phone in front of you.
/// Turning slowly in a circle samples signal strength against compass heading; the
/// strongest bearing becomes an (approximate) arrow, refined as you move.
struct FindNearbyView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var finder = DirectionFinder()
    @State private var scanner: RingFinderScanner?
    @State private var poll: Task<Void, Never>?
    @State private var tick = 0
    @State private var arrived = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var level: Double { finder.proximity.level }
    private var close: Bool { level > 0.78 }

    var body: some View {
        ZStack {
            // Calm when far; the screen floods with colour as you close in.
            (close ? Palette.good : Palette.canvas)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.6), value: close)

            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Finding your ring")
                            .font(.headline)
                        Text(finder.proximity.rssi.map { "Signal \(Int($0)) dBm" } ?? "Listening…")
                            .font(.subheadline.monospacedDigit())
                            .opacity(0.7)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Close")
                }
                .foregroundStyle(close ? Color.black : Palette.textPrimary)
                .padding(.horizontal, 20)
                .padding(.top, 8)

                Spacer()

                indicator
                    .frame(width: 260, height: 260)

                Spacer()

                VStack(spacing: 10) {
                    Text(finder.proximity.band)
                        .font(.system(size: 44, weight: .bold))
                        .contentTransition(.opacity)
                        .animation(Motion.standard, value: finder.proximity.band)
                    Text(guidance)
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .opacity(0.75)
                        .frame(maxWidth: 300)
                }
                .foregroundStyle(close ? Color.black : Palette.textPrimary)
                .padding(.bottom, 48)
            }
        }
        .sensoryFeedback(.impact(weight: .medium, intensity: 0.35 + level * 0.65), trigger: tick)
        .sensoryFeedback(.success, trigger: arrived)
        .onAppear(perform: start)
        .onDisappear(perform: stop)
        .statusBarHidden(false)
    }

    @ViewBuilder private var indicator: some View {
        if let angle = finder.relativeBearing, !close {
            // Direction arrow: rotates with your heading toward the strongest bearing.
            Image(systemName: "arrow.up")
                .font(.system(size: 150, weight: .bold))
                .foregroundStyle(Palette.textPrimary.opacity(finder.hasBearing ? 1 : 0.55))
                .rotationEffect(.degrees(angle))
                .animation(reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.85), value: angle)
                .accessibilityLabel("Direction \(Int(angle)) degrees")
        } else {
            TimelineView(.animation(paused: reduceMotion)) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                Canvas { g, size in
                    let c = CGPoint(x: size.width / 2, y: size.height / 2)
                    let ink: Color = close ? .black : Palette.textPrimary
                    for i in 0..<3 {
                        let phase = (t * (0.35 + level) + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                        let r = size.width / 2 * phase
                        g.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                                 with: .color(ink.opacity(0.35 * (1 - phase))), lineWidth: 2)
                    }
                    let core = 26 + level * 70
                    g.fill(Path(ellipseIn: CGRect(x: c.x - core / 2, y: c.y - core / 2, width: core, height: core)),
                           with: .color(ink))
                }
            }
            .accessibilityHidden(true)
        }
    }

    private var guidance: String {
        if finder.proximity.rssi == nil { return "Move around slowly. Nora is listening for your ring." }
        if close { return "It's within arm's reach." }
        if !finder.hasBearing {
            return (finder.relativeBearing ?? 0) > 90 ? "Getting weaker — try the other way." : "Keep moving. The arrow sharpens as you walk."
        }
        return "Walk the way the arrow points."
    }

    private func start() {
        finder.start()
        let feed: @Sendable (Double) -> Void = { value in
            Task { @MainActor in finder.add(rssi: value) }
        }
        if !model.connection.isConnected {
            scanner = RingFinderScanner(target: RingService.peripheralID, onRSSI: feed)
        }
        poll = Task {
            var last = Date.distantPast
            while !Task.isCancelled {
                if model.connection.isConnected, let v = await model.connection.rssi() { finder.add(rssi: v) }
                let interval = 1.1 - level * 0.95
                if finder.proximity.rssi != nil, Date.now.timeIntervalSince(last) >= interval {
                    tick += 1
                    last = .now
                }
                if close && !arrived { arrived = true }
                if level < 0.6 { arrived = false }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    private func stop() {
        poll?.cancel()
        scanner?.stop()
        scanner = nil
        finder.stop()
    }
}

/// Estimates the ring's bearing from signal strength versus compass heading.
@Observable
final class DirectionFinder: NSObject, CLLocationManagerDelegate {
    private(set) var proximity = Proximity()
    private(set) var heading: Double?
    /// Strongest-signal bearing relative to where the phone points, degrees.
    var relativeBearing: Double? {
        guard let heading else { return trendBearing }
        guard let best = bestBearing else { return trendBearing }
        var d = best - heading
        while d > 180 { d -= 360 }
        while d < -180 { d += 360 }
        return d
    }

    /// Whether the arrow is a real bearing estimate (vs. an ahead/behind trend).
    private(set) var hasBearing = false

    private let manager = CLLocationManager()
    /// Recent RSSI with timestamps, for the warmer/colder trend.
    private var recent: [(Date, Double)] = []
    /// 36 × 10° buckets of smoothed RSSI.
    private var buckets = [Double?](repeating: nil, count: 36)
    private var bestBearing: Double?

    func start() {
        manager.delegate = self
        manager.headingFilter = 2
        manager.startUpdatingHeading()
    }

    func stop() { manager.stopUpdatingHeading() }

    /// No calibration: until a bearing emerges from natural movement, point ahead
    /// while the signal strengthens and behind while it fades.
    private var trendBearing: Double? {
        let window = recent.filter { Date.now.timeIntervalSince($0.0) < 3 }
        guard window.count >= 6, let first = window.first, let last = window.last else { return 0 }
        let dt = last.0.timeIntervalSince(first.0)
        guard dt > 1 else { return 0 }
        let slope = (last.1 - first.1) / dt          // dB per second
        return slope < -1.2 ? 180 : 0
    }

    func add(rssi: Double) {
        proximity.add(rssi)
        recent.append((.now, rssi))
        recent.removeAll { Date.now.timeIntervalSince($0.0) > 5 }
        guard let heading, rssi < 0, rssi > -110 else { return }
        let i = Int((heading / 10).rounded()) % 36
        buckets[i] = buckets[i].map { $0 * 0.6 + rssi * 0.4 } ?? rssi
        estimate()
    }

    private func estimate() {
        let sampled = buckets.enumerated().compactMap { i, v in v.map { (i, $0) } }
        // Need a reasonable sweep and a real contrast before trusting a direction.
        // Natural turning while searching fills a handful of headings; that's enough
        // once there's a clear contrast. No explicit spin required.
        guard sampled.count >= 8,
              let hi = sampled.max(by: { $0.1 < $1.1 }),
              let lo = sampled.min(by: { $0.1 < $1.1 }),
              hi.1 - lo.1 >= 4 else { bestBearing = nil; hasBearing = false; return }
        hasBearing = true
        // Circular weighted mean around the strongest buckets for a steadier arrow.
        let top = sampled.filter { $0.1 >= hi.1 - 3 }
        let x = top.reduce(0.0) { $0 + cos(Double($1.0) * 10 * .pi / 180) }
        let y = top.reduce(0.0) { $0 + sin(Double($1.0) * 10 * .pi / 180) }
        bestBearing = (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let h = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor in self.heading = h }
    }
}
