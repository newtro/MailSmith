import Foundation

/// Reduces HTML mail to readable plain text (for AI input and reply quoting).
/// Not a sanitizer: output is only ever used as text, never rendered as HTML.
enum HTMLText {
    /// Input beyond this many characters is ignored; nothing downstream reads more.
    static let inputLimit = 1_000_000

    /// One forward pass, linear in the input even for hostile markup (thousands
    /// of unclosed `<script>` or `<!--` openers): an opener with no closer ends
    /// the scan instead of being searched for again.
    static func plain(from html: String) -> String {
        let source = html.utf8.count > inputLimit ? String(html.prefix(inputLimit)) : html
        let end = source.endIndex
        var out = ""
        out.reserveCapacity(source.utf8.count / 2)
        var i = source.startIndex
        var unclosed: Set<String> = []
        scan: while i < end {
            guard let lt = source[i...].firstIndex(of: "<") else { out += source[i...]; break }
            out += source[i..<lt]
            let afterLT = source.index(after: lt)
            guard afterLT < end else { out += "<"; break }
            if source[lt...].hasPrefix("<!--") {
                guard let close = source.range(of: "-->", range: lt..<end) else { break scan }
                out += " "
                i = close.upperBound
                continue
            }
            let first = source[afterLT]
            guard first.isLetter || first == "/" || first == "!" || first == "?" else {
                // A bare "<" in prose ("a < b", "<3").
                out += "<"
                i = afterLT
                continue
            }
            guard let gt = source[afterLT...].firstIndex(of: ">") else { break scan }
            let isClosing = first == "/"
            let nameStart = isClosing ? source.index(after: afterLT) : afterLT
            let name = source[nameStart..<gt].prefix { $0.isLetter || $0.isNumber }.lowercased()
            i = source.index(after: gt)
            if isClosing {
                if blockTags.contains(name) { out += "\n" }
            } else if name == "br" {
                out += "\n"
            } else if skippedElements.contains(name), !unclosed.contains(name) {
                guard let close = source.range(of: "</" + name, options: .caseInsensitive, range: i..<end),
                      let closeEnd = source[close.upperBound...].firstIndex(of: ">") else {
                    // Unclosed script/style swallows the rest, as in a browser. An
                    // unclosed <head>/<title> (optional end tags stripped) must not
                    // take the body with it; remember it so it is searched for once.
                    if name == "script" || name == "style" { break scan }
                    unclosed.insert(name)
                    continue
                }
                out += " "
                i = source.index(after: closeEnd)
            }
        }
        var s = decodeEntities(out)
        s = s.replacingOccurrences(of: "[ \\t\\u{00A0}]+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: " ?\\n ?", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let skippedElements: Set<String> = ["script", "style", "head", "title"]
    private static let blockTags: Set<String> = ["p", "div", "tr", "li", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "table"]

    static func decodeEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        let named: [String: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
                                       "mdash": "—", "ndash": "–", "hellip": "…", "rsquo": "’", "lsquo": "‘",
                                       "rdquo": "”", "ldquo": "“", "copy": "©", "reg": "®", "trade": "™", "zwnj": ""]
        var out = ""
        var rest = Substring(input)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            let after = rest[rest.index(after: amp)...]
            // Look only as far as an entity can reach: a search to the next ";" anywhere
            // would make a body full of bare "&" quadratic.
            if let semi = after.prefix(11).firstIndex(of: ";") {
                let name = String(after[..<semi])
                var replacement: String?
                if name.hasPrefix("#x") || name.hasPrefix("#X") {
                    replacement = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else if name.hasPrefix("#") {
                    replacement = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else {
                    replacement = named[name]
                }
                if let replacement {
                    out += replacement
                    rest = after[after.index(after: semi)...]
                    continue
                }
            }
            out += "&"
            rest = after
        }
        out += rest
        return out
    }
}
