import Foundation

/// What came back from sanitizing one message body.
struct SanitizedHTML: Equatable, Sendable {
    /// The body markup, ready to sit inside `<body>`.
    let html: String
    /// Every `<style>` block the message carried, sanitized and concatenated,
    /// ready to sit inside the document's `<head>`. Mail is laid out by these
    /// — responsive `@media` rules, hidden preheaders, class-based colours —
    /// and throwing them away was a large part of why some mail rendered as a
    /// collapsed, clipped mess.
    let styles: String
    /// How many distinct remote images were withheld, so the reader can offer
    /// a "Load images" button only when there is something worth loading.
    /// Tracking pixels are withheld too but are not counted: offering to load
    /// a 1x1 transparent GIF is offering to send a read receipt and nothing
    /// else.
    let blockedRemoteResources: Int
    /// Tracking pixels withheld. Informational only.
    let blockedTrackers: Int
    /// True when the message says it was designed for a dark background too —
    /// a `color-scheme` that includes `dark`, or a `prefers-color-scheme: dark`
    /// media query. Mail that does not say so is shown on the white page it
    /// was written for, whatever the app's own theme.
    let declaresDarkSupport: Bool
    /// True when the input was too large to render in full.
    let truncated: Bool

    init(
        html: String, styles: String = "", blockedRemoteResources: Int,
        blockedTrackers: Int = 0, declaresDarkSupport: Bool = false, truncated: Bool = false
    ) {
        self.html = html
        self.styles = styles
        self.blockedRemoteResources = blockedRemoteResources
        self.blockedTrackers = blockedTrackers
        self.declaresDarkSupport = declaresDarkSupport
        self.truncated = truncated
    }
}

/**
 Mail HTML, made safe to render.

 Ported from the Remail iOS client. `WKWebView.loadHTMLString` runs in a real
 origin, so the dangerous parts are removed here, before the markup ever
 reaches the view, and the view then adds JavaScript-off and a CSP on top.
 Three independent layers, because mail is the most hostile input this app
 handles.

 Remote images are withheld by default: an `<img>` fetch from an unread
 message is a read receipt, and every tracking pixel in existence is one.
 */
enum HTMLSanitizer {

    /// Elements whose *contents* are as dangerous as their tag, so both go.
    /// `style` is not here: its contents are kept, sanitized, in the head.
    static let dropWithContent: Set<String> = [
        "script", "iframe", "frame", "frameset", "object", "embed",
        "applet", "link", "meta", "base", "noscript", "svg", "math", "title",
        "canvas", "template", "portal",
    ]

    /// Elements that are dropped but whose text is kept — a newsletter wrapped
    /// in a `<form>` is still a newsletter.
    static let unwrap: Set<String> = [
        "form", "input", "button", "select", "option", "optgroup", "textarea",
        "video", "audio", "source", "track", "html", "body", "head", "marquee",
        "blink", "picture", "param",
    ]

    static let allowed: Set<String> = [
        "a", "abbr", "address", "b", "big", "blockquote", "br", "caption",
        "center", "cite", "code", "col", "colgroup", "dd", "del", "dfn", "div",
        "dl", "dt", "em", "figcaption", "figure", "font", "h1", "h2", "h3",
        "h4", "h5", "h6", "hr", "i", "img", "ins", "kbd", "li", "mark", "nobr",
        "ol", "p", "pre", "q", "s", "samp", "small", "span", "strike", "strong",
        "sub", "sup", "table", "tbody", "td", "tfoot", "th", "thead", "tr",
        "tt", "u", "ul", "var", "wbr",
    ]

    /// Elements whose content is raw text, not markup. A browser ends these
    /// at the FIRST `</name>` and never counts nesting, because `<script>` in
    /// a JavaScript string is a string, not an element. Counting depth here
    /// instead would let `<script>var a = '<script>'</script>` swallow the
    /// rest of the message.
    static let rawTextElements: Set<String> = [
        "script", "style", "title", "xmp", "noembed", "noframes",
    ]

    /// Void elements never carry an end tag, so they never open a skip depth.
    static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link",
        "meta", "param", "source", "track", "wbr",
    ]

    static let globalAttributes: Set<String> = [
        "title", "dir", "class", "id", "style", "lang", "align", "valign",
        "width", "height", "bgcolor", "border", "cellpadding", "cellspacing",
        "colspan", "rowspan", "span", "nowrap", "color", "face", "size",
    ]

    /// Schemes a link may use. `cid:` stays because inline mail parts are
    /// addressed that way.
    static let safeSchemes: Set<String> = ["http", "https", "mailto", "tel", "cid"]

    /// A body larger than this is almost certainly a mail bomb rather than a
    /// message. It used to be two million characters, which real mail
    /// exceeds: a flyer pasted into a message as one 3.8 MB `data:` image was
    /// cut off in the middle of its `src`, and the unterminated tag then
    /// spilled two megabytes of base64 onto the screen as text.
    static let maxInputCharacters = 16_000_000

    /// Sanitizes one body.
    ///
    /// `inlineImages` maps a normalized Content-ID (see `normalizeContentID`)
    /// to a `data:` URL the caller already fetched through the authenticated
    /// attachment endpoint. A `cid:` reference with an entry is rendered from
    /// it; one without stays inert.
    static func sanitize(
        _ html: String, blockRemoteImages: Bool, inlineImages: [String: String] = [:]
    ) -> SanitizedHTML {
        // `MessageBody` sanitizes off the main thread and keeps the result,
        // but tests and any other caller asking twice for the same thing are
        // still served from here rather than recomputing a megabyte of work.
        let memoable = inlineImages.isEmpty
        if memoable, let remembered = memo.lookup(html, blockRemoteImages: blockRemoteImages) {
            return remembered
        }
        var scalars = Array(html.unicodeScalars)
        var truncated = false
        if scalars.count > maxInputCharacters {
            // Cut before the last tag that starts inside the limit, so the
            // tail is never half a tag.
            var cut = maxInputCharacters
            while cut > 0, scalars[cut] != "<" { cut -= 1 }
            scalars = Array(scalars[0..<cut])
            truncated = true
        }
        var scanner = Pass(
            scalars, blockRemoteImages: blockRemoteImages, inlineImages: inlineImages)
        scanner.run()
        let result = SanitizedHTML(
            html: scanner.output,
            styles: scanner.styles,
            blockedRemoteResources: scanner.blockedURLs.count,
            blockedTrackers: scanner.blockedTrackerURLs.subtracting(scanner.blockedURLs).count,
            declaresDarkSupport: scanner.declaresDark,
            truncated: truncated || scanner.hitEndInsideTag)
        if memoable {
            memo.store(html, blockRemoteImages: blockRemoteImages, result: result)
        }
        return result
    }

    /// `<cid:Part1.ABC@host>`, `cid:part1.abc@host` and `Part1.ABC@host` are
    /// the same part. Content-IDs are compared case-insensitively by every
    /// client in practice, whatever RFC 2392 says.
    static func normalizeContentID(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("cid:") { value.removeFirst(4) }
        value = value.removingPercentEncoding ?? value
        if value.hasPrefix("<") { value.removeFirst() }
        if value.hasSuffix(">") { value.removeLast() }
        return value.lowercased()
    }

    /// The Content-IDs a body refers to, so the reader knows which inline
    /// parts to fetch — and which attachments are really pictures in the
    /// message rather than files to list under it.
    static func referencedContentIDs(in html: String) -> Set<String> {
        guard html.range(of: "cid:", options: .caseInsensitive) != nil else { return [] }
        var found = Set<String>()
        var search = html.startIndex..<html.endIndex
        while let hit = html.range(of: "cid:", options: .caseInsensitive, range: search) {
            var end = hit.upperBound
            while end < html.endIndex, !"\"' )>\t\r\n".contains(html[end]) {
                end = html.index(after: end)
            }
            let id = normalizeContentID(String(html[hit.upperBound..<end]))
            if !id.isEmpty { found.insert(id) }
            search = end..<html.endIndex
        }
        return found
    }

    // MARK: - Memo

    /// The last few sanitized bodies, keyed on the source text *and* the
    /// blocking flag — tapping "Load images" must not be served the blocked
    /// render, so the flag is part of the key, not an afterthought.
    ///
    /// Bounded, because a reader scrolling a mailbox would otherwise pin every
    /// message it passed in memory, and locked, because sanitizing happens
    /// off the main thread.
    final class Memo: @unchecked Sendable {
        /// A hash is not an identity: two bodies can collide, so the source
        /// is kept and compared before an entry is trusted.
        private struct Key: Hashable {
            let contentHash: Int
            let length: Int
            let blockRemoteImages: Bool
        }

        private struct Entry {
            let source: String
            let result: SanitizedHTML
        }

        /// Sixteen is a scrolled thread's worth. Past that the oldest goes.
        private let limit = 16

        /// A body this large is a once-per-session oddity, and caching it
        /// would hoard more memory than the recomputation costs.
        private let maximumCachedCharacters = 256_000

        private let lock = NSLock()
        private var entries: [Key: Entry] = [:]
        private var order: [Key] = []

        private func key(_ html: String, _ blockRemoteImages: Bool) -> Key {
            Key(
                contentHash: html.hashValue, length: html.utf8.count,
                blockRemoteImages: blockRemoteImages)
        }

        func lookup(_ html: String, blockRemoteImages: Bool) -> SanitizedHTML? {
            guard html.utf8.count <= maximumCachedCharacters else { return nil }
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[key(html, blockRemoteImages)],
                  entry.source == html else { return nil }
            return entry.result
        }

        func store(_ html: String, blockRemoteImages: Bool, result: SanitizedHTML) {
            guard html.utf8.count <= maximumCachedCharacters else { return }
            let key = key(html, blockRemoteImages)
            lock.lock()
            defer { lock.unlock() }
            if entries[key] == nil { order.append(key) }
            entries[key] = Entry(source: html, result: result)
            while order.count > limit {
                entries.removeValue(forKey: order.removeFirst())
            }
        }

        /// Only the tests need this; the app has no reason to forget.
        func removeAll() {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll()
            order.removeAll()
        }
    }

    static let memo = Memo()

    // MARK: - Pass

    /// One linear pass over the body's Unicode scalars. Scalars rather than
    /// `Character`s: grapheme segmentation made a 3.8 MB message take whole
    /// seconds, and nothing here needs to know where a grapheme ends — every
    /// character the scanner looks for is ASCII.
    struct Pass {
        private let chars: [Unicode.Scalar]
        private let blockRemoteImages: Bool
        private let inlineImages: [String: String]
        private var index = 0
        private var skipping: String?
        private var skipDepth = 0
        private(set) var output = ""
        private(set) var styles = ""
        /// Distinct remote URLs withheld from something a reader would see.
        private(set) var blockedURLs = Set<String>()
        private(set) var blockedTrackerURLs = Set<String>()
        private(set) var declaresDark = false
        /// The input ended inside a tag. Only a truncated or broken message
        /// does that, and the tail is dropped rather than shown as text.
        private(set) var hitEndInsideTag = false

        init(
            _ chars: [Unicode.Scalar], blockRemoteImages: Bool,
            inlineImages: [String: String] = [:]
        ) {
            self.chars = chars
            self.blockRemoteImages = blockRemoteImages
            self.inlineImages = inlineImages
            output.reserveCapacity(chars.count)
        }

        mutating func run() {
            while index < chars.count {
                let character = chars[index]
                guard character == "<" else {
                    if skipping == nil { output.unicodeScalars.append(character) }
                    index += 1
                    continue
                }
                if consumeComment() { continue }
                switch readTag() {
                case .notATag:
                    // A bare `<` in prose. Escaped, never emitted raw, so it
                    // cannot pair with a later `>` into an element.
                    if skipping == nil { output += "&lt;" }
                    index += 1
                case .endOfInput:
                    // `<img src="data:…` with no end: a browser drops an
                    // unterminated tag at the end of input, and so does this.
                    // Emitting it as text is what once put two megabytes of
                    // base64 on screen in place of a flyer.
                    hitEndInsideTag = true
                    index = chars.count
                case .tag(let tag):
                    index = tag.end
                    handle(tag)
                }
            }
            // An unclosed <script> would otherwise swallow the rest of the
            // message; nothing to emit, but the state is reset for clarity.
            skipping = nil
        }

        /// `<!-- ... -->` and `<!doctype ...>`, neither of which survives.
        private mutating func consumeComment() -> Bool {
            if matches("<!--") {
                var cursor = index + 4
                while cursor < chars.count {
                    if chars[cursor] == "-", cursor + 2 < chars.count,
                       chars[cursor + 1] == "-", chars[cursor + 2] == ">" {
                        index = cursor + 3
                        return true
                    }
                    cursor += 1
                }
                index = chars.count
                return true
            }
            if matches("<!") || matches("<?") {
                var cursor = index + 2
                while cursor < chars.count, chars[cursor] != ">" { cursor += 1 }
                index = min(cursor + 1, chars.count)
                return true
            }
            return false
        }

        private func matches(_ prefix: String) -> Bool {
            var offset = 0
            for scalar in prefix.unicodeScalars {
                guard index + offset < chars.count, chars[index + offset] == scalar else {
                    return false
                }
                offset += 1
            }
            return true
        }

        struct Tag {
            var name: String
            var isClosing: Bool
            var selfClosing: Bool
            var attributes: [(name: String, value: String)]
            var end: Int

            /// The first value for an attribute, raw (entities undecoded).
            func value(_ name: String) -> String? {
                attributes.first { $0.name == name }?.value
            }
        }

        enum ReadResult {
            case tag(Tag)
            case notATag
            case endOfInput
        }

        private static func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
            default: return scalar.value > 0x7F && scalar.properties.isAlphabetic
            }
        }

        private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
            scalar == " " || scalar == "\n" || scalar == "\t" || scalar == "\r"
                || scalar == "\u{0C}" || (scalar.value > 0x7F && scalar.properties.isWhitespace)
        }

        /// Reads one `<...>`, respecting quoted attribute values so a `>`
        /// inside `href="a>b"` does not end the tag early.
        private func readTag() -> ReadResult {
            var cursor = index + 1
            guard cursor < chars.count else { return .notATag }
            var isClosing = false
            if chars[cursor] == "/" {
                isClosing = true
                cursor += 1
            }
            var name = String.UnicodeScalarView()
            while cursor < chars.count, Self.isNameScalar(chars[cursor]) {
                name.append(chars[cursor])
                cursor += 1
            }
            // A tag name starts with a letter; `<3` is prose, as it is to a browser.
            guard let initial = name.first, initial.properties.isAlphabetic else { return .notATag }

            var attributes: [(name: String, value: String)] = []
            var selfClosing = false
            while cursor < chars.count {
                while cursor < chars.count, Self.isSpace(chars[cursor]) { cursor += 1 }
                guard cursor < chars.count else { return .endOfInput }
                if chars[cursor] == ">" {
                    return .tag(Tag(
                        name: String(name).lowercased(), isClosing: isClosing,
                        selfClosing: selfClosing, attributes: attributes, end: cursor + 1))
                }
                if chars[cursor] == "/" {
                    selfClosing = true
                    cursor += 1
                    continue
                }
                var attributeName = String.UnicodeScalarView()
                while cursor < chars.count,
                      !Self.isSpace(chars[cursor]),
                      chars[cursor] != "=", chars[cursor] != ">", chars[cursor] != "/" {
                    attributeName.append(chars[cursor])
                    cursor += 1
                }
                while cursor < chars.count, Self.isSpace(chars[cursor]) { cursor += 1 }
                var value = String.UnicodeScalarView()
                if cursor < chars.count, chars[cursor] == "=" {
                    cursor += 1
                    while cursor < chars.count, Self.isSpace(chars[cursor]) { cursor += 1 }
                    guard cursor < chars.count else { return .endOfInput }
                    let quote = chars[cursor]
                    if quote == "\"" || quote == "'" {
                        cursor += 1
                        let start = cursor
                        while cursor < chars.count, chars[cursor] != quote { cursor += 1 }
                        guard cursor < chars.count else { return .endOfInput }
                        value.append(contentsOf: chars[start..<cursor])
                        cursor += 1
                    } else {
                        while cursor < chars.count,
                              !Self.isSpace(chars[cursor]), chars[cursor] != ">" {
                            value.append(chars[cursor])
                            cursor += 1
                        }
                    }
                }
                if !attributeName.isEmpty {
                    attributes.append((String(attributeName).lowercased(), String(value)))
                }
            }
            return .endOfInput
        }

        /// The raw text of a `<style>`/`<script>`-like element: everything up
        /// to the first `</name`, case-insensitively, and the index moved past
        /// that end tag.
        private mutating func consumeRawText(_ name: String) -> String {
            let needle = Array(("</" + name).unicodeScalars)
            var cursor = index
            while cursor < chars.count {
                if chars[cursor] == "<", cursor + needle.count <= chars.count {
                    var hit = true
                    for offset in 1..<needle.count {
                        let a = chars[cursor + offset].value
                        let lowered = (0x41...0x5A).contains(a) ? a + 0x20 : a
                        if lowered != needle[offset].value { hit = false; break }
                    }
                    if hit {
                        var text = String.UnicodeScalarView()
                        text.append(contentsOf: chars[index..<cursor])
                        var close = cursor + needle.count
                        while close < chars.count, chars[close] != ">" { close += 1 }
                        index = min(close + 1, chars.count)
                        return String(text)
                    }
                }
                cursor += 1
            }
            var text = String.UnicodeScalarView()
            text.append(contentsOf: chars[index..<chars.count])
            index = chars.count
            return String(text)
        }

        private mutating func handle(_ tag: Tag) {
            if let skipping {
                if tag.name == skipping {
                    if tag.isClosing {
                        skipDepth -= 1
                        if skipDepth <= 0 { self.skipping = nil }
                    } else if !tag.selfClosing {
                        skipDepth += 1
                    }
                }
                return
            }
            if !tag.isClosing, !tag.selfClosing,
               HTMLSanitizer.rawTextElements.contains(tag.name) {
                let text = consumeRawText(tag.name)
                if tag.name == "style" { appendStylesheet(text) }
                return
            }
            if tag.name == "style" { return }
            if tag.name == "meta", !tag.isClosing { noteMeta(tag) }
            if HTMLSanitizer.dropWithContent.contains(tag.name) {
                if !tag.isClosing, !tag.selfClosing,
                   !HTMLSanitizer.voidElements.contains(tag.name) {
                    skipping = tag.name
                    skipDepth = 1
                }
                return
            }
            if HTMLSanitizer.unwrap.contains(tag.name) { return }
            guard HTMLSanitizer.allowed.contains(tag.name) else { return }
            if tag.isClosing {
                output += "</\(tag.name)>"
                return
            }
            if tag.name == "img" {
                emitImage(tag)
                return
            }
            output += "<\(tag.name)"
            for attribute in tag.attributes {
                guard let rendered = render(attribute, on: tag.name) else { continue }
                output += " " + rendered
            }
            if HTMLSanitizer.voidElements.contains(tag.name) {
                output += ">"
            } else {
                output += tag.selfClosing ? " />" : ">"
            }
        }

        /// `<meta name="color-scheme" content="light dark">` (or the older
        /// `supported-color-schemes`) is how a message says it was designed
        /// for a dark background too. The tag itself never survives.
        private mutating func noteMeta(_ tag: Tag) {
            let name = (tag.value("name") ?? "").lowercased()
            guard name == "color-scheme" || name == "supported-color-schemes" else { return }
            let content = HTMLSanitizer.decodeEntities(tag.value("content") ?? "").lowercased()
            if content.contains("dark"), !content.contains("only light") { declaresDark = true }
        }

        private mutating func appendStylesheet(_ css: String) {
            let outcome = HTMLSanitizer.sanitizeStylesheet(css, blockRemote: blockRemoteImages)
            if outcome.declaresDark { declaresDark = true }
            blockedURLs.formUnion(outcome.blockedURLs)
            guard !outcome.css.isEmpty else { return }
            styles += outcome.css
            styles += "\n"
        }

        private mutating func noteBlocked(_ url: String, tracker: Bool) {
            if tracker { blockedTrackerURLs.insert(url) } else { blockedURLs.insert(url) }
        }

        // MARK: Images

        /// An `<img>`, with its source chosen, resolved, and either kept or
        /// withheld as one element — so one picture offered in three
        /// resolutions is one blocked image, not three.
        private mutating func emitImage(_ tag: Tag) {
            let decoded = tag.attributes.map { ($0.name, HTMLSanitizer.decodeEntities($0.value)) }
            func first(_ name: String) -> String? {
                decoded.first { $0.0 == name }?.1
            }
            let tracker = HTMLSanitizer.looksLikeTrackingPixel(
                width: first("width"), height: first("height"), style: first("style"))

            // Lazy-loading markup keeps the real address in `data-src` and a
            // placeholder (or nothing) in `src`; with no script to swap them
            // the placeholder is all anyone would ever see.
            var source = first("src")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lazy = first("data-src") ?? first("data-original") ?? first("data-lazy-src")
            if let lazy, !lazy.isEmpty, source.isEmpty || HTMLSanitizer.isPlaceholderImage(source) {
                source = lazy
            }

            output += "<img"
            var withheld: String?
            if !source.isEmpty, let resolved = HTMLSanitizer.imageURL(source) {
                let lowered = resolved.lowercased()
                if lowered.hasPrefix("cid:") {
                    if let inline = inlineImages[HTMLSanitizer.normalizeContentID(resolved)] {
                        output += " src=\"\(HTMLSanitizer.escape(inline))\""
                    } else {
                        // An inline part nobody could fetch (imported mail
                        // carries no Content-IDs): inert, and uncounted,
                        // because "Load images" could not load it either.
                        output += " data-ms-cid=\"\(HTMLSanitizer.escape(resolved))\""
                    }
                } else if HTMLSanitizer.isRemote(lowered) {
                    if blockRemoteImages {
                        withheld = resolved
                        noteBlocked(resolved, tracker: tracker)
                        // The original stays on the element for inspection;
                        // "Load images" is a re-render, not a second fetch of
                        // the message.
                        output += " data-ms-blocked=\"\(HTMLSanitizer.escape(resolved))\""
                    } else {
                        output += " src=\"\(HTMLSanitizer.escape(resolved))\""
                    }
                } else {
                    output += " src=\"\(HTMLSanitizer.escape(resolved))\""
                }
            }
            if let srcset = first("srcset") ?? first("data-srcset") {
                let candidates = HTMLSanitizer.srcsetCandidates(srcset)
                let remote = candidates.filter { HTMLSanitizer.isRemote($0.url.lowercased()) }
                if blockRemoteImages {
                    if withheld == nil, let firstRemote = remote.first {
                        noteBlocked(firstRemote.url, tracker: tracker)
                    }
                    let local = candidates.filter { !HTMLSanitizer.isRemote($0.url.lowercased()) }
                    if !local.isEmpty {
                        output += " srcset=\"\(HTMLSanitizer.escape(HTMLSanitizer.joinSrcset(local)))\""
                    }
                } else if !candidates.isEmpty {
                    output += " srcset=\"\(HTMLSanitizer.escape(HTMLSanitizer.joinSrcset(candidates)))\""
                }
            }
            for (name, value) in decoded {
                switch name {
                case "src", "srcset", "data-src", "data-srcset", "data-original", "data-lazy-src":
                    continue
                case "alt":
                    output += " alt=\"\(HTMLSanitizer.escape(value))\""
                case "style":
                    let outcome = HTMLSanitizer.sanitizedStyle(value, blockRemote: blockRemoteImages)
                    for url in outcome.blockedURLs { noteBlocked(url, tracker: tracker) }
                    if !outcome.css.isEmpty {
                        output += " style=\"\(HTMLSanitizer.escape(outcome.css))\""
                    }
                default:
                    guard !name.hasPrefix("on"), HTMLSanitizer.globalAttributes.contains(name)
                    else { continue }
                    output += " \(name)=\"\(HTMLSanitizer.escape(value))\""
                }
            }
            output += ">"
        }

        /// One attribute, kept or dropped. Everything not named here goes,
        /// which is what keeps `onerror`, `onload`, `formaction`, `ping`,
        /// `srcdoc` and the rest of the event surface out without enumerating
        /// them.
        ///
        /// Every value is decoded once, first, and re-escaped on the way out.
        /// The tag reader hands over the raw source text, so `&amp;` arriving
        /// in an href is still the two characters `&` and `amp;` here; escaping
        /// that without decoding it produced `&amp;amp;`, which a browser reads
        /// back as the literal text `&amp;` — every newsletter link with two
        /// query parameters pointed at the wrong URL. Decoding must come first
        /// and escaping second, never the other way round, and the scheme check
        /// has to see the decoded text or `java&#115;cript:` walks straight
        /// through it.
        private mutating func render(
            _ attribute: (name: String, value: String), on tag: String
        ) -> String? {
            let name = attribute.name
            if name.hasPrefix("on") { return nil }
            let value = HTMLSanitizer.decodeEntities(attribute.value)
            if name == "style" {
                let outcome = HTMLSanitizer.sanitizedStyle(value, blockRemote: blockRemoteImages)
                for url in outcome.blockedURLs { noteBlocked(url, tracker: false) }
                return outcome.css.isEmpty
                    ? nil
                    : "style=\"\(HTMLSanitizer.escape(outcome.css))\""
            }
            if name == "href", tag == "a" {
                guard let url = HTMLSanitizer.safeURL(value, allowData: false) else {
                    return nil
                }
                // Mail links open outside the reader, always, and carry no
                // referrer back to the sender.
                return "href=\"\(HTMLSanitizer.escape(url))\" target=\"_blank\" rel=\"noopener noreferrer nofollow\""
            }
            if name == "background" {
                // The table-cell background image of old-school newsletters.
                // Withheld like any other remote image, and kept once the
                // reader asks — the CSP lets it through then.
                guard let url = HTMLSanitizer.imageURL(value) else { return nil }
                let lowered = url.lowercased()
                if HTMLSanitizer.isRemote(lowered) {
                    if blockRemoteImages {
                        noteBlocked(url, tracker: false)
                        return nil
                    }
                    return "background=\"\(HTMLSanitizer.escape(url))\""
                }
                return lowered.hasPrefix("data:")
                    ? "background=\"\(HTMLSanitizer.escape(url))\"" : nil
            }
            // Apple Mail marks quoted history `<blockquote type="cite">`; the
            // reader hides it behind "•••" by that mark (QuotedText).
            if name == "type", tag == "blockquote",
               value.trimmingCharacters(in: .whitespaces).lowercased() == "cite" {
                return "type=\"cite\""
            }
            guard HTMLSanitizer.globalAttributes.contains(name) else { return nil }
            return "\(name)=\"\(HTMLSanitizer.escape(value))\""
        }
    }

    // MARK: - Images

    /// An image source, made safe: `javascript:` and friends refused,
    /// protocol-relative `//host/x.png` pinned to https (with no base URL it
    /// would otherwise resolve to nothing at all).
    static func imageURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("//") { return safeURL("https:" + trimmed, allowData: true) }
        return safeURL(trimmed, allowData: true)
    }

    static func isRemote(_ loweredURL: String) -> Bool {
        loweredURL.hasPrefix("http:") || loweredURL.hasPrefix("https:")
    }

    /// The 1x1 GIF lazy-loaders park in `src` until a script swaps in the
    /// real picture.
    static func isPlaceholderImage(_ source: String) -> Bool {
        let lowered = source.lowercased()
        return lowered.hasPrefix("data:image/gif") || lowered.hasPrefix("data:image/png;base64,ivborw0kggoaaaansuheugaaaaeaaaab")
            || lowered == "about:blank" || lowered == "#"
    }

    /// A tracking pixel: an image sized to be invisible. Withheld like any
    /// remote image, but not offered to the reader as something to load.
    static func looksLikeTrackingPixel(width: String?, height: String?, style: String?) -> Bool {
        func tiny(_ value: String?) -> Bool {
            guard let value else { return false }
            let digits = value.trimmingCharacters(in: .whitespaces).lowercased()
                .replacingOccurrences(of: "px", with: "")
            guard let number = Double(digits) else { return false }
            return number <= 2
        }
        if tiny(width) && tiny(height) { return true }
        if let style {
            let collapsed = style.lowercased().filter { !$0.isWhitespace }
            if collapsed.contains("display:none") { return true }
            if (collapsed.contains("width:1px") || collapsed.contains("width:0"))
                && (collapsed.contains("height:1px") || collapsed.contains("height:0")) {
                return true
            }
        }
        return false
    }

    struct SrcsetCandidate: Equatable {
        let url: String
        let descriptor: String
    }

    /// A `srcset`, split into candidates with every URL checked the way a
    /// `src` is. Candidates that fail are dropped, not the whole list.
    static func srcsetCandidates(_ raw: String) -> [SrcsetCandidate] {
        var candidates: [SrcsetCandidate] = []
        // A comma inside a data: URL is part of it, so split on ", " and on a
        // comma that is followed by something that starts a new URL.
        for piece in raw.components(separatedBy: ",") {
            let parts = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard let first = parts.first else { continue }
            let descriptor = parts.count > 1
                ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            // Only a width or density descriptor is valid; anything else is a
            // fragment of a URL that contained a comma, and is not worth the
            // risk of stitching back together.
            let validDescriptor = descriptor.isEmpty
                || descriptor.range(of: #"^[0-9.]+[wx]$"#, options: .regularExpression) != nil
            guard validDescriptor, let url = imageURL(String(first)),
                  !url.lowercased().hasPrefix("data:"), !url.lowercased().hasPrefix("cid:")
            else { continue }
            candidates.append(SrcsetCandidate(url: url, descriptor: descriptor))
        }
        return candidates
    }

    static func joinSrcset(_ candidates: [SrcsetCandidate]) -> String {
        candidates
            .map { $0.descriptor.isEmpty ? $0.url : "\($0.url) \($0.descriptor)" }
            .joined(separator: ", ")
    }

    // MARK: - CSS

    /// What one inline `style` attribute came to.
    struct StyleOutcome: Equatable {
        let css: String
        /// The remote URLs that were neutralized. The scanner turns these into
        /// the "N remote images blocked" count.
        let blockedURLs: [String]
        var blockedRemote: Bool { !blockedURLs.isEmpty }
    }

    /// CSS functions that reach the network. `url()` is the obvious one;
    /// `image-set()` (and the `-webkit-image-set()` spelling WebKit shipped
    /// first) fetches without ever spelling `url(`, as do `src()` — the
    /// `@font-face` descriptor's function form — and `cross-fade()`, which
    /// takes images as arguments. Missing one of these meant a tracking pixel
    /// loaded with nothing withheld and nothing counted, leaving only the CSP
    /// between the sender and a read receipt.
    static let cssFetchFunctions = [
        "-webkit-image-set(", "-webkit-cross-fade(", "image-set(", "cross-fade(",
        "url(", "src(",
    ]

    /// Declarations or rules that are refused outright, wherever they appear.
    static let cssPoison = ["expression(", "javascript:", "behavior:", "-moz-binding", "vbscript:"]

    /// Inline CSS, minus the parts that fetch, escape, or cover the screen.
    ///
    /// Kept as the plain-String spelling for callers that do not care whether
    /// anything was withheld.
    static func sanitizeStyle(_ value: String, blockRemote: Bool) -> String {
        sanitizedStyle(value, blockRemote: blockRemote).css
    }

    static func sanitizedStyle(_ value: String, blockRemote: Bool) -> StyleOutcome {
        // Comments go before anything is matched. A browser tokenises
        // `position:/**/fixed` as the same declaration as `position:fixed`,
        // and an exact-string match saw two different strings.
        let cleaned = strippingCSSComments(value.replacingOccurrences(of: "\n", with: " "))
        // Matched with escapes decoded: `\75rl(` is `url(` to a browser.
        let lowered = decodingCSSEscapes(cleaned).lowercased()
        for poison in cssPoison + ["@import"] where lowered.contains(poison) {
            return StyleOutcome(css: "", blockedURLs: [])
        }
        // An escaped spelling of a fetching function is neutralized in its
        // decoded form; CSS that spells none that way is left as written.
        var css = Self.spellsKeywordWithEscapes(cleaned, decodedLowercased: lowered) ? decodingCSSEscapes(cleaned, forOutput: true) : cleaned
        var blocked: [String] = []
        if blockRemote, cssFetchFunctions.contains(where: { lowered.contains($0) }) {
            // Only the fetching function goes — `background:#fff url(x)`
            // keeps its colour. Dropping the whole attribute, as this once
            // did, also took the widths, paddings and text colours with it,
            // which is how a newsletter's layout collapsed and white text
            // landed on a white page.
            (css, blocked) = neutralizingFetches(css)
        }
        guard css.lowercased().contains("position") else {
            // Nothing to strip, so the declaration is handed back as written.
            // Splitting it apart would only risk mangling a value that
            // legitimately contains a semicolon, such as a data: URL.
            return StyleOutcome(
                css: css.trimmingCharacters(in: .whitespaces), blockedURLs: blocked)
        }
        var kept: [String] = []
        for declaration in css.split(separator: ";") {
            let text = declaration.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            if isOverlayPositioning(text) { continue }
            kept.append(text)
        }
        return StyleOutcome(css: kept.joined(separator: ";"), blockedURLs: blocked)
    }

    /// What a `<style>` block came to.
    struct StylesheetOutcome: Equatable {
        let css: String
        let blockedURLs: [String]
        let declaresDark: Bool
    }

    /// A whole `<style>` element's text, made safe to put in the head.
    ///
    /// Kept: selectors, `@media` (responsive layouts depend on it), class
    /// rules (hidden preheaders depend on them), `prefers-color-scheme`.
    /// Gone: `@import`, `@font-face` (the CSP refuses remote fonts anyway),
    /// script-ish values, overlay positioning, and — until the reader asks —
    /// every remote `url()`.
    static func sanitizeStylesheet(_ raw: String, blockRemote: Bool) -> StylesheetOutcome {
        var css = strippingCSSComments(raw)
            .replacingOccurrences(of: "<!--", with: "")
            .replacingOccurrences(of: "-->", with: "")
        // Matched with escapes decoded: `@\69mport` is `@import` to a browser.
        let lowered = decodingCSSEscapes(css).lowercased()
        if spellsKeywordWithEscapes(css, decodedLowercased: lowered) { css = decodingCSSEscapes(css, forOutput: true) }
        if cssPoison.contains(where: { lowered.contains($0) }) {
            return StylesheetOutcome(css: "", blockedURLs: [], declaresDark: false)
        }
        let declaresDark =
            lowered.range(of: #"prefers-color-scheme\s*:\s*dark"#, options: .regularExpression) != nil
            || lowered.range(of: #"color-scheme\s*:[^;}]*dark"#, options: .regularExpression) != nil
        css = css.replacingOccurrences(
            of: #"@import[^;]*;?"#, with: "", options: [.regularExpression, .caseInsensitive])
        css = css.replacingOccurrences(
            of: #"@font-face\s*\{[^}]*\}"#, with: "",
            options: [.regularExpression, .caseInsensitive])
        css = css.replacingOccurrences(
            of: #"position\s*:\s*(-webkit-)?(fixed|sticky)"#, with: "position:static",
            options: [.regularExpression, .caseInsensitive])
        var blocked: [String] = []
        if blockRemote {
            (css, blocked) = neutralizingFetches(css)
        }
        // The text goes back inside a `<style>` element, which ends at the
        // first `</style` whatever CSS thinks it is looking at. `<` has no
        // business outside a string in CSS, and `\3c ` is the same character
        // to CSS inside one.
        css = css.replacingOccurrences(of: "<", with: "\\3c ")
        css = css.trimmingCharacters(in: .whitespacesAndNewlines)
        return StylesheetOutcome(css: css, blockedURLs: blocked, declaresDark: declaresDark)
    }

    /// Replaces every fetching CSS function with `none`, returning the remote
    /// URLs that were named. `data:` images stay — they are already in hand —
    /// and so do functions that fetch nothing remote.
    static func neutralizingFetches(_ css: String) -> (String, [String]) {
        let chars = Array(css.unicodeScalars)
        var out = String.UnicodeScalarView()
        var blocked: [String] = []
        var index = 0
        func startsFunction(at position: Int) -> Int? {
            if position > 0 {
                let previous = chars[position - 1]
                if previous == "-" || previous == "_"
                    || (previous.properties.isAlphabetic && previous.isASCII)
                    || ("0"..."9").contains(previous) {
                    return nil
                }
            }
            for name in cssFetchFunctions {
                let needle = Array(name.unicodeScalars)
                guard position + needle.count <= chars.count else { continue }
                var hit = true
                for offset in 0..<needle.count {
                    let a = chars[position + offset].value
                    let lowered = (0x41...0x5A).contains(a) ? a + 0x20 : a
                    if lowered != needle[offset].value { hit = false; break }
                }
                if hit { return needle.count }
            }
            return nil
        }
        while index < chars.count {
            guard let length = startsFunction(at: index) else {
                out.append(chars[index])
                index += 1
                continue
            }
            // Find the matching `)`, respecting quotes and nesting.
            var depth = 1
            var cursor = index + length
            var quote: Unicode.Scalar?
            while cursor < chars.count, depth > 0 {
                let c = chars[cursor]
                if let q = quote {
                    if c == "\\" { cursor += 1 } else if c == q { quote = nil }
                } else if c == "\"" || c == "'" {
                    quote = c
                } else if c == "(" {
                    depth += 1
                } else if c == ")" {
                    depth -= 1
                }
                cursor += 1
            }
            var inner = String.UnicodeScalarView()
            inner.append(contentsOf: chars[(index + length)..<max(index + length, cursor - (depth == 0 ? 1 : 0))])
            let innerText = String(inner)
            let urls = remoteURLs(in: innerText)
            let lowerInner = innerText.lowercased()
            if urls.isEmpty, !lowerInner.contains("cid:"), !lowerInner.contains("//") {
                // data: or a relative reference that resolves to nothing:
                // harmless, and kept as written.
                out.append(contentsOf: chars[index..<cursor])
            } else {
                blocked.append(contentsOf: urls)
                out.append(contentsOf: "none".unicodeScalars)
            }
            index = cursor
        }
        return (String(out), blocked)
    }

    /// The http(s) and protocol-relative URLs named inside a CSS function.
    static func remoteURLs(in text: String) -> [String] {
        var found: [String] = []
        let pattern = #"(?i)(https?:)?//[^\s'"()]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let r = Range(match.range, in: text) else { continue }
            var url = String(text[r])
            if url.hasPrefix("//") { url = "https:" + url }
            found.append(url)
        }
        return found
    }

    /// `position:fixed` and `position:sticky` let a message float over the
    /// app's own chrome, so they never survive. Matched on the declaration
    /// with its whitespace removed, because `position:  fixed` and
    /// `position : fixed` are the same thing to a browser and were not to the
    /// string match this replaced. A trailing `!important` is ignored for the
    /// same reason.
    static func isOverlayPositioning(_ declaration: String) -> Bool {
        var collapsed = declaration.lowercased().filter { !$0.isWhitespace }
        if collapsed.hasSuffix("!important") {
            collapsed.removeLast("!important".count)
        }
        return collapsed == "position:fixed"
            || collapsed == "position:sticky"
            || collapsed == "position:-webkit-sticky"
    }

    /// Removes `/* ... */`, including an unterminated one, which a browser
    /// runs to the end of the declaration.
    static func strippingCSSComments(_ value: String) -> String {
        guard value.contains("/*") else { return value }
        var out = String.UnicodeScalarView()
        let chars = Array(value.unicodeScalars)
        var index = 0
        while index < chars.count {
            if chars[index] == "/", index + 1 < chars.count, chars[index + 1] == "*" {
                index += 2
                while index < chars.count {
                    if chars[index] == "*", index + 1 < chars.count, chars[index + 1] == "/" {
                        index += 2
                        break
                    }
                    index += 1
                }
                continue
            }
            out.append(chars[index])
            index += 1
        }
        return String(out)
    }

    /// CSS with its backslash escapes resolved (`\75rl(` → `url(`,
    /// `@\69mport` → `@import`), the way a browser reads it before it decides
    /// what a token is. Hex escapes take up to six digits and swallow one
    /// following whitespace; any other escaped character stands for itself.
    /// NUL, surrogates and out-of-range values become U+FFFD, as in CSS.
    ///
    /// `forOutput` is for text that goes back to the browser: a decoded
    /// backslash is written as `\5c `, so it stays the literal character it
    /// was and cannot start a new escape (`\5c 75rl(` must not become
    /// `\75rl(`, which is `url(`).
    static func decodingCSSEscapes(_ value: String, forOutput: Bool = false) -> String {
        guard value.contains("\\") else { return value }
        let chars = Array(value.unicodeScalars)
        var out = String.UnicodeScalarView()
        var index = 0
        func emit(_ scalar: Unicode.Scalar) {
            if forOutput, scalar == "\\" {
                out.append(contentsOf: "\\5c ".unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        func hexValue(_ scalar: Unicode.Scalar) -> UInt32? {
            switch scalar.value {
            case 0x30...0x39: return scalar.value - 0x30
            case 0x41...0x46: return scalar.value - 0x41 + 10
            case 0x61...0x66: return scalar.value - 0x61 + 10
            default: return nil
            }
        }
        while index < chars.count {
            guard chars[index] == "\\" else {
                out.append(chars[index])
                index += 1
                continue
            }
            index += 1
            guard index < chars.count else { break }
            if hexValue(chars[index]) != nil {
                var code: UInt32 = 0
                var digits = 0
                while index < chars.count, digits < 6, let digit = hexValue(chars[index]) {
                    code = code * 16 + digit
                    digits += 1
                    index += 1
                }
                if index < chars.count, chars[index] == "\r", index + 1 < chars.count, chars[index + 1] == "\n" {
                    index += 2
                } else if index < chars.count, [" ", "\t", "\n", "\r", "\u{0C}"].contains(chars[index]) {
                    index += 1
                }
                emit(code == 0 ? "\u{FFFD}" : (Unicode.Scalar(code) ?? "\u{FFFD}"))
            } else if chars[index] == "\n" || chars[index] == "\r" || chars[index] == "\u{0C}" {
                // An escaped newline is a line continuation: nothing at all.
                index += 1
            } else {
                emit(chars[index])
                index += 1
            }
        }
        return String(out)
    }

    /// Whether escapes are hiding something this sanitizer matches on: the
    /// decoded text names a keyword the text as written does not.
    static func spellsKeywordWithEscapes(_ css: String, decodedLowercased: String) -> Bool {
        guard css.contains("\\") else { return false }
        let written = css.lowercased()
        let keywords = cssFetchFunctions + cssPoison + ["@import", "@font-face", "position", "cid:", "//"]
        return keywords.contains {
            decodedLowercased.components(separatedBy: $0).count != written.components(separatedBy: $0).count
        }
    }

    /// Whether a raw attribute value names an http(s) fetch.
    static func namesRemoteFetch(_ value: String) -> Bool {
        let lowered = value.lowercased()
        return lowered.contains("http://") || lowered.contains("https://")
    }

    // MARK: - Entities

    /// The handful of named entities that actually turn up in mail attributes.
    /// Anything outside this table is left as written, which is the safe
    /// direction: an undecoded entity renders as text, a wrongly decoded one
    /// could change a URL.
    static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "nbsp": "\u{00A0}",
    ]

    /// HTML entities, back to the characters they stand for.
    ///
    /// Attribute values arrive as raw source text, so this has to run before
    /// anything inspects or re-escapes them — both so `&amp;` survives a
    /// round trip unchanged, and so a scheme check sees `javascript:` rather
    /// than `java&#115;cript:`.
    static func decodeEntities(_ value: String) -> String {
        guard value.contains("&") else { return value }
        var out = ""
        out.reserveCapacity(value.count)
        let chars = Array(value)
        var index = 0
        while index < chars.count {
            guard chars[index] == "&" else {
                out.append(chars[index])
                index += 1
                continue
            }
            // The longest thing worth accepting is `&#x10FFFF;`; beyond that
            // it is prose with an ampersand in it, not an entity.
            var cursor = index + 1
            var body = ""
            var terminated = false
            while cursor < chars.count, cursor - index <= 10 {
                if chars[cursor] == ";" {
                    terminated = true
                    break
                }
                body.append(chars[cursor])
                cursor += 1
            }
            if terminated, let replacement = decodedEntityBody(body) {
                out += replacement
                index = cursor + 1
                continue
            }
            out.append("&")
            index += 1
        }
        return out
    }

    private static func decodedEntityBody(_ body: String) -> String? {
        guard !body.isEmpty else { return nil }
        guard body.hasPrefix("#") else { return namedEntities[body.lowercased()] }
        let digits = body.dropFirst()
        let number: UInt32?
        if digits.hasPrefix("x") || digits.hasPrefix("X") {
            number = UInt32(digits.dropFirst(), radix: 16)
        } else {
            number = UInt32(digits, radix: 10)
        }
        guard let number, let scalar = Unicode.Scalar(number) else { return nil }
        return String(Character(scalar))
    }

    /// Returns the URL if its scheme is safe, else nil.
    ///
    /// The scheme is read before any decoding, and control characters are
    /// stripped first: `java\tscript:` and `JaVaScRiPt:` are the two oldest
    /// tricks in this particular book. (Stripping them also rejoins a base64
    /// `data:` URL that arrived folded across lines.)
    static func safeURL(_ raw: String, allowData: Bool) -> String? {
        var stripped = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars where !(scalar.value < 0x20 || scalar.value == 0x7F) {
            stripped.append(scalar)
        }
        let trimmed = String(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }

        guard let colon = trimmed.firstIndex(of: ":") else {
            // No scheme at all: a relative URL, which resolves against a base
            // this app never sets. Harmless, and common in imported mail.
            return trimmed.contains("<") || trimmed.contains(">") ? nil : trimmed
        }
        // A `/` or `?` before the colon means the colon belongs to a path,
        // not a scheme (`foo/bar:baz`).
        let head = trimmed[trimmed.startIndex..<colon]
        if head.contains("/") || head.contains("?") || head.contains("#") { return trimmed }
        let scheme = head.lowercased()
        if scheme == "data" {
            guard allowData else { return nil }
            let lowered = trimmed.prefix(32).lowercased()
            // Only real raster images: `data:image/svg+xml` is a script
            // delivery vehicle, not a picture.
            let safePrefixes = [
                "data:image/png", "data:image/jpeg", "data:image/jpg",
                "data:image/gif", "data:image/webp", "data:image/bmp",
                "data:image/heic", "data:image/avif",
            ]
            return safePrefixes.contains(where: { lowered.hasPrefix($0) }) ? trimmed : nil
        }
        return safeSchemes.contains(scheme) ? trimmed : nil
    }

    static func escape(_ value: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar {
            case "&": out.append(contentsOf: "&amp;".unicodeScalars)
            case "<": out.append(contentsOf: "&lt;".unicodeScalars)
            case ">": out.append(contentsOf: "&gt;".unicodeScalars)
            case "\"": out.append(contentsOf: "&quot;".unicodeScalars)
            case "'": out.append(contentsOf: "&#39;".unicodeScalars)
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    // MARK: - The document the web view actually loads

    /// How a body is shown.
    enum Surface: Equatable, Sendable {
        /// The app's own colours, light or dark. Plain-text mail, and HTML
        /// mail that declares it was designed for a dark background.
        case themed
        /// A white page with dark ink, whatever the app's theme — what HTML
        /// mail was designed on. Forcing the app's dark background under mail
        /// that sets its own dark text colours (almost all of it) is what made
        /// messages unreadable in dark mode: grey-on-charcoal body text, and
        /// white-on-white wherever a table set a white background and the
        /// text inherited the app's light ink.
        case paper
    }

    /// Which surface an HTML body gets.
    static func surface(for sanitized: SanitizedHTML, isHTML: Bool) -> Surface {
        guard isHTML else { return .themed }
        return sanitized.declaresDarkSupport ? .themed : .paper
    }

    /// The id of the element the content sits in, which the reader measures
    /// and scales to fit.
    static let rootElementID = "ms-root"

    /// Wraps sanitized markup in a document with a content-security policy of
    /// its own. Belt, braces, and a third thing: the view also turns
    /// JavaScript off outright.
    static func document(
        body: String, styles: String = "", dark: Bool, surface: Surface = .themed,
        allowRemoteImages: Bool, textScale: Double = 1.0, isPlainText: Bool = false
    ) -> String {
        let imageSources = allowRemoteImages ? "http: https: data: blob:" : "data:"
        // A paper page is always light, and says so: a `prefers-color-scheme:
        // dark` rule in a message that never claimed dark support must not
        // fire and repaint half of it.
        let darkColours = dark && surface == .themed
        let ink = darkColours ? "#e6e6e6" : "#1d1d1f"
        // A themed page is transparent, so the window's own material shows
        // through; a paper page is the white sheet the mail was designed on.
        let background = surface == .paper ? "#ffffff" : "transparent"
        let muted = darkColours ? "#9a9aa0" : "#6e6e73"
        let line = darkColours ? "#3a3a3c" : "#d2d2d7"
        let link = darkColours ? "#4da3ff" : "#0a66d8"
        let scheme = surface == .paper ? "light only" : (dark ? "dark" : "light")
        let percent = Int((max(0.8, min(2.4, textScale)) * 100).rounded())
        // A paper page inside the dark app is a white card; its content needs
        // a margin of its own or it runs into the card's rounded edge.
        let inset = surface == .paper && dark ? "12px 14px 16px" : "2px 0 12px"
        let fontSize = Int((14.0 * (isPlainText ? max(0.8, min(2.4, textScale)) : 1.0)).rounded())
        return """
        <!doctype html>
        <html><head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src \(imageSources); style-src 'unsafe-inline'; font-src data:; script-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'">
        <meta name="referrer" content="no-referrer">
        <meta name="color-scheme" content="\(scheme)">
        <style>
          :root { color-scheme: \(scheme); }
          html { -webkit-text-size-adjust: \(isPlainText ? 100 : percent)%; text-size-adjust: \(isPlainText ? 100 : percent)%; }
          html, body { margin: 0; padding: 0; background: \(background); color: \(ink); }
          body {
            font: \(fontSize)px/1.5 -apple-system, system-ui, sans-serif;
            padding: \(inset);
            overflow-wrap: break-word;
          }
          #\(rootElementID) { display: flow-root; }
          img { max-width: 100%; height: auto; }
          a { color: \(link); }
          pre { white-space: pre-wrap; overflow-wrap: anywhere; font-family: ui-monospace, Menlo, monospace; }
          .ms-plain { white-space: pre-wrap; overflow-wrap: anywhere; }
          .ms-plain .ms-quote { color: \(muted); border-left: 2px solid \(line); padding-left: 10px; display: block; }
          blockquote {
            margin: 0 0 0 2px; padding-left: 12px;
            border-left: 2px solid \(line); color: \(muted);
          }
          img[data-ms-cid], img[data-ms-blocked] { visibility: hidden; }
        </style>
        \(styles.isEmpty ? "" : "<style>\n\(styles)\n</style>")
        </head><body><div id="\(rootElementID)">\(body)</div></body></html>
        """
    }

    /// Kept for callers that only need the sanitized markup in a document.
    static func document(
        for sanitized: SanitizedHTML, dark: Bool, surface: Surface,
        allowRemoteImages: Bool, textScale: Double = 1.0, isPlainText: Bool = false
    ) -> String {
        document(
            body: sanitized.html, styles: sanitized.styles, dark: dark, surface: surface,
            allowRemoteImages: allowRemoteImages, textScale: textScale, isPlainText: isPlainText)
    }

    /// A text/plain body, shown as itself — in the reading face rather than a
    /// terminal one, wrapped to the screen, with web addresses made tappable.
    /// Quote levels get the same left rule the HTML path gives
    /// `<blockquote>`, because a reply is unreadable when every `>` line looks
    /// like body text.
    static func plainTextBody(_ text: String) -> String {
        var out = "<div class=\"ms-plain\">"
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        for line in lines {
            let quoted = line.hasPrefix(">")
            let rendered = linkified(line)
            out += quoted
                ? "<span class=\"ms-quote\">\(rendered)</span>"
                : rendered + "\n"
        }
        out += "</div>"
        return out
    }

    /// Escapes one line of plain text and turns bare http(s) addresses into
    /// links. The address is escaped like everything else, so a `"` in it
    /// cannot break out of the attribute.
    static func linkified(_ line: String) -> String {
        guard line.range(of: "http", options: .caseInsensitive) != nil,
              let regex = try? NSRegularExpression(pattern: #"(?i)\bhttps?://[^\s<>"]+"#)
        else { return escape(line) }
        var out = ""
        var cursor = line.startIndex
        for match in regex.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
            guard var range = Range(match.range, in: line) else { continue }
            // Trailing punctuation belongs to the sentence, not the address.
            while range.upperBound > range.lowerBound,
                  ".,;:!?)]'".contains(line[line.index(before: range.upperBound)]) {
                range = range.lowerBound..<line.index(before: range.upperBound)
            }
            out += escape(String(line[cursor..<range.lowerBound]))
            let url = String(line[range])
            if let safe = safeURL(url, allowData: false) {
                out += "<a href=\"\(escape(safe))\">\(escape(url))</a>"
            } else {
                out += escape(url)
            }
            cursor = range.upperBound
        }
        out += escape(String(line[cursor...]))
        return out
    }
}
