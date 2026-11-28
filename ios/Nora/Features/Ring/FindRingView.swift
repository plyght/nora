import MapKit
import SwiftUI

/// Find my ring: where it was last seen, and a hot/cold finder when it's in range.
struct FindRingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var finding = false

    var body: some View {
        let locator = model.locator
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    mapCard(locator)
                    if finding {
                        ProximityFinder(model: model)
                            .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    } else {
                        Button {
                            withAnimation(Motion.standard) { finding = true }
                        } label: {
                            Label("Find nearby", systemImage: "dot.radiowaves.left.and.right")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                    }
                    Text("Nora pins the ring's location whenever it's connected and records where the connection dropped. Apple's Find My network needs Find My–certified hardware, so finding works within Bluetooth range of this iPhone.")
                        .font(NoraFont.caption)
                        .foregroundStyle(Palette.textTertiary)
                }
                .padding(16)
            }
            .background(Palette.canvas)
            .navigationTitle("Find My Ring")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear { locator.requestPermission() }
        }
    }

    @ViewBuilder
    private func mapCard(_ locator: RingLocator) -> some View {
        if let seen = locator.lastSeen {
            VStack(alignment: .leading, spacing: 0) {
                Map(initialPosition: .region(MKCoordinateRegion(
                    center: seen.coordinate, latitudinalMeters: 400, longitudinalMeters: 400))) {
                    Annotation("Ring", coordinate: seen.coordinate) {
                        ZStack {
                            Circle().fill(.tint.opacity(0.25)).frame(width: 44, height: 44)
                            RingGlyph(size: 22)
                                .padding(8)
                                .background(.regularMaterial, in: .circle)
                        }
                    }
                    if seen.accuracy > 20 {
                        MapCircle(center: seen.coordinate, radius: seen.accuracy)
                            .foregroundStyle(.tint.opacity(0.12))
                    }
                    UserAnnotation()
                }
                .mapStyle(.standard(elevation: .realistic, pointsOfInterest: .excludingAll))
                .frame(height: 260)

                HStack(spacing: 12) {
                    Circle()
                        .fill(seen.connected ? Palette.good : Palette.textTertiary)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(seen.connected ? "With you — connected now" : "Last seen here")
                            .font(NoraFont.body.weight(.semibold))
                            .foregroundStyle(Palette.textPrimary)
                        Text(seen.connected ? "Updated \(Format.relative(seen.date))"
                                            : seen.date.formatted(.relative(presentation: .named)) + " · "
                                              + seen.date.formatted(date: .abbreviated, time: .shortened))
                            .font(NoraFont.caption)
                            .foregroundStyle(Palette.textSecondary)
                    }
                    Spacer()
                    Button {
                        let item = MKMapItem(location: CLLocation(latitude: seen.latitude, longitude: seen.longitude),
                                             address: nil)
                        item.name = "My ring"
                        item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking])
                    } label: {
                        Image(systemName: "figure.walk").font(.system(size: 15, weight: .semibold))
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Directions")
                }
                .padding(16)
            }
            .background(Palette.surface, in: .rect(cornerRadius: 24, style: .continuous))
            .clipShape(.rect(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Palette.hairline))
        } else {
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No location yet").font(NoraFont.title).foregroundStyle(Palette.textPrimary)
                    Text(locator.authorization == .denied
                         ? "Location access is off for Nora. Turn it on in Settings to remember where your ring was."
                         : "Nora will pin your ring's location the next time it connects.")
                        .font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                }
            }
        }
    }
}

/// Hot/cold finder: concentric rings that pull in and brighten as the signal gets
/// stronger, with haptic ticks that speed up as you close in.
struct ProximityFinder: View {
    let model: AppModel
    @State private var proximity = Proximity()
    @State private var scanner: RingFinderScanner?
    @State private var poll: Task<Void, Never>?
    @State private var tick = 0
    @Environment(\.ringFinish) private var finish
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Card {
            VStack(spacing: 18) {
                TimelineView(.animation(paused: reduceMotion)) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    Canvas { g, size in
                        let c = CGPoint(x: size.width / 2, y: size.height / 2)
                        let level = proximity.level
                        for i in 0..<4 {
                            let phase = (t * (0.4 + level * 1.2) + Double(i) / 4).truncatingRemainder(dividingBy: 1)
                            let r = (size.width / 2) * (1 - phase) * (1 - level * 0.35)
                            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
                            g.stroke(Path(ellipseIn: rect),
                                     with: .color(finish.accent.opacity((0.15 + level * 0.6) * phase)),
                                     lineWidth: 2)
                        }
                        let core = 18 + level * 40
                        g.fill(Path(ellipseIn: CGRect(x: c.x - core / 2, y: c.y - core / 2, width: core, height: core)),
                               with: .color(finish.accent.opacity(0.35 + level * 0.65)))
                    }
                }
                .frame(height: 220)

                Text(proximity.band)
                    .font(.system(size: 28, weight: .semibold))
                    .tracking(-0.6)
                    .foregroundStyle(Palette.textPrimary)
                    .contentTransition(.opacity)
                    .animation(Motion.standard, value: proximity.band)
                Text(proximity.rssi.map { "Signal \(Int($0)) dBm" } ?? "Bring your iPhone near where you think it is")
                    .font(NoraFont.caption.monospacedDigit())
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .sensoryFeedback(.impact(weight: .light, intensity: 0.4 + proximity.level * 0.6), trigger: tick)
        .onAppear(perform: start)
        .onDisappear(perform: stop)
    }

    private func start() {
        // Connected: read RSSI from the live link. Otherwise: scan advertisements.
        let feed: @Sendable (Double) -> Void = { value in
            Task { @MainActor in proximity.add(value) }
        }
        if !model.connection.isConnected {
            scanner = RingFinderScanner(target: RingService.peripheralID, onRSSI: feed)
        }
        poll = Task {
            var last = Date.distantPast
            while !Task.isCancelled {
                if model.connection.isConnected, let v = await model.connection.rssi() { proximity.add(v) }
                // Haptic tick rate follows proximity: ~1/s far, ~6/s right next to it.
                let interval = 1.0 - proximity.level * 0.85
                if proximity.rssi != nil, Date.now.timeIntervalSince(last) >= interval {
                    tick += 1
                    last = .now
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func stop() {
        poll?.cancel()
        scanner?.stop()
        scanner = nil
    }
}
