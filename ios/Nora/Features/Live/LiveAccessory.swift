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
                HeartDot(beat: live.beatCount, active: model.isShowingLiveHeartRate)
                if let bpm = live.bpm {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text("\(Int(bpm.rounded()))")
                                .font(.system(size: 17, weight: .semibold).monospacedDigit())
                                .contentTransition(.numericText())
                            Text("bpm").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        }
                        if let date = live.lastReadingAt,
                           placement == .inline || !model.isShowingLiveHeartRate || live.stress == nil {
                            LiveReadingAge(date: date, compact: true)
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
                    Text(model.mode == .ring && model.connection.liveEnabled || live.isActive
                         ? model.liveStatusLabel : "Live heart rate")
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

struct LiveReadingAge: View {
    let date: Date
    var compact = false

    var body: some View {
        TimelineView(.periodic(from: date, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(date)))
            age(seconds)
                .accessibilityLabel(Text("Updated \(date.formatted(.relative(presentation: .named, unitsStyle: .wide)))"))
        }
    }

    private func age(_ seconds: Int) -> Text {
        switch seconds {
        case 0: return compact ? Text("Just now") : Text("Updated just now")
        case 1..<60: return compact ? Text("\(seconds)s ago") : Text("Updated \(seconds)s ago")
        case 60..<3_600:
            return compact ? Text("\(seconds / 60)m ago") : Text("Updated \(seconds / 60)m ago")
        case 3_600..<86_400:
            return compact ? Text("\(seconds / 3_600)h ago") : Text("Updated \(seconds / 3_600)h ago")
        default: return compact ? Text("\(seconds / 86_400)d ago") : Text("Updated \(seconds / 86_400)d ago")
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
