import Charts
import SwiftUI

// Scrubbing, the same on every chart: drag across it and a thin cursor follows
// your finger, snapping to the nearest reading; a ringed dot sits on that reading
// and a small glass callout above it gives the value and the time. A light tick
// each time it moves to a new reading. Let go and it all fades away.

extension Array where Element == TimedValue {
    /// The reading nearest `date`, if one is within `window` seconds of it.
    func nearest(to date: Date?, within window: TimeInterval = .infinity) -> TimedValue? {
        guard let date else { return nil }
        return self.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            .flatMap { abs($0.date.timeIntervalSince(date)) <= window ? $0 : nil }
    }
}

/// The value and the time it was read, in a small glass capsule.
struct ScrubCallout: View {
    let value: String
    var unit: String? = nil
    let caption: String
    var tint: Color = Palette.textPrimary

    var body: some View {
        VStack(spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Palette.textPrimary)
                if let unit {
                    Text(unit)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            Text(caption)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(Palette.textSecondary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .scrubGlass()
        .fixedSize()
        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
    }
}

/// The cursor and the dot for one scrubbed reading. With `callout`, the callout
/// rides above the plot at the cursor, kept inside the chart's width.
struct ScrubMarks<Callout: View>: ChartContent {
    let reading: TimedValue
    var tint: Color
    /// Bars and day charts place marks by calendar unit; match it so the cursor
    /// lands in the middle of the bar.
    var unit: Calendar.Component? = nil
    /// Bars have no dot: the bar itself lights up.
    var dot = true
    @ViewBuilder var callout: () -> Callout

    var body: some ChartContent {
        if let unit {
            RuleMark(x: .value("scrub", reading.date, unit: unit))
                .foregroundStyle(Palette.textSecondary)
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .annotation(position: .top, spacing: 6,
                            overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) { callout() }
            if dot {
                PointMark(x: .value("scrub", reading.date, unit: unit), y: .value("value", reading.value))
                    .symbol { ScrubDot(tint: tint) }
            }
        } else {
            RuleMark(x: .value("scrub", reading.date))
                .foregroundStyle(Palette.textSecondary)
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .annotation(position: .top, spacing: 6,
                            overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) { callout() }
            if dot {
                PointMark(x: .value("scrub", reading.date), y: .value("value", reading.value))
                    .symbol { ScrubDot(tint: tint) }
            }
        }
    }
}

extension ScrubMarks where Callout == EmptyView {
    init(reading: TimedValue, tint: Color, unit: Calendar.Component? = nil, dot: Bool = true) {
        self.init(reading: reading, tint: tint, unit: unit, dot: dot) { EmptyView() }
    }
}

/// A filled dot in the series colour, ringed in the card colour so it lifts off the line.
struct ScrubDot: View {
    let tint: Color
    var body: some View {
        Circle()
            .fill(tint)
            .frame(width: 9, height: 9)
            .padding(2.5)
            .background(Circle().fill(Palette.surface))
    }
}

extension View {
    /// A light tick each time the scrub moves to a new reading. (The callout
    /// floats over whatever sits above the chart, so charts keep their height.)
    func scrubFeedback<Key: Equatable>(_ key: Key?) -> some View {
        #if os(iOS)
        sensoryFeedback(.selection, trigger: key) { old, new in old != nil && new != nil }
        #else
        self
        #endif
    }

    /// Liquid Glass where the OS has it (the Mac app shares this file).
    @ViewBuilder func scrubGlass() -> some View {
        if #available(iOS 26, macOS 26, *) {
            glassEffect(.regular, in: .rect(cornerRadius: 12))
        } else {
            background(.regularMaterial, in: .rect(cornerRadius: 12))
        }
    }

    /// A horizontal scrub on a custom-drawn chart: reports the finger's x while a
    /// sideways drag is under way and nil when it ends. Vertical drags are left to
    /// the scroll view.
    func horizontalScrub(_ x: Binding<CGFloat?>) -> some View {
        modifier(HorizontalScrub(x: x))
    }
}

private struct HorizontalScrub: ViewModifier {
    @Binding var x: CGFloat?
    @State private var axis: Axis?

    func body(content: Content) -> some View {
        content
            .contentShape(.rect)
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        if axis == nil {
                            axis = abs(value.translation.width) > abs(value.translation.height) ? .horizontal : .vertical
                        }
                        if axis == .horizontal { x = value.location.x }
                    }
                    .onEnded { _ in
                        axis = nil
                        withAnimation(Motion.quick) { x = nil }
                    })
    }
}
