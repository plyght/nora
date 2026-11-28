import SwiftUI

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
