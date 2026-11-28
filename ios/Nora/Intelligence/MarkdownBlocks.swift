import Foundation

/// The small block grammar `NoraMarkdown` renders: paragraphs, bullet and numbered
/// list items, and headings (shown as emphasised paragraphs). Inline styling
/// (bold, italic, code, links) is left to `AttributedString(markdown:)`.
nonisolated enum MarkdownBlock: Equatable, Sendable {
    case paragraph(String)
    case bullet(String, level: Int)
    case numbered(String, marker: String, level: Int)
    case heading(String)
    case code(String)
}

nonisolated enum MarkdownBlocks {
    static func parse(_ text: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var code: [String]? = nil

        func flushParagraph() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
        }

        for raw in text.components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(of: "\t", with: "    ")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if let open = code { blocks.append(.code(open.joined(separator: "\n"))); code = nil }
                else { flushParagraph(); code = [] }
                continue
            }
            if code != nil { code!.append(raw); continue }
            if trimmed.isEmpty { flushParagraph(); continue }

            let indent = line.prefix { $0 == " " }.count
            let level = min(indent / 2, 3)
            if let r = trimmed.range(of: #"^[-*•+]\s+"#, options: .regularExpression) {
                flushParagraph()
                blocks.append(.bullet(String(trimmed[r.upperBound...]), level: level))
            } else if let r = trimmed.range(of: #"^\d{1,3}[.)]\s+"#, options: .regularExpression) {
                flushParagraph()
                let marker = trimmed[r].trimmingCharacters(in: .whitespaces)
                blocks.append(.numbered(String(trimmed[r.upperBound...]), marker: marker, level: level))
            } else if let r = trimmed.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                flushParagraph()
                blocks.append(.heading(String(trimmed[r.upperBound...])))
            } else if trimmed.range(of: #"^(-{3,}|\*{3,}|_{3,})$"#, options: .regularExpression) != nil {
                flushParagraph()
            } else {
                paragraph.append(trimmed)
            }
        }
        // An unterminated fence (mid-stream) stays simple text until it closes.
        if let open = code { blocks.append(.code(open.joined(separator: "\n"))) }
        flushParagraph()
        return blocks
    }
}
