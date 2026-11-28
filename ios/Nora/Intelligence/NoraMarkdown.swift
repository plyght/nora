import SwiftUI

/// Renders an assistant reply. The one place markdown is drawn, so a richer
/// renderer (e.g. Textual's `StructuredText`) can replace it later in one edit.
/// Blocks come from `MarkdownBlocks`; inline styling from Foundation's parser.
/// While streaming, unfinished syntax (an open `**` or fence) simply shows as text
/// until it closes, so nothing above the growing tail changes shape.
struct NoraMarkdown: View {
    let text: String
    /// Streaming: how many glyphs at the end just arrived, and how far their fade
    /// in has got. Only the last block is ever touched.
    var freshTail = 0
    var fadeProgress: Double = 1

    var body: some View {
        let blocks = MarkdownBlocks.parse(text)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { i, block in
                view(for: block, fade: i == blocks.count - 1 ? TailFadeRenderer(fresh: freshTail, progress: fadeProgress)
                                                            : TailFadeRenderer(fresh: 0, progress: 1))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock, fade: TailFadeRenderer) -> some View {
        switch block {
        case .paragraph(let s):
            Text(Self.inline(s)).textRenderer(fade)
        case .heading(let s):
            Text(Self.inline(s)).fontWeight(.semibold).textRenderer(fade)
        case .bullet(let s, let level):
            item(marker: Text(verbatim: "•").foregroundStyle(Palette.textTertiary), text: s, level: level, fade: fade)
        case .numbered(let s, let marker, let level):
            item(marker: Text(verbatim: marker).monospacedDigit().foregroundStyle(Palette.textSecondary), text: s, level: level, fade: fade)
        case .code(let s):
            Text(verbatim: s)
                .font(.system(.callout, design: .monospaced))
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.surface, in: .rect(cornerRadius: 12, style: .continuous))
        }
    }

    private func item(marker: Text, text: String, level: Int, fade: TailFadeRenderer) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            marker.frame(width: 14, alignment: .leading)
            Text(Self.inline(text)).textRenderer(fade)
        }
        .padding(.leading, CGFloat(level) * 16)
    }

    static func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}
