import SwiftUI

// MARK: - Card

/// The content surface. Solid, not glass: glass is reserved for chrome that floats
/// over content (tab bar, toolbars, sheets). A hairline top edge catches light.
struct Card<Content: View>: View {
    var padding: CGFloat = 18
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: .rect(cornerRadius: 24, style: .continuous))
    }
}

// MARK: - Section header

struct SectionHeader: View {
    let title: String
    var detail: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(NoraFont.title).foregroundStyle(Palette.textPrimary)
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
                Text("\(abs(percent), specifier: "%.0f")% vs baseline")
            }
            .font(NoraFont.caption)
            .foregroundStyle(good ? Palette.textSecondary : Palette.attention)
        }
    }
}

// MARK: - Metric tile

/// A compact metric: label, figure, tiny trend. Used in 2-up grids.
struct MetricTile: View {
    let metric: Metric
    let label: String
    let value: String
    var unit: String?
    var series: [Double] = []
    var footnote: String?

    var body: some View {
        Card(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: metric.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(metric.tint)
                    Text(label).sectionLabel()
                }
                Figure(value: value, unit: unit, size: 28)
                if series.count > 1 {
                    Sparkline(values: series, color: metric.tint)
                        .frame(height: 28)
                }
                if let footnote {
                    Text(footnote).font(NoraFont.caption).foregroundStyle(Palette.textTertiary)
                }
            }
        }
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
