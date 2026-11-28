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
    /// Data drawing in (rings filling, lines tracing).
    static let reveal = Animation.spring(response: 0.9, dampingFraction: 1.0)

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

/// Staggered entrance: content sharpens into place (blur → clear, fade in) rather
/// than sliding — nothing on screen moves sideways to arrive. 50 ms apart.
struct StaggeredAppear: ViewModifier {
    let index: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .blur(radius: shown || reduceMotion ? 0 : 8)
            .onAppear {
                withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.7).delay(Double(index) * 0.05)) {
                    shown = true
                }
            }
    }
}

extension View {
    func staggered(_ index: Int) -> some View { modifier(StaggeredAppear(index: index)) }
}
