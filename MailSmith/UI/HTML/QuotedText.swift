import Foundation

/**
 Where mail clients put the quoted history of a reply, so the reader can fold
 it behind "•••" the way every mail client does. Ported from the Remail iOS
 client.

 Only REPLY history is ever hidden. A forward's header block and body ARE the
 message, in any client's words.
 */
enum QuotedText {
    /// The plain-text body split at the start of its quoted history.
    struct Split: Equatable, Sendable {
        let main: String
        let quoted: String
    }

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        // Literal patterns: a failure here is a programming error.
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static func matches(_ re: NSRegularExpression, _ text: String) -> Bool {
        re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /*
     Every pattern here runs over mail anyone can send, so none may
     backtrack: a run of dashes is only tried from its first dash and taken
     whole (`(?<!-)-{2,}+`), and a tag scan stops at the next `<` or `>`.
     The web's JS patterns are the same rules written without those guards.
     */

    /// Gmail's "Forwarded message" rule, Apple Mail's "Begin forwarded
    /// message:", or a quoted header block whose Subject is FW:/Fwd:.
    static let forwardMarker = regex(
        #"(?<!-)-{2,}+\s*+Forwarded message\s*+-{2,}|Begin forwarded message:|^[ \t]*+Subject:[ \t]*+(?:FW|Fwd?)[ \t]*+:"#,
        [.caseInsensitive, .anchorsMatchLines])
    private static let forwardRuleAtEnd = regex(#"(?<!-)-{2,}+\s*+Forwarded message\s*+-{2,}+\s*+$"#, [.caseInsensitive])
    private static let attributionStart = regex(#"^On\s"#)
    private static let wroteAtEnd = regex(#"\bwrote:\s*$"#)
    private static let originalMessage = regex(#"^-{2,}+\s*+Original Message\s*+-{2,}+\s*+$"#, [.caseInsensitive])
    private static let outlookFrom = regex(#"^From: \S"#)
    private static let outlookSent = regex(#"^(?:Sent|Date): "#)

    static let quoteMarker = regex(
        #"<blockquote\b[^<>]{0,4096}?(?:class=["'][^"'<>]{0,4096}?gmail_quote|type=["']?cite)|class=["'][^"'<>]{0,4096}?(?:moz-cite-prefix|yahoo_quoted)|id=["']?(?:divRplyFwdMsg|appendonsend|mail-editor-reference-message-container)"#,
        [.caseInsensitive])

    /// Gmail wraps a forward in div.gmail_quote too, with no blockquote, so
    /// the div itself is never hidden: only the blockquote and the "On …
    /// wrote:" line before it.
    static let quoteSelectors =
        #"blockquote.gmail_quote,.gmail_attr:has(+blockquote),blockquote[type="cite"],.moz-cite-prefix,.yahoo_quoted,"#
        + "#divRplyFwdMsg,#divRplyFwdMsg~*,#appendonsend,#appendonsend~*,#mail-editor-reference-message-container"

    /// The stylesheet that folds an HTML body's quoted history away.
    static let hideQuotedCSS = "\(quoteSelectors){display:none!important}"

    private static let blockEnds = regex(#"<(?:br|/p|/div|/tr|/li|hr)\b[^<>]*+>"#, [.caseInsensitive])
    private static let tags = regex(#"<[^<>]*+>"#)

    static func textOf(_ html: String) -> String {
        var s = blockEnds.stringByReplacingMatches(
            in: html, range: NSRange(html.startIndex..., in: html), withTemplate: "\n")
        s = tags.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        return s
            .replacingOccurrences(of: "&nbsp;", with: " ", options: .caseInsensitive)
            .replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
    }

    /// Whether an HTML body carries reply history worth folding away.
    static func htmlHasQuote(_ html: String) -> Bool {
        matches(quoteMarker, html) && !matches(forwardMarker, textOf(html))
    }

    /**
     Splits a plain-text body at the start of its quoted history: the "On …
     wrote:" attribution, an Outlook "From:/Sent:" block, an "-----Original
     Message-----" rule, or a trailing run of "> " lines. Nil when there is
     none, or when the whole body is quote (nothing to collapse to).
     */
    static func split(_ text: String) -> Split? {
        let lines = text.components(separatedBy: "\n")
        let isQuote = { (line: String) in line.hasPrefix(">") }
        let isBlank = { (line: String) in line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        // From line i to the end, nothing but quoted or blank lines? One
        // backward pass, so the whole split stays linear in the body.
        var quotedToEnd = [Bool](repeating: true, count: lines.count + 1)
        for i in stride(from: lines.count - 1, through: 0, by: -1) {
            quotedToEnd[i] = quotedToEnd[i + 1] && (isQuote(lines[i]) || isBlank(lines[i]))
        }

        var cutLine = -1
        var i = 0
        while i < lines.count && cutLine == -1 {
            let line = lines[i]
            let next: String? = i + 1 < lines.count ? lines[i + 1] : nil
            if matches(attributionStart, line) && line.utf16.count <= 300 {
                // "On … wrote:" (possibly wrapped onto a second line), followed
                // by nothing but quote: an answer between quoted lines stays.
                let end: Int
                if matches(wroteAtEnd, line) { end = i }
                else if let next, !next.isEmpty, matches(wroteAtEnd, next) { end = i + 1 }
                else { end = -1 }
                if end != -1 && quotedToEnd[end + 1] { cutLine = i }
            } else if matches(originalMessage, line) {
                cutLine = i
            } else if matches(outlookFrom, line), let next, matches(outlookSent, next) {
                cutLine = i
            } else if isQuote(line) && quotedToEnd[i] {
                cutLine = i
            }
            i += 1
        }
        guard cutLine > 0 else { return nil }
        var main = lines[0..<cutLine].joined(separator: "\n")
        while let last = main.unicodeScalars.last, CharacterSet.whitespacesAndNewlines.contains(last) {
            main.unicodeScalars.removeLast()
        }
        let quoted = lines[cutLine...].joined(separator: "\n")
        guard !main.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if matches(forwardMarker, quoted) || matches(forwardRuleAtEnd, main) { return nil }
        return Split(main: main, quoted: quoted)
    }
}
