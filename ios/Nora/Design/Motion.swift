import SwiftUI

/// Motion tokens. Critically damped springs by default (no overshoot); bounce only
/// where the user's own gesture carried momentum. Every value respects Reduce Motion
/// via `Motion.adaptive`.
enum Motion {
    /// Default UI spring: damping 1.0, response ~0.35s.
    static let standard = Animation.spring(response: 0.35, dampingFraction: 1.0)
    /// Snappy feedback (press states, toggles).
    static let quick = Animation.spring(response: 0.22, dampingFraction: 1.0)
    /// For things the user flicked — a little life.
    static let momentum = Animation.spring(response: 0.4, dampingFraction: 0.82)
    /// Data drawing in (rings filling, bars rising). Starts once the screen has
    /// resolved, so content arrives first and the numbers fill after it.
    static let reveal = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 1.0).delay(0.55)
    /// "Resolve": content sharpens from a slight blur into place.
    static let resolve = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.8)

    static func adaptive(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.2) : animation
    }
}

/// Subtle press feedback for any tappable card or row: scale to 0.97 on touch-down,
/// release snappily.
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == PressableStyle {
    static var pressable: PressableStyle { PressableStyle() }
}

extension EnvironmentValues {
    /// Names the screen (e.g. a tab) entrance animations belong to. A scope's
    /// entrances play on its first visit each launch; once the user has left it,
    /// coming back is a clean cut with everything already in place.
    @Entry var entranceScope: String? = nil
}

/// Remembers which screens have already played their entrances this launch.
enum Entrance {
    private static var settled: Set<String> = []

    /// Whether `scope` has been visited and left. Unscoped content always animates.
    static func isSettled(_ scope: String?) -> Bool {
        guard let scope else { return false }
        return settled.contains(scope)
    }

    static func settle(_ scope: String) { settled.insert(scope) }

    /// Applies `change` with `animation` on a scope's first visit, instantly after.
    static func play(in scope: String?, _ animation: Animation, _ change: () -> Void) {
        if isSettled(scope) {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant, change)
        } else {
            withAnimation(animation, change)
        }
    }
}

/// Staggered entrance: content sharpens into place (blur → clear, fade in) rather
/// than sliding — nothing on screen moves sideways to arrive. 60 ms apart.
struct StaggeredAppear: ViewModifier {
    let index: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.entranceScope) private var scope

    func body(content: Content) -> some View {
        let visible = shown || Entrance.isSettled(scope)
        content
            .opacity(visible ? 1 : 0)
            .blur(radius: visible || reduceMotion ? 0 : 6)
            // Resolve the first time it scrolls into view, not all at once on load.
            .onScrollVisibilityChange(threshold: 0.1) { isVisible in
                guard isVisible, !shown else { return }
                Entrance.play(in: scope, Motion.resolve.delay(Double(index) * 0.06)) { shown = true }
            }
            // Safety net: never leave content hidden if visibility isn't reported.
            .task {
                try? await Task.sleep(for: .seconds(1.2))
                if !shown { Entrance.play(in: scope, Motion.resolve) { shown = true } }
            }
    }
}

extension View {
    func staggered(_ index: Int) -> some View { modifier(StaggeredAppear(index: index)) }
}

/// Resolves text into focus line by line: each line fades in from a slight blur,
/// one after another — the opening lines of a page arriving in sequence.
nonisolated struct LineResolveRenderer: TextRenderer, Animatable {
    /// 0 = hidden, 1 = fully resolved.
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        let count = max(layout.count, 1)
        for (i, line) in layout.enumerated() {
            // Each line starts a little after the previous one.
            let start = Double(i) / Double(count) * 0.45
            let p = min(max((progress - start) / 0.55, 0), 1)
            var c = ctx
            c.opacity = p
            if p < 1 { c.addFilter(.blur(radius: (1 - p) * 6)) }
            c.draw(line)
        }
    }
}

/// One streamed piece still fading in: its length in glyphs and how far along
/// its fade is (0 hidden, 1 shown).
nonisolated struct TailFade: Equatable, Sendable {
    var count: Int
    var progress: Double
}

/// Fades in the pieces of a streamed reply that just arrived, each on its own
/// clock: `tails` runs newest first from the end of the text. Opacity with a
/// soft blur that clears, no movement, so earlier text never shifts.
nonisolated struct TailFadeRenderer: TextRenderer {
    var tails: [TailFade] = []

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        guard !tails.isEmpty else {
            for line in layout { ctx.draw(line) }
            return
        }
        let total = layout.reduce(0) { sum, line in sum + line.reduce(0) { $0 + $1.count } }
        var index = 0
        for line in layout {
            for run in line {
                for slice in run {
                    let fromEnd = total - 1 - index
                    var p = 1.0
                    var start = 0
                    for tail in tails {
                        if fromEnd < start + tail.count { p = tail.progress; break }
                        start += tail.count
                    }
                    if p < 1 {
                        var c = ctx
                        c.opacity = p
                        c.addFilter(.blur(radius: (1 - p) * 5))
                        c.draw(slice)
                    } else {
                        ctx.draw(slice)
                    }
                    index += 1
                }
            }
        }
    }
}
