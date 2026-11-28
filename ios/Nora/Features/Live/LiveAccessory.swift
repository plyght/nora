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
                                .liveMetricAnimation(Int(bpm.rounded()))
                            Text("bpm").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        }
                        if let date = live.lastReadingAt,
                           placement == .inline || !model.isShowingLiveHeartRate || live.stress == nil {
                            LiveReadingAge(date: date, isLive: model.isShowingLiveHeartRate, compact: true)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if let s = live.stress {
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text("Stress").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                                Text("\(Int(s.rounded()))")
                                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                                    .liveMetricAnimation(Int(s.rounded()))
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
        }
        .buttonStyle(.plain)
        .onChange(of: placement, initial: true) { _, placement in
            onPlacementChange(placement == .inline)
        }
    }
}

struct LiveReadingAge: View {
    let date: Date
    let isLive: Bool
    var compact = false

    var body: some View {
        if isLive {
            Text(compact ? "Live" : "Updated just now")
        } else {
            TimelineView(LiveReadingAgeSchedule(readingDate: date)) { context in
                let seconds = max(0, Int(context.date.timeIntervalSince(date)))
                age(seconds)
                    .accessibilityLabel(Text("Updated \(date.formatted(.relative(presentation: .named, unitsStyle: .wide)))"))
            }
        }
    }

    private func age(_ seconds: Int) -> Text {
        switch seconds {
        case 0..<5: return compact ? Text("Just now") : Text("Updated just now")
        case 5..<60:
            let elapsed = seconds / 5 * 5
            return compact ? Text("\(elapsed)s ago") : Text("Updated \(elapsed)s ago")
        case 60..<3_600:
            return compact ? Text("\(seconds / 60)m ago") : Text("Updated \(seconds / 60)m ago")
        case 3_600..<86_400:
            return compact ? Text("\(seconds / 3_600)h ago") : Text("Updated \(seconds / 3_600)h ago")
        default: return compact ? Text("\(seconds / 86_400)d ago") : Text("Updated \(seconds / 86_400)d ago")
        }
    }
}

private nonisolated struct LiveReadingAgeSchedule: TimelineSchedule {
    let readingDate: Date

    func entries(from startDate: Date, mode: Mode) -> some Sequence<Date> {
        sequence(first: startDate) { previous in
            let elapsed = max(0, previous.timeIntervalSince(readingDate))
            let interval: TimeInterval
            switch elapsed {
            case ..<60: interval = mode == .lowFrequency ? 60 : 5
            case ..<3_600: interval = 60
            case ..<86_400: interval = 3_600
            default: interval = 86_400
            }
            return readingDate.addingTimeInterval(((elapsed / interval).rounded(.down) + 1) * interval)
        }
    }
}

extension View {
    func liveMetricAnimation(_ reading: Int?) -> some View {
        modifier(LiveMetricAnimation(reading: reading))
    }
}

private struct LiveMetricAnimation: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let reading: Int?

    func body(content: Content) -> some View {
        content
            .contentTransition(reduceMotion ? .identity : .numericText(value: Double(reading ?? 0)))
            .animation(reduceMotion ? nil : Motion.quick, value: reading)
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
