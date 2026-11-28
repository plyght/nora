import SwiftUI

/// Lives in the tab bar's bottom accessory slot — like Now Playing, but for your
/// heart. Idle: an invitation to go live. Streaming: current BPM, beating.
struct LiveAccessory: View {
    let open: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        let live = model.live
        let isLive = model.isShowingLiveHeartRate
        let resting = model.mode == .ring && model.connection.sleepThrottled
        Button(action: open) {
            HStack(spacing: 10) {
                if resting {
                    Image(systemName: "moon.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Palette.sleep)
                        .accessibilityHidden(true)
                    Text("Resting while you sleep")
                        .font(.system(size: 15, weight: .medium))
                        .lineLimit(1)
                } else {
                    HeartDot(beat: live.beatCount, active: isLive)
                }
                if resting {
                    EmptyView()
                } else if let bpm = live.bpm {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text("\(Int(bpm.rounded()))")
                                .font(.system(size: 17, weight: .semibold).monospacedDigit())
                                .liveMetricAnimation(Int(bpm.rounded()))
                            Text("bpm").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        }
                        // Inline there's room for the number only.
                        if placement != .inline {
                            if isLive, let s = live.stress {
                                HStack(alignment: .firstTextBaseline, spacing: 3) {
                                    Text("Stress").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                                    Text("\(Int(s.rounded()))")
                                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                                        .liveMetricAnimation(Int(s.rounded()))
                                }
                            } else if !isLive, let date = live.lastReadingAt {
                                LiveReadingAge(date: date, isLive: false, compact: true)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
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
    }
}

/// How old the last reading is, said calmly. Nothing while streaming (the number
/// is the news); otherwise "Just now", "2 min ago", then the clock time. Changes
/// once a minute at most, so nothing ticks.
struct LiveReadingAge: View {
    let date: Date
    let isLive: Bool
    var compact = false

    var body: some View {
        if !isLive {
            TimelineView(.everyMinute) { context in
                text(at: context.date)
                    .accessibilityLabel(Text("Updated \(date.formatted(.relative(presentation: .named, unitsStyle: .wide)))"))
            }
        }
    }

    private func text(at now: Date) -> Text {
        let minutes = max(0, Int(now.timeIntervalSince(date))) / 60
        switch minutes {
        case 0: return Text(compact ? "Just now" : "Updated just now")
        case 1..<60: return compact ? Text("\(minutes) min ago") : Text("Updated \(minutes) min ago")
        default:
            let clock = Calendar.current.isDate(date, inSameDayAs: now)
                ? date.formatted(.dateTime.hour().minute())
                : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            return compact ? Text(clock) : Text("Last reading at \(clock)")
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
