import SwiftUI
import UIKit

/// Apple's own segmented control, so the selection gets the system's Liquid Glass
/// lens (press to lift, drag to slide, release to settle) exactly as the tab bar
/// does. Each segment shows a SwiftUI view rendered to an image, and the control's
/// track and dividers are cleared so only the items and the lens remain.
struct NativeSegmentSelector<Option: Hashable, Label: View>: UIViewRepresentable {
    let options: [Option]
    @Binding var selection: Option
    var height: CGFloat = 56
    @ViewBuilder var label: (Option) -> Label

    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = TracklessSegmentedControl(items: images())
        control.selectedSegmentIndex = options.firstIndex(of: selection) ?? 0
        control.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        // No track, no dividers: just the items and the system's glass lens.
        control.backgroundColor = .clear
        let clear = UIImage()
        control.setDividerImage(clear, forLeftSegmentState: .normal, rightSegmentState: .normal, barMetrics: .default)
        control.setDividerImage(clear, forLeftSegmentState: .selected, rightSegmentState: .normal, barMetrics: .default)
        control.setDividerImage(clear, forLeftSegmentState: .normal, rightSegmentState: .selected, barMetrics: .default)
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        context.coordinator.parent = self
        let rendered = images()
        for (i, image) in rendered.enumerated() where i < control.numberOfSegments {
            control.setImage(image, forSegmentAt: i)
        }
        let index = options.firstIndex(of: selection) ?? 0
        // Setting the index it already has would interrupt the lens animation.
        if control.selectedSegmentIndex != index { control.selectedSegmentIndex = index }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 300, height: height)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    /// Each option's label as an image in its own colours (not tinted by the control).
    private func images() -> [UIImage] {
        options.map { option in
            let renderer = ImageRenderer(content: label(option).environment(\.colorScheme, colorScheme))
            renderer.scale = displayScale
            return (renderer.uiImage ?? UIImage()).withRenderingMode(.alwaysOriginal)
        }
    }

    final class Coordinator: NSObject {
        var parent: NativeSegmentSelector

        init(parent: NativeSegmentSelector) { self.parent = parent }

        @objc func changed(_ control: UISegmentedControl) {
            let i = control.selectedSegmentIndex
            guard parent.options.indices.contains(i) else { return }
            parent.selection = parent.options[i]
        }
    }
}

/// A segmented control with its track (the rounded shell behind the segments)
/// hidden, leaving only the items and the selection lens. The track is one of the
/// control's private subviews, so it is found by name each time the control lays
/// out; the segments and the lens are left alone.
final class TracklessSegmentedControl: UISegmentedControl {
    override func layoutSubviews() {
        super.layoutSubviews()
        hideTrack(in: self, depth: 0)
    }

    private func hideTrack(in view: UIView, depth: Int) {
        for sub in view.subviews {
            let name = String(describing: type(of: sub))
            let isLens = name.localizedCaseInsensitiveContains("indicator")
                || name.localizedCaseInsensitiveContains("selection")
                || name.localizedCaseInsensitiveContains("lens")
            let isSegment = name.hasPrefix("UISegment") && !name.contains("Background")
            if !isLens, !isSegment,
               name.localizedCaseInsensitiveContains("background") || name.localizedCaseInsensitiveContains("track") {
                sub.alpha = 0
            }
            // The legacy track is a bare image view directly under the control.
            if depth == 0, sub is UIImageView, sub === view.subviews.first { sub.alpha = 0 }
            if depth < 2, !isLens, !isSegment { hideTrack(in: sub, depth: depth + 1) }
        }
        #if DEBUG
        if depth == 0, !loggedTree { loggedTree = true; print("Segmented control tree:\n" + tree(self, 0)) }
        #endif
    }

    #if DEBUG
    private var loggedTree = false
    private func tree(_ v: UIView, _ d: Int) -> String {
        ([String(repeating: "  ", count: d) + String(describing: type(of: v)) + " \(v.frame)"]
            + (d < 4 ? v.subviews.map { tree($0, d + 1) } : [])).joined(separator: "\n")
    }
    #endif
}
