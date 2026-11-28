import SwiftUI

/// Tiny trend line with a soft fill and an end dot. Hand-drawn for speed — dozens
/// of these can be on screen at once.
struct Sparkline: View {
    let values: [Double]
    var color: Color
    var showsEndDot = true
    var lineWidth: CGFloat = 1.6

    var body: some View {
        GeometryReader { geo in
            let pts = points(in: geo.size)
            ZStack {
                if pts.count > 1 {
                    fillPath(pts, height: geo.size.height)
                        .fill(LinearGradient(colors: [color.opacity(0.22), color.opacity(0)],
                                             startPoint: .top, endPoint: .bottom))
                    linePath(pts)
                        .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
                    if showsEndDot, let last = pts.last {
                        Circle().fill(color).frame(width: 5, height: 5).position(last)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func points(in size: CGSize) -> [CGPoint] {
        let clean = values.filter(\.isFinite)
        guard clean.count > 1, let lo = clean.min(), let hi = clean.max() else { return [] }
        let span = max(hi - lo, 1e-6)
        let inset: CGFloat = 3
        return clean.enumerated().map { i, v in
            CGPoint(
                x: CGFloat(i) / CGFloat(clean.count - 1) * size.width,
                y: inset + (1 - CGFloat((v - lo) / span)) * (size.height - inset * 2)
            )
        }
    }

    private func linePath(_ pts: [CGPoint]) -> Path {
        Path { p in
            p.move(to: pts[0])
            for i in 1..<pts.count {
                let a = pts[i - 1], b = pts[i]
                let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                p.addQuadCurve(to: mid, control: a)
                if i == pts.count - 1 { p.addLine(to: b) }
            }
        }
    }

    private func fillPath(_ pts: [CGPoint], height: CGFloat) -> Path {
        var p = linePath(pts)
        p.addLine(to: CGPoint(x: pts.last!.x, y: height))
        p.addLine(to: CGPoint(x: pts[0].x, y: height))
        p.closeSubpath()
        return p
    }
}
