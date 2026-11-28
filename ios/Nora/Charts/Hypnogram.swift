import SwiftUI

/// Sleep stages as stepped rounded bars on four lanes (Awake on top, Deep at the
/// bottom), one colour family, with time labels underneath.
struct Hypnogram: View, Animatable {
    let night: SleepNight
    var showsAxis = true
    /// 0…1 — how much of the night has been drawn. Animating this replays the
    /// night left to right behind a thin cursor.
    var reveal: Double = 1
    /// The finger's x while scrubbing.
    @State private var scrubX: CGFloat?
    @State private var canvasWidth: CGFloat = 1

    var animatableData: Double {
        get { reveal }
        set { reveal = newValue }
    }

    var body: some View {
        VStack(spacing: 8) {
            Canvas { ctx, size in
                let total = night.end.timeIntervalSince(night.start)
                guard total > 0 else { return }
                let lanes = SleepStage.allCases.count
                let laneH = size.height / CGFloat(lanes)
                let barH = laneH * 0.78

                for lane in 1..<lanes {
                    var line = Path()
                    let y = CGFloat(lane) * laneH
                    line.move(to: CGPoint(x: 0, y: y))
                    line.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(line, with: .color(.primary.opacity(0.05)), lineWidth: 1)
                }

                // Thin connectors between consecutive stages make the night read as
                // one continuous trace rather than floating blocks.
                for (a, b) in zip(night.segments, night.segments.dropFirst()) {
                    let x = size.width * b.start.timeIntervalSince(night.start) / total
                    guard x <= size.width * reveal else { continue }
                    let y0 = (CGFloat(a.stage.lane) + 0.5) * laneH
                    let y1 = (CGFloat(b.stage.lane) + 0.5) * laneH
                    var link = Path()
                    link.move(to: CGPoint(x: x, y: y0))
                    link.addLine(to: CGPoint(x: x, y: y1))
                    ctx.stroke(link, with: .color(b.stage.color.opacity(0.45)), lineWidth: 1)
                }

                let limit = size.width * reveal
                for seg in night.segments {
                    let x0 = size.width * seg.start.timeIntervalSince(night.start) / total
                    let x1 = min(size.width * seg.end.timeIntervalSince(night.start) / total, limit)
                    guard x1 > x0 else { continue }
                    let y = CGFloat(seg.stage.lane) * laneH + (laneH - barH) / 2
                    let rect = CGRect(x: x0, y: y, width: max(x1 - x0, 2.5), height: barH)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: min(barH / 2, 3)), with: .color(seg.stage.color))
                }

                // Replay cursor while the night is being drawn.
                if reveal < 1 {
                    var cursor = Path()
                    cursor.move(to: CGPoint(x: limit, y: 0))
                    cursor.addLine(to: CGPoint(x: limit, y: size.height))
                    ctx.stroke(cursor, with: .color(.primary.opacity(0.35)), lineWidth: 1)
                }
            }
            .overlay { GeometryReader { geo in scrubOverlay(in: geo.size) } }
            .horizontalScrub($scrubX)
            .scrubFeedback(scrubbedStart)
            if showsAxis {
                HStack {
                    Text(night.start, format: .dateTime.hour().minute())
                    Spacer()
                    Text(night.end, format: .dateTime.hour().minute())
                }
                .font(NoraFont.caption.monospacedDigit())
                .foregroundStyle(ChartStyle.axisLabel)
            }
        }
        .accessibilityLabel("Sleep stages from \(night.start.formatted(.dateTime.hour().minute())) to \(night.end.formatted(.dateTime.hour().minute()))")
    }

    // MARK: Scrubbing

    private func time(atX x: CGFloat, width: CGFloat) -> Date {
        let f = min(max(x / max(width, 1), 0), 1)
        return night.start.addingTimeInterval(night.end.timeIntervalSince(night.start) * f)
    }

    private func segment(at t: Date) -> StageSegment? {
        night.segments.first { $0.start <= t && t < $0.end }
    }

    /// The stage under the finger, for the haptic tick.
    private var scrubbedStart: Date? {
        scrubX.flatMap { segment(at: time(atX: $0, width: canvasWidth))?.start }
    }

    @ViewBuilder private func scrubOverlay(in size: CGSize) -> some View {
        Color.clear
            .onAppear { canvasWidth = size.width }
            .onChange(of: size.width) { _, w in canvasWidth = w }
        if let x = scrubX.map({ min(max($0, 0), size.width) }) {
            let t = time(atX: x, width: size.width)
            let laneH = size.height / CGFloat(SleepStage.allCases.count)
            Rectangle()
                .fill(Palette.textTertiary)
                .frame(width: 1, height: size.height)
                .position(x: x, y: size.height / 2)
            if let seg = segment(at: t) {
                ScrubDot(tint: seg.stage.color)
                    .position(x: x, y: (CGFloat(seg.stage.lane) + 0.5) * laneH)
                // Above the chart, kept inside its width.
                ScrubCallout(value: seg.stage.title,
                             caption: t.formatted(.dateTime.hour().minute()) + " · "
                                + Format.duration(seg.end.timeIntervalSince(seg.start)))
                    .position(x: min(max(x, 64), size.width - 64), y: -28)
            }
        }
    }
}

/// Proportional stage bar with legend values.
struct StageBreakdown: View {
    let night: SleepNight

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(SleepStage.displayOrder, id: \.self) { stage in
                        let f = night.fraction(stage)
                        if f > 0 {
                            Rectangle().fill(stage.color).frame(width: max(2, geo.size.width * f - 2))
                        }
                    }
                }
                .clipShape(.capsule)
            }
            .frame(height: 8)

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                ForEach(SleepStage.displayOrder, id: \.self) { stage in
                    GridRow {
                        HStack(spacing: 8) {
                            Circle().fill(stage.color).frame(width: 8, height: 8)
                            Text(stage.title).font(NoraFont.callout).foregroundStyle(Palette.textPrimary)
                        }
                        Text(Format.duration(night.duration(stage)))
                            .font(NoraFont.callout.monospacedDigit())
                            .foregroundStyle(Palette.textPrimary)
                        Text("\(Int((night.fraction(stage) * 100).rounded()))%")
                            .font(NoraFont.callout.monospacedDigit())
                            .foregroundStyle(Palette.textSecondary)
                    }
                }
            }
        }
    }
}
