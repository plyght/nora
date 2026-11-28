import ActivityKit
import SwiftUI
import WidgetKit

@main
struct NoraWidgetsBundle: WidgetBundle {
    var body: some Widget {
        LiveHeartActivity()
    }
}

private let heart = Color(red: 0.92, green: 0.64, blue: 0.68)
private let stressTint = Color(red: 0.93, green: 0.55, blue: 0.49) // Palette.stress (coral)

private func accent(_ hex: UInt32) -> Color {
    Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
          blue: Double(hex & 0xFF) / 255)
}

struct LiveHeartActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LiveHeartAttributes.self) { context in
            LockScreenView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let isLive = context.state.streaming && !context.isStale
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label {
                        Text(isLive ? "Live" : "Last reading").font(.system(size: 13, weight: .semibold))
                    } icon: {
                        Image(systemName: isLive ? "heart.fill" : "heart").foregroundStyle(heart)
                    }
                    .padding(.leading, 6)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let s = context.state.stress {
                        Text("Stress \(s)").font(.system(size: 13, weight: .medium)).foregroundStyle(stressTint)
                            .contentTransition(.numericText(value: Double(s)))
                            .padding(.trailing, 6)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(context.state.bpm)")
                            .font(.system(size: 44, weight: .semibold).monospacedDigit())
                            .contentTransition(.numericText(value: Double(context.state.bpm)))
                        Text("bpm").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                        Spacer()
                        if let hrv = context.state.hrv {
                            VStack(alignment: .trailing, spacing: 0) {
                                Text("\(hrv) ms").font(.system(size: 17, weight: .semibold).monospacedDigit())
                                    .contentTransition(.numericText(value: Double(hrv)))
                                Text("HRV").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                }
            } compactLeading: {
                Image(systemName: isLive ? "heart.fill" : "heart").foregroundStyle(heart)
            } compactTrailing: {
                Text("\(context.state.bpm)")
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .contentTransition(.numericText(value: Double(context.state.bpm)))
            } minimal: {
                Text("\(context.state.bpm)").font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .contentTransition(.numericText(value: Double(context.state.bpm)))
            }
            .keylineTint(accent(context.attributes.accentHex))
        }
    }
}

private struct LockScreenView: View {
    let context: ActivityViewContext<LiveHeartAttributes>

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle().stroke(accent(context.attributes.accentHex).opacity(0.35), lineWidth: 4)
                Image(systemName: "heart.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(heart)
            }
            .frame(width: 48, height: 48)

            HStack(alignment: .firstTextBaseline, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(context.state.bpm)")
                            .font(.system(size: 34, weight: .semibold).monospacedDigit())
                            .contentTransition(.numericText(value: Double(context.state.bpm)))
                        Text("bpm").font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                    }
                    Text(context.state.streaming && !context.isStale ? "Live from your ring" : "Last ring reading")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    if let hrv = context.state.hrv {
                        stat("\(hrv) ms", "HRV", reading: hrv)
                    }
                    if let s = context.state.stress {
                        stat("\(s)", "Stress", reading: s).foregroundStyle(stressTint)
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(18)
    }

    private func stat(_ value: String, _ label: String, reading: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 15, weight: .semibold).monospacedDigit())
                .contentTransition(.numericText(value: Double(reading)))
        }
    }
}
