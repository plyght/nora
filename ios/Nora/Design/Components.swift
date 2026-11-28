import SwiftUI

// MARK: - Layout tokens

/// Spacing and shape tokens shared by every screen, on a 4/8 pt grid.
enum Layout {
    /// Screen edge to cards and charts.
    static let gutter: CGFloat = 16
    /// Screen edge to headings and running text (gutter + section header inset).
    static let textInset: CGFloat = 20
    /// Inside every card and tile.
    static let cardPadding: CGFloat = 16
    static let cardRadius: CGFloat = 24
    /// Between tiles in a grid.
    static let tileSpacing: CGFloat = 12
    /// A section header to the card under it.
    static let headerGap: CGFloat = 12
    /// Between rows stacked inside one card (contributors, signals).
    static let rowSpacing: CGFloat = 16
}

/// Chart styling tokens, so every chart draws with the same hand.
enum ChartStyle {
    static let lineWidth: CGFloat = 1.8
    static var line: StrokeStyle { StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round) }
    static let axisLabel = Palette.textSecondary
    static let gridLine = Palette.hairline
    /// Baselines and goals drawn across a chart: readable, not a hairline.
    static let reference = Palette.textSecondary.opacity(0.75)
    static var referenceLine: StrokeStyle { StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [1.5, 5]) }

    /// A y-domain that pads `values` to whole steps, so axis ticks land on round
    /// numbers and never stray outside what the metric can be (`bounds`).
    static func niceDomain(_ values: [Double], step: Double, bounds: ClosedRange<Double>? = nil) -> ClosedRange<Double> {
        let lo0 = values.min() ?? 0, hi0 = values.max() ?? step
        var lo = (lo0 / step).rounded(.down) * step
        var hi = (hi0 / step).rounded(.up) * step
        if hi - lo < step { hi = lo + step }
        if hi0 >= hi { hi += step }
        if lo0 <= lo, lo0 > 0 { lo -= step }
        if let bounds {
            lo = max(lo, bounds.lowerBound)
            hi = min(hi, bounds.upperBound)
            if hi <= lo { hi = min(lo + step, bounds.upperBound); lo = min(lo, hi - step) }
        }
        return lo...hi
    }
}

// MARK: - Card

/// The content surface. Solid, not glass: glass is reserved for chrome that floats
/// over content (tab bar, toolbars, sheets). A hairline top edge catches light.
struct Card<Content: View>: View {
    var padding: CGFloat = Layout.cardPadding
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: .rect(cornerRadius: Layout.cardRadius, style: .continuous))

    }
}

// MARK: - Section header

struct SectionHeader: View {
    let title: String
    var detail: String?
    var action: (() -> Void)?
    @Environment(\.askNora) private var askNora

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            // On a tab with Ask Nora, the title is the way in: tap it to ask about
            // this section (the dropdown hangs right under the title).
            Text(title).font(NoraFont.title).foregroundStyle(Palette.textPrimary)
                .askNoraOnTap(askNora)
            Spacer()
            if let detail {
                if let action {
                    Button(action: action) {
                        HStack(spacing: 4) {
                            Text(detail)
                            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                        }
                        .font(NoraFont.caption)
                        .foregroundStyle(Palette.textSecondary)
                    }
                    .buttonStyle(.pressable)
                } else {
                    Text(detail).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                }
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - Figures

/// A number with its unit, baseline-aligned: "62 bpm".
struct Figure: View {
    let value: String
    var unit: String?
    var size: CGFloat = 34
    var color: Color = Palette.textPrimary
    /// Rolling digits on change. Off by default: only values that update in place opt in.
    var animatesValue = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(value)
                .font(NoraFont.figure(size))
                .heroTracking(size)
                .foregroundStyle(color)
                .contentTransition(animatesValue && !reduceMotion ? .numericText() : .identity)
                .animation(animatesValue && !reduceMotion ? Motion.quick : nil, value: value)
            if let unit {
                Text(unit).font(NoraFont.unit).foregroundStyle(Palette.textSecondary)
            }
        }
    }
}

/// A small coloured label: "OPTIMAL", "PAY ATTENTION".
struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.5)
            .textCase(.uppercase)
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.14), in: .capsule)
    }
}

/// Signed delta vs baseline: "↑ 6% vs baseline".
struct DeltaLabel: View {
    let percent: Double?
    /// Whether a positive change is good for this metric (HRV yes, RHR no).
    var higherIsBetter = true

    var body: some View {
        if let percent, percent.isFinite {
            let up = percent >= 0
            let good = up == higherIsBetter || abs(percent) < 2
            HStack(spacing: 3) {
                Image(systemName: up ? "arrow.up.right" : "arrow.down.right")
                    .font(.system(size: 10, weight: .bold))
                Text("\(abs(percent), specifier: "%.0f")% vs usual")
            }
            .font(NoraFont.caption.weight(.medium))
            .foregroundStyle(good ? Palette.textSecondary : Palette.attention)
        }
    }
}

// MARK: - Metric tile

/// The one tile layout used in every 2-up grid: label, figure, a trend slot and a
/// one-line note. Every slot is always laid out (empty when there is nothing to
/// show) and the tile fills its grid cell, so all tiles in a grid share one width
/// and one height whatever they hold.
struct StatTile: View {
    let label: String
    let symbol: String
    let tint: Color
    let value: String
    var unit: String?
    var series: [Double] = []
    var note: String?
    var animatesValue = false
    /// Off for tiles that never have a trend (the whole grid should agree).
    var showsTrend = true

    static let sparkHeight: CGFloat = 28

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(label).sectionLabel()
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Figure(value: value, unit: unit, size: 28, animatesValue: animatesValue)
                if showsTrend {
                    Group {
                        if series.count > 1 {
                            Sparkline(values: series, color: tint)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(height: Self.sparkHeight)
                    .accessibilityHidden(true)
                }
                Text(note ?? " ")
                    .font(NoraFont.caption)
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .accessibilityHidden(note == nil)
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxHeight: .infinity)
    }
}

/// A compact metric: label, figure, tiny trend. Used in 2-up grids.
struct MetricTile: View {
    let metric: Metric
    let label: String
    let value: String
    var unit: String?
    var series: [Double] = []
    var footnote: String?
    /// Opens this vital's detail view on tap (where the screen hosts them).
    var vital: Vital? = nil
    var day: DayRecord? = nil

    var body: some View {
        StatTile(label: label, symbol: metric.symbol, tint: metric.tint, value: value, unit: unit,
                 series: series, note: footnote)
            .modifier(VitalTap(vital: vital, day: day))
    }
}

// MARK: - Contributor row

/// One factor behind a score: label, value, status, and a thin bar.
struct ContributorRow: View {
    let title: String
    let value: String
    let fraction: Double
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(NoraFont.callout).foregroundStyle(Palette.textPrimary)
                Spacer()
                Text(value).font(NoraFont.callout.monospacedDigit()).foregroundStyle(Palette.textSecondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.hairline)
                    Capsule().fill(tint)
                        .frame(width: max(4, geo.size.width * fraction.clamped(to: 0...1)))
                }
            }
            .frame(height: 4)
        }
        .accessibilityElement(children: .combine)
    }
}

nonisolated extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}

// MARK: - Glass icon button (toolbar-style chrome)

/// A round Liquid Glass button using the system glass style, so it gets the native
/// press, highlight and morphing behaviour. Neighbouring chrome should match its
/// height rather than assume a fixed size (see LiveView's header).
struct GlassIconButton: View {
    let systemName: String
    var label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .accessibilityLabel(label)
    }
}

// MARK: - Headline and primary action

/// The two-tone headline from onboarding: a dimmed lead-in, then the point.
struct NoraHeadline: View {
    let dim: String
    let bright: String
    var size: CGFloat = 38

    var body: some View {
        Text("\(Text(dim + " ").foregroundStyle(Palette.textTertiary))\(Text(bright).foregroundStyle(Palette.textPrimary))")
            .font(.system(size: size, weight: .semibold))
            .tracking(-size * 0.021)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Nora's primary call to action: full width, prominent glass, canvas-coloured label.
struct NoraPrimaryButton: View {
    let title: String
    var busy = false
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if busy { ProgressView().tint(Palette.canvas) }
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Palette.canvas)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.extraLarge)
        .disabled(disabled || busy)
    }
}

extension String {
    /// Never breaks across lines ("5h 56m", "9,421 steps"): spaces become no-break.
    var keptTogether: String { replacingOccurrences(of: " ", with: "\u{00A0}") }
}

// MARK: - Glass selector

/// A row of options with one Liquid Glass lens marking the selection. Tap an
/// option to move the lens there, or hold and slide it across: it follows the
/// finger, lifts a little while held, and snaps to the nearest option on release.
/// The options themselves stay plain; only the lens is glass.
struct GlassSelector<Option: Hashable, Label: View>: View {
    let options: [Option]
    @Binding var selection: Option
    var height: CGFloat = 52
    /// A quiet capsule behind the row (for controls that need a visible track).
    var track = false
    @ViewBuilder var label: (Option, Bool) -> Label

    @State private var dragX: CGFloat?
    @State private var holding = false
    /// Decided on the first movement: sideways slides the lens, up/down is
    /// left to the scroll view.
    @State private var axis: Axis?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The lens following a finger, and settling when let go (tab bar feel).
    private static var follow: Animation { .interactiveSpring(response: 0.16, dampingFraction: 0.86) }
    private static var settle: Animation { .spring(response: 0.34, dampingFraction: 0.82) }

    var body: some View {
        GeometryReader { geo in
            let count = max(options.count, 1)
            let slot = geo.size.width / CGFloat(count)
            let index = options.firstIndex(of: selection) ?? 0
            let restX = slot * (CGFloat(index) + 0.5)
            let lensX = min(max(dragX ?? restX, slot / 2), geo.size.width - slot / 2)
            let lensWidth = slot - (track ? 6 : 0)
            let lensHeight = geo.size.height - (track ? 6 : 0)

            ZStack(alignment: .topLeading) {
                if track {
                    Capsule().fill(Palette.surface)
                }
                // At rest: a glass pill behind the chosen option.
                Color.clear
                    .frame(width: lensWidth, height: lensHeight)
                    .glassEffect(.regular, in: .capsule)
                    .position(x: lensX, y: geo.size.height / 2)
                    .opacity(holding ? 0 : 1)
                    .accessibilityHidden(true)

                HStack(spacing: 0) {
                    ForEach(options, id: \.self) { option in
                        let selected = option == selection
                        label(option, selected)
                            .frame(width: slot, height: geo.size.height)
                            .contentShape(.rect)
                            .onTapGesture { choose(option) }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                            .accessibilityAction { choose(option) }
                    }
                }

                // While sliding: a clear lens over the options, refracting what's
                // under it as the tab bar's does. It grows by its real size, never a
                // scale transform, which resampled the glass and softened the text.
                Color.clear
                    .frame(width: lensWidth * (holding && !reduceMotion ? 1.1 : 0.94),
                           height: lensHeight * (holding && !reduceMotion ? 1.14 : 0.94))
                    .glassEffect(.clear, in: .capsule)
                    .opacity(holding ? 1 : 0)
                    .position(x: lensX, y: geo.size.height / 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            // Slides as soon as the finger moves sideways; vertical swipes scroll.
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { drag in
                        if axis == nil {
                            axis = abs(drag.translation.width) > abs(drag.translation.height) ? .horizontal : .vertical
                        }
                        guard axis == .horizontal else { return }
                        withAnimation(Self.follow) {
                            holding = true
                            dragX = drag.location.x
                        }
                        let i = min(max(Int(drag.location.x / slot), 0), count - 1)
                        if options[i] != selection { selection = options[i] }
                    }
                    .onEnded { drag in
                        defer { axis = nil }
                        guard axis == .horizontal else { return }
                        let i = min(max(Int(drag.location.x / slot), 0), count - 1)
                        withAnimation(Self.settle) {
                            selection = options[i]
                            dragX = nil
                            holding = false
                        }
                    }
            )
        }
        .frame(height: height)
        .sensoryFeedback(.selection, trigger: selection)
    }

    private func choose(_ option: Option) {
        withAnimation(Self.settle) { selection = option }
    }
}
