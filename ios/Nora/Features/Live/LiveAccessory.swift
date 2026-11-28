import SwiftUI

/// Lives in the tab bar's bottom accessory slot — like Now Playing, but for your
/// heart. Idle: an invitation to go live. Streaming: current BPM, beating.
struct LiveAccessory: View {
    let onPlacementChange: (Bool) -> Void
    let open: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        let live = model.live
        Button(action: open) {
            HStack(spacing: 10) {
                HeartDot(beat: live.beatCount, active: live.state == .streaming)
                if let bpm = live.bpm {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text("\(Int(bpm.rounded()))")
                                .font(.system(size: 17, weight: .semibold).monospacedDigit())
                                .contentTransition(.numericText())
                            Text("bpm").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        }
                        if live.state != .streaming, let date = live.lastReadingAt {
                            Text("Last at \(date, format: .dateTime.hour().minute())")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if let s = live.stress {
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text("Stress").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                                Text("\(Int(s))").font(.system(size: 15, weight: .semibold).monospacedDigit())
                                    .contentTransition(.numericText())
                            }
                        }
                    }
                } else {
                    Text(live.isActive ? live.state.label : "Live heart rate")
                        .font(.system(size: 15, weight: .medium))
                }
                Spacer(minLength: 0)
                Image(systemName: live.isActive ? "stop.fill" : "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .contentShape(.rect)
                    .onTapGesture { model.toggleLive() }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(live.isActive ? "Stop live" : "Start live")
            }
            .padding(.horizontal, 14)
            .animation(Motion.quick, value: live.bpm)
        }
        .buttonStyle(.plain)
        .onChange(of: placement, initial: true) { _, placement in
            onPlacementChange(placement == .inline)
        }
    }
}

/// A small heart that beats in time with the ring.
struct HeartDot: View {
    let beat: Int
    let active: Bool
    @State private var scale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "heart.fill")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(active ? Palette.heart : .secondary)
            .scaleEffect(scale)
            .onChange(of: beat) { _, _ in
                guard active, !reduceMotion else { return }
                withAnimation(.easeOut(duration: 0.1)) { scale = 1.22 }
                withAnimation(.easeOut(duration: 0.35).delay(0.1)) { scale = 1 }
            }
            .accessibilityHidden(true)
    }
}
