import Charts
import SwiftUI

// The Mac's building blocks. Same visual language as the iPhone (ios/Nora/Design):
// solid surface cards, sentence-case section headers, tabular figures, and ring
// gauges drawn with `ArcBand` so every segment end is gently rounded, never a pill.

// MARK: - Type

/// The iPhone's type scale, re-sized for macOS where the text styles run small.
/// SF Pro only; tabular digits for anything that updates.
enum NoraFont {
    static func hero(_ size: CGFloat = 56) -> Font {
        .system(size: size, weight: .semibold).monospacedDigit()
    }

    static func figure(_ size: CGFloat = 24) -> Font {
        .system(size: size, weight: .semibold).monospacedDigit()
    }

    static let unit = Font.system(size: 12, weight: .medium)
    static let headline = Font.system(size: 15)
    static let title = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 13)
    static let callout = Font.system(size: 13)
    static let caption = Font.system(size: 11)
    static let label = Font.system(size: 12, weight: .medium)
    /// The one-sentence summary at the top of Today.
    static let digest = Font.system(size: 24, weight: .regular, design: .serif)
}

extension View {
    func heroTracking(_ size: CGFloat = 56) -> some View {
        tracking(-size * 0.015)
    }

    func sectionLabel() -> some View {
        font(NoraFont.label).foregroundStyle(Palette.textSecondary)
    }
}

// MARK: - Scores

nonisolated enum DesktopScore: String, CaseIterable, Identifiable {
    case readiness = "Readiness"
    case sleep = "Sleep"
    case activity = "Activity"

    var id: Self {
        self
    }

    var tint: Color {
        switch self {
        case .readiness: Palette.readiness
        case .sleep: Palette.sleep
        case .activity: Palette.activity
        }
    }

    func value(for day: DayRecord) -> Score {
        switch self {
        case .readiness: day.readiness
        case .sleep: day.availableSleepScore
        case .activity: day.activityScore
        }
    }
}

// MARK: - Card

/// A section: a sentence-case header above a solid card, as on the iPhone.
struct DataCard<Content: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var content: Content

    init(_ title: String, detail: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.detail = detail
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !title.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(NoraFont.title).foregroundStyle(Palette.textPrimary)
                    Spacer()
                    if let detail {
                        Text(detail).font(NoraFont.caption.monospacedDigit()).foregroundStyle(Palette.textSecondary)
                    }
                }
                .padding(.horizontal, 2)
            }
            VStack(alignment: .leading, spacing: 14) { content }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.surface, in: .rect(cornerRadius: 16, style: .continuous))
        }
    }
}

// MARK: - Figures

/// A figure beside a hero gauge: "7h 12m / In bed".
struct HeroStat: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 18, weight: .semibold).monospacedDigit())
                .foregroundStyle(Palette.textPrimary)
            Text(title).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A compact metric for the vitals grid: hue-tinted symbol, label, figure, tiny trend.
struct MetricTile: View {
    let symbol: String
    let tint: Color
    let label: String
    let value: String
    var unit: String?
    var series: [Double] = []
    var footnote: String?
    /// Opens this vital's detail sheet on click (where the window hosts it).
    var vital: Vital? = nil
    @Environment(\.openVital) private var openVital

    var body: some View {
        if let vital, let openVital {
            Button { openVital(vital) } label: { tile.contentShape(.rect(cornerRadius: 16)) }
                .buttonStyle(.plain)
                .help("Show \(vital.title.lowercased())")
        } else {
            tile
        }
    }

    private var tile: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(label).sectionLabel()
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(NoraFont.figure(24)).heroTracking(24).foregroundStyle(Palette.textPrimary)
                if let unit { Text(unit).font(NoraFont.unit).foregroundStyle(Palette.textSecondary) }
            }
            if series.count > 1 {
                Sparkline(values: series, color: tint).frame(height: 24)
            }
            if let footnote {
                Text(footnote).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: .rect(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// One factor behind a score: label, value, and a thin bar.
struct ContributorRow: View {
    let contributor: Contributor
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(contributor.title).font(NoraFont.callout).foregroundStyle(Palette.textPrimary)
                Spacer()
                Text(contributor.value).font(NoraFont.callout.monospacedDigit()).foregroundStyle(Palette.textSecondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5).fill(tint.opacity(0.14))
                    RoundedRectangle(cornerRadius: 1.5).fill(tint)
                        .frame(width: max(3, geo.size.width * contributor.fraction.clamped(to: 0 ... 1)))
                }
            }
            .frame(height: 4)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(contributor.status.0)
    }
}

struct Contributors: View {
    let values: [Contributor]
    var title = "Contributors"
    var tint: Color

    var body: some View {
        if !values.isEmpty {
            DataCard(title) {
                VStack(spacing: 16) {
                    ForEach(values) { ContributorRow(contributor: $0, tint: tint) }
                }
            }
        }
    }
}

// MARK: - Ring gauges

/// A single ring: track plus a rounded-end `ArcBand` fill.
struct RingGauge<Center: View>: View {
    let progress: Double
    let tint: Color
    var lineWidth: CGFloat = 12
    @ViewBuilder var center: Center
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Double = 0

    var body: some View {
        ZStack {
            Circle()
                .inset(by: lineWidth / 2)
                .stroke(tint.opacity(0.14), lineWidth: lineWidth)
            ArcBand(start: 0, end: max(0.004, progress.clamped(to: 0 ... 1) * shown), thickness: lineWidth)
                .fill(tint)
            center
        }
        .onAppear {
            withAnimation(Motion.adaptive(Motion.reveal, reduceMotion: reduceMotion)) { shown = 1 }
        }
    }
}

/// The day's three scores as nested rings: readiness outside, then sleep, then
/// activity. The focused score's number sits in the centre; click a ring to focus it.
struct ScoreRings: View {
    let day: DayRecord
    @Binding var focus: DesktopScore
    var size: CGFloat = 200
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Double = 0

    private var band: CGFloat {
        size * 0.075
    }

    private var gap: CGFloat {
        size * 0.022
    }

    var body: some View {
        ZStack {
            ForEach(Array(DesktopScore.allCases.enumerated()), id: \.element) { index, score in
                let inset = CGFloat(index) * (band + gap)
                let progress = Double(score.value(for: day).value ?? 0) / 100
                ZStack {
                    Circle()
                        .inset(by: inset + band / 2)
                        .stroke(score.tint.opacity(0.14), lineWidth: band)
                    ArcBand(start: 0, end: max(0.004, progress * shown), thickness: band)
                        .fill(score.tint)
                        .padding(inset)
                }
                .contentShape(Circle().inset(by: inset))
                .onTapGesture { withAnimation(Motion.standard) { focus = score } }
            }
            let inner = size - CGFloat(DesktopScore.allCases.count) * (band + gap) * 2
            VStack(spacing: 1) {
                Text(focus.value(for: day).value.map(String.init) ?? "–")
                    .font(NoraFont.hero(inner * 0.34))
                    .heroTracking(inner * 0.34)
                    .foregroundStyle(Palette.textPrimary)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                Text(focus.rawValue)
                    .font(NoraFont.caption.weight(.medium))
                    .foregroundStyle(Palette.textSecondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(width: inner * 0.78)
        }
        .frame(width: size, height: size)
        .animation(Motion.standard, value: focus)
        .onAppear {
            withAnimation(Motion.adaptive(Motion.reveal, reduceMotion: reduceMotion)) { shown = 1 }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DesktopScore.allCases.map { score in
            "\(score.rawValue) \(score.value(for: day).value.map(String.init) ?? "unavailable")"
        }.joined(separator: ", "))
    }
}

/// The three scores as rows beside the rings; the focused one is raised.
struct ScoreSwitcher: View {
    let day: DayRecord
    @Binding var focus: DesktopScore

    var body: some View {
        VStack(spacing: 4) {
            ForEach(DesktopScore.allCases) { score in
                let value = score.value(for: day)
                Button {
                    withAnimation(Motion.standard) { focus = score }
                } label: {
                    HStack(spacing: 12) {
                        RingGauge(progress: Double(value.value ?? 0) / 100, tint: score.tint, lineWidth: 4) { EmptyView() }
                            .frame(width: 22, height: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(score.rawValue).font(NoraFont.callout.weight(.medium)).foregroundStyle(Palette.textPrimary)
                            Text(value.verdict).font(NoraFont.caption).foregroundStyle(Palette.textSecondary)
                        }
                        Spacer(minLength: 8)
                        Text(value.value.map(String.init) ?? "–")
                            .font(.system(size: 17, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Palette.textPrimary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background {
                        if focus == score {
                            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.surfaceRaised)
                        }
                    }
                    .contentShape(.rect(cornerRadius: 12))
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("\(score.rawValue) \(value.value.map(String.init) ?? "unavailable"), \(value.verdict)")
                .accessibilityAddTraits(focus == score ? .isSelected : [])
            }
        }
    }
}

/// A score split into its contributors around a 270° arc: each segment is one
/// factor, sized by its weight and filled by how well it did. Hover a segment to
/// read it in the centre.
struct ContributorGauge<Center: View>: View {
    let segments: [Contributor]
    var weights: [Double]?
    let tint: Color
    var diameter: CGFloat = 190
    var lineWidth: CGFloat = 14
    @ViewBuilder var center: Center

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Double = 0
    @State private var hovered: Int?

    private let sweep = 0.75
    private let origin = Angle.degrees(135)
    private let gapFraction = 0.018

    var body: some View {
        let layout = spans
        ZStack {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let span = layout[index]
                ArcBand(start: sweep * span.from, end: sweep * (span.from + span.length),
                        thickness: lineWidth, origin: origin)
                    .fill(tint.opacity(0.14))
                ArcBand(start: sweep * span.from,
                        end: sweep * (span.from + span.length * segment.fraction.clamped(to: 0.02 ... 1) * shown),
                        thickness: lineWidth, origin: origin)
                    .fill(shade(index))
                    .opacity(hovered == nil || hovered == index ? 1 : 0.3)
            }
            if let hovered, segments.indices.contains(hovered) {
                let segment = segments[hovered]
                VStack(spacing: 3) {
                    Text(segment.value)
                        .font(NoraFont.hero(30))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text(segment.title).font(NoraFont.label).foregroundStyle(Palette.textSecondary)
                    Text(segment.status.0).font(NoraFont.caption.weight(.semibold)).foregroundStyle(segment.status.1)
                }
                .frame(maxWidth: diameter * 0.62)
                .transition(.opacity)
            } else {
                center.transition(.opacity)
            }
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle())
        .onContinuousHover { phase in
            switch phase {
            case let .active(location): pick(location)
            case .ended: hovered = nil
            }
        }
        .animation(Motion.quick, value: hovered)
        .onAppear {
            withAnimation(Motion.adaptive(Motion.reveal, reduceMotion: reduceMotion)) { shown = 1 }
        }
        .accessibilityElement(children: .combine)
    }

    private var spans: [(from: Double, length: Double)] {
        let raw = weights.flatMap { $0.count == segments.count ? $0 : nil } ?? Array(repeating: 1, count: segments.count)
        let total = raw.reduce(0, +)
        let normalized = total > 0 ? raw.map { $0 / total } : raw
        let usable = 1 - gapFraction * Double(max(segments.count - 1, 0))
        var cursor = 0.0
        return normalized.map { weight in
            defer { cursor += weight * usable + gapFraction }
            return (cursor, weight * usable)
        }
    }

    private func pick(_ point: CGPoint) {
        let middle = diameter / 2
        var angle = atan2(point.y - middle, point.x - middle) * 180 / .pi - origin.degrees
        while angle < 0 { angle += 360 }
        let along = angle / 360 / sweep
        guard along <= 1.02 else {
            hovered = nil
            return
        }
        let index = spans.firstIndex { along <= $0.from + $0.length + gapFraction }
        if hovered != index { hovered = index }
    }

    /// Distinct steps of the hue, lighter to deeper, so neighbours read as separate factors.
    private func shade(_ index: Int) -> Color {
        let step = segments.count > 1 ? Double(index) / Double(segments.count - 1) : 0
        return step < 0.5
            ? tint.mix(with: .white, by: 0.35 * (0.5 - step) * 2)
            : tint.mix(with: .black, by: 0.35 * (step - 0.5) * 2)
    }
}

/// The weakest factor behind a score, in one quiet line.
struct ContributorHint: View {
    let segments: [Contributor]

    var body: some View {
        if let weakest = segments.min(by: { $0.fraction < $1.fraction }) {
            let lead = Text("Held back by ").foregroundStyle(Palette.textSecondary)
            let factor = Text(weakest.title.lowercased()).foregroundStyle(Palette.textPrimary)
            Text("\(lead)\(factor)")
                .font(NoraFont.caption)
                .lineLimit(1)
        }
    }
}

// MARK: - Digest

/// One sentence about the day, in the voice of a calm friend: secondary connective
/// words, primary facts, a small inline symbol. Mirrors the iPhone's Today digest.
/// The page's sentence, written by hand on the iPhone (Sentences.swift): Today's
/// day, Sleep's night, Activity's movement. **Figures** bright, {icons} inline.
struct Digest: View {
    let markup: String
    @State private var resolved: Double = 0

    init(day: DayRecord, baselines: Baselines) {
        markup = Sentences.today(day, baselines: baselines)
    }

    init(markup: String) {
        self.markup = markup
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        sentence
            .textRenderer(LineResolveRenderer(progress: reduceMotion ? 1 : resolved))
            .font(NoraFont.digest)
            .tracking(-0.2)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 620, alignment: .leading)
            .onAppear {
                withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 1.4)) { resolved = 1 }
            }
            .onChange(of: day.id) {
                resolved = 0
                withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 1.1)) { resolved = 1 }
            }
            .accessibilityElement(children: .combine)
    }

    /// The iPhone's own day sentence (Sentences.swift, copied in by the build), so
    /// both apps say the same thing: **figures** bright, {icons} inline.
    private var sentence: Text {
        Self.render(markup)
    }

    static func render(_ markup: String) -> Text {
        var result = Text(verbatim: "")
        var rest = Substring(markup)
        while !rest.isEmpty {
            if rest.hasPrefix("**"), let end = rest.dropFirst(2).range(of: "**") {
                result = Text("\(result)\(Text(String(rest[rest.index(rest.startIndex, offsetBy: 2)..<end.lowerBound])).foregroundStyle(Palette.textPrimary))")
                rest = rest[end.upperBound...]
            } else if rest.hasPrefix("{"), let close = rest.firstIndex(of: "}") {
                let name = String(rest[rest.index(after: rest.startIndex)..<close])
                result = Text("\(result)\(Text(Image(systemName: symbol(name))).foregroundStyle(tint(name)))")
                rest = rest[rest.index(after: close)...]
            } else {
                let next = rest.dropFirst().firstIndex { $0 == "*" || $0 == "{" } ?? rest.endIndex
                result = Text("\(result)\(Text(String(rest[..<next])).foregroundStyle(Palette.textSecondary))")
                rest = rest[next...]
            }
        }
        return result
    }

    private static func symbol(_ name: String) -> String {
        switch name {
        case "sleep": "moon.fill"
        case "heart": "heart.fill"
        case "hrv": "waveform.path.ecg"
        case "readiness": "leaf.fill"
        case "activity": "flame.fill"
        case "steps": "figure.walk"
        case "temp": "thermometer.medium"
        case "stress": "wind"
        case "oxygen": "drop.fill"
        default: "circle.fill"
        }
    }

    private static func tint(_ name: String) -> Color {
        switch name {
        case "sleep": Palette.sleep
        case "heart": Palette.heart
        case "hrv", "readiness": Palette.readiness
        case "activity", "steps": Palette.activity
        case "temp": Palette.temperature
        case "stress": Palette.stress
        case "oxygen": Palette.oxygen
        default: Palette.textSecondary
        }
    }
}

// MARK: - Charts

struct TimeSeries: View {
    let series: [TimedValue]
    let tint: Color
    var unit: String?
    var baseline: Double?
    var bars = false
    var emphasizes: Date?
    var digits = 0
    var height: CGFloat = 120
    /// One value per day (trends): marks centre in their day, the axis spans the
    /// whole range ending today, and dates read without a time.
    var dailySpan: Int? = nil
    @State private var selection: Date?

    var body: some View {
        if series.isEmpty {
            Text("No readings").font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
                .frame(minHeight: 44, alignment: .leading)
        } else {
            let ordered = series.sorted { $0.date < $1.date }
            let selected: TimedValue? = selection.flatMap { time in
                if dailySpan != nil || bars {
                    return ordered.first { Calendar.current.isDate($0.date, inSameDayAs: time) }
                }
                return ordered.min { abs($0.date.timeIntervalSince(time)) < abs($1.date.timeIntervalSince(time)) }
            }
            let daily = dailySpan != nil || bars
            VStack(alignment: .leading, spacing: 8) {
                if let shown = selected ?? ordered.last {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(Format.number(shown.value, digits: digits) + (unit.map { " " + $0 } ?? ""))
                            .font(.system(size: 15, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Palette.textPrimary)
                        Text(shown.date, format: daily ? .dateTime.weekday(.abbreviated).month(.abbreviated).day()
                            : .dateTime.month(.abbreviated).day().hour().minute())
                            .font(NoraFont.caption)
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .contentTransition(.numericText())
                }
                chart(ordered, selected: selected, daily: daily)
                    .frame(height: height)
            }
        }
    }

    @ChartContentBuilder
    private func marks(_ ordered: [TimedValue], daily: Bool) -> some ChartContent {
        ForEach(Array(ordered.enumerated()), id: \.offset) { _, point in
            if bars {
                BarMark(x: .value("Day", point.date, unit: .day), y: .value("Reading", point.value))
                    .foregroundStyle(tint.opacity(emphasizes == nil || sameDay(point.date, emphasizes) ? 1 : 0.4))
                    .clipShape(.rect(cornerRadius: 3))
            } else if daily {
                LineMark(x: .value("Day", point.date, unit: .day), y: .value("Reading", point.value))
                    .interpolationMethod(.monotone)
                    .lineStyle(ChartStyle.line)
                    .foregroundStyle(tint)
                // A dot per day, so one night (or a gap) still shows.
                PointMark(x: .value("Day", point.date, unit: .day), y: .value("Reading", point.value))
                    .foregroundStyle(tint)
                    .symbolSize(ordered.count < 4 ? 40 : 16)
            } else if ordered.count == 1 {
                PointMark(x: .value("Time", point.date), y: .value("Reading", point.value))
                    .foregroundStyle(tint)
            } else {
                LineMark(x: .value("Time", point.date), y: .value("Reading", point.value))
                    .interpolationMethod(.monotone)
                    .lineStyle(ChartStyle.line)
                    .foregroundStyle(tint)
            }
        }
    }

    private func chart(_ ordered: [TimedValue], selected: TimedValue?, daily: Bool) -> some View {
        Chart {
            if let baseline {
                RuleMark(y: .value("Usual", baseline))
                    .lineStyle(ChartStyle.referenceLine)
                    .foregroundStyle(ChartStyle.reference)
            }
            marks(ordered, daily: daily)
            if let selected {
                ScrubMarks(reading: selected, tint: tint, unit: daily ? .day : nil, dot: !bars)
            }
        }
        .chartXSelection(value: $selection)
        .chartXScale(domain: xDomain(ordered))
        .chartYScale(domain: yDomain(ordered))
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                AxisValueLabel(format: FloatingPointFormatStyle<Double>.number.precision(.fractionLength(digits)))
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .chartXAxis {
            if daily {
                AxisMarks(values: .stride(by: .day, count: (dailySpan ?? ordered.count) > 14 ? 7 : 3)) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true)
                        .foregroundStyle(Palette.textSecondary)
                }
            } else {
                AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                    AxisValueLabel().foregroundStyle(Palette.textSecondary)
                }
            }
        }
    }

    /// Daily charts span the whole range in whole days, ending with today's, so a
    /// short history sits at the right with room to grow.
    private func xDomain(_ ordered: [TimedValue]) -> ClosedRange<Date> {
        let first = ordered.first?.date ?? .now, last = ordered.last?.date ?? .now
        guard dailySpan != nil || bars else {
            return first < last ? first...last : first.addingTimeInterval(-1800)...last.addingTimeInterval(1800)
        }
        let calendar = Calendar.current
        let end = calendar.startOfDay(for: last)
        let span = max(dailySpan ?? ordered.count, 7)
        let start = calendar.date(byAdding: .day, value: -(span - 1), to: end) ?? end
        return start...(calendar.date(byAdding: .day, value: 1, to: end) ?? end)
    }

    /// Whole, readable steps (never 60.5 bpm), wide enough that one value or a flat
    /// week doesn't fill the chart top to bottom; bars start at zero.
    private func yDomain(_ ordered: [TimedValue]) -> ClosedRange<Double> {
        var values = ordered.map(\.value)
        if let baseline { values.append(baseline) }
        let lo = values.min() ?? 0, hi = values.max() ?? 1
        if bars { return 0...max(hi * 1.1, 1) }
        let step = digits > 0 ? 0.5 : max(1, pow(10, (log10(max(hi - lo, 1))).rounded(.down)))
        let pad = max(step * 2, (hi - lo) * 0.15)
        let low = ((lo - pad) / step).rounded(.down) * step
        let high = ((hi + pad) / step).rounded(.up) * step
        return low...high
    }

    private func sameDay(_ date: Date, _ other: Date?) -> Bool {
        other.map { Calendar.current.isDate(date, inSameDayAs: $0) } ?? false
    }
}

struct MovementChart: View {
    let samples: [TimedValue]

    private var hours: [TimedValue] {
        let groups = Dictionary(grouping: samples) { sample in
            Calendar.current.dateInterval(of: .hour, for: sample.date)?.start ?? sample.date
        }
        return groups.map { hour, bucket in
            TimedValue(date: hour, value: bucket.map(\.value).reduce(0, +) / Double(bucket.count))
        }.sorted { $0.date < $1.date }
    }

    var body: some View {
        if samples.isEmpty {
            Text("No movement readings").font(NoraFont.callout).foregroundStyle(Palette.textSecondary)
        } else {
            Chart(hours) { point in
                BarMark(x: .value("Hour", point.date, unit: .hour), y: .value("Intensity", point.value))
                    .foregroundStyle(Palette.activity.opacity(point.value < 2 ? 0.45 : 1))
                    .clipShape(.rect(cornerRadius: 2))
            }
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 4)) {
                    AxisValueLabel(format: .dateTime.hour()).foregroundStyle(Palette.textSecondary)
                }
            }
            .frame(height: 110)
            .accessibilityLabel("Average movement intensity by hour")
        }
    }
}

struct DesktopWorkoutRow: View {
    let workout: Workout

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: workout.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Palette.activity)
                .frame(width: 32, height: 32)
                .background(Palette.activity.opacity(0.14), in: .rect(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(workout.kind).font(NoraFont.callout.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                Text("\(workout.start.formatted(.dateTime.hour().minute())) · \(Format.duration(workout.duration))")
                    .font(NoraFont.caption.monospacedDigit()).foregroundStyle(Palette.textSecondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                if let heartRate = workout.averageHR {
                    Text("\(Format.number(heartRate)) bpm").foregroundStyle(Palette.textPrimary)
                }
                if let energy = workout.kcal {
                    Text(Format.energy(energy)).foregroundStyle(Palette.textSecondary)
                }
            }
            .font(NoraFont.caption.monospacedDigit())
        }
        .accessibilityElement(children: .combine)
    }
}
