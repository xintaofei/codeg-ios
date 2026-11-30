import Foundation

/// The ask composer's opening text (desktop `buildAskComposerText` and
/// `buildQuotedMarkdown`, `src/lib/message-quote.ts`): the passage asked
/// about as a Markdown blockquote, then on the next line a mention of the
/// conversation it came from — the same `codeg://session/<id>` link the
/// desktop's `@` panel writes — and a space for the question.
enum AskQuote {
    /// `text` as one blockquote: CR / CRLF become `\n`; leading and trailing
    /// blank lines go; each line loses its trailing whitespace (no Markdown
    /// hard breaks) and becomes `> line`, a blank one a bare `>` so the quote
    /// stays one block. Empty when nothing visible is left.
    static func quotedMarkdown(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var start = 0
        var end = lines.count
        while start < end, isBlank(lines[start]) { start += 1 }
        while end > start, isBlank(lines[end - 1]) { end -= 1 }
        guard start < end else { return "" }
        return lines[start..<end].map { line -> String in
            let trimmed = trimEnd(line)
            return trimmed.isEmpty ? ">" : "> " + trimmed
        }
        .joined(separator: "\n")
    }

    /// The mention of conversation `id`, labelled with its title (or `#id`
    /// when it has none) — escaped as the desktop escapes a reference label.
    static func mention(conversationID id: Int, title: String?) -> String {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = trimmed.isEmpty ? "#\(id)" : trimmed
        let text = ComposerReferenceCodec.escapeMarkdownText(ComposerReferenceCodec.collapseNewlines(label))
        let destination = ComposerReferenceCodec.escapeLinkDestination("codeg://session/\(id)")
        return "[\(text)](\(destination))"
    }

    /// Quote, newline, mention, space — or only the mention and its space when
    /// the selection quotes nothing.
    static func composerText(selection: String, conversationID id: Int, title: String?) -> String {
        let quoted = quotedMarkdown(selection)
        let reference = mention(conversationID: id, title: title)
        return quoted.isEmpty ? reference + " " : quoted + "\n" + reference + " "
    }

    /// JS `trim() === ""`: whitespace only (Unicode whitespace and line
    /// terminators, as `String.prototype.trim` strips).
    private static func isBlank(_ line: Substring) -> Bool {
        line.allSatisfy { $0.isWhitespace }
    }

    /// JS `trimEnd()`.
    private static func trimEnd(_ line: Substring) -> String {
        var end = line.endIndex
        while end > line.startIndex {
            let previous = line.index(before: end)
            guard line[previous].isWhitespace else { break }
            end = previous
        }
        return String(line[line.startIndex..<end])
    }
}
