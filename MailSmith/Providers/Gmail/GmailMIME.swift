import Foundation

/// MIME for Gmail: reading the API's parsed part tree and writing RFC 5322
/// messages for `messages.send`.
enum GmailMIME {

    // MARK: base64url

    static func base64URLDecode(_ string: String) -> Data? {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s = s.filter { !$0.isWhitespace }
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Charsets and headers (reading)

    static func encoding(forCharset charset: String?) -> String.Encoding? {
        guard let charset = charset?.trimmingCharacters(in: .whitespaces), !charset.isEmpty else { return nil }
        let cf = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    static func string(from data: Data, charset: String?) -> String {
        if let encoding = encoding(forCharset: charset), let s = String(data: data, encoding: encoding) { return s }
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .windowsCP1252) { return s }
        return String(decoding: data, as: UTF8.self)
    }

    /// A parameter from a header such as `text/plain; charset="utf-8"`.
    static func parameter(_ name: String, in header: String?) -> String? {
        guard let header else { return nil }
        for piece in header.split(separator: ";").dropFirst() {
            let pair = piece.split(separator: "=", maxSplits: 1)
            guard pair.count == 2,
                  pair[0].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(name) == .orderedSame else { continue }
            var value = pair[1].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            return value
        }
        return nil
    }

    private static let encodedWord = try! NSRegularExpression(pattern: "=\\?([^?\\s]+)\\?([bBqQ])\\?([^?\\s]*)\\?=")

    /// Decodes RFC 2047 encoded words; text that has none is returned unchanged.
    static func decodeHeader(_ raw: String) -> String {
        guard raw.contains("=?") else { return raw }
        let ns = raw as NSString
        let matches = encodedWord.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return raw }

        var out = ""
        var position = 0
        // Adjacent words in one charset are joined before decoding: a multi-byte
        // character may be split across them.
        var pendingCharset: String?
        var pendingBytes = Data()
        func flush() {
            guard let charset = pendingCharset else { return }
            let base = charset.split(separator: "*").first.map(String.init) ?? charset
            out += string(from: pendingBytes, charset: base)
            pendingCharset = nil
            pendingBytes = Data()
        }
        for match in matches {
            let gap = ns.substring(with: NSRange(location: position, length: match.range.location - position))
            let charset = ns.substring(with: match.range(at: 1))
            let kind = ns.substring(with: match.range(at: 2)).lowercased()
            let payload = ns.substring(with: match.range(at: 3))
            let bytes: Data? = kind == "b" ? Data(base64Encoded: padded(payload)) : decodeQ(payload)
            position = match.range.location + match.range.length
            guard let bytes else {
                flush()
                out += gap + ns.substring(with: match.range)
                continue
            }
            let gapIsBlank = gap.allSatisfy { $0.isWhitespace }
            if !(gapIsBlank && pendingCharset != nil) {
                flush()
                out += gap
            } else if pendingCharset?.caseInsensitiveCompare(charset) != .orderedSame {
                flush()
            }
            pendingCharset = charset
            pendingBytes.append(bytes)
        }
        flush()
        out += ns.substring(from: position)
        return out
    }

    private static func padded(_ base64: String) -> String {
        var s = base64
        while s.count % 4 != 0 { s.append("=") }
        return s
    }

    private static func decodeQ(_ text: String) -> Data? {
        var out = Data()
        let bytes = Array(text.utf8)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == UInt8(ascii: "_") {
                out.append(0x20); i += 1
            } else if b == UInt8(ascii: "=") {
                guard i + 2 < bytes.count,
                      let value = UInt8(String(decoding: bytes[(i + 1)...(i + 2)], as: UTF8.self), radix: 16) else { return nil }
                out.append(value); i += 3
            } else {
                out.append(b); i += 1
            }
        }
        return out
    }

    static func parseDate(_ raw: String) -> Date? {
        // Drop a trailing comment such as "(UTC)".
        let value = raw.replacingOccurrences(of: "\\s*\\([^)]*\\)\\s*$", with: "", options: .regularExpression)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z", "EEE, d MMM yyyy HH:mm:ss zzz"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    // MARK: Part tree (reading)

    struct ParsedBody: Equatable {
        var html: String?
        var text: String?
        var attachments: [AttachmentInfo] = []
    }

    /// Prefix of an `AttachmentInfo.id` for a part whose bytes were inline in the
    /// message (no attachment id); the rest is the part id.
    static let inlinePartPrefix = "part:"

    static func parseBody(_ payload: GmailPart) -> ParsedBody {
        var attachments: [AttachmentInfo] = []
        let content = walk(payload, attachments: &attachments)
        return ParsedBody(html: content.html, text: content.text, attachments: attachments)
    }

    private static func walk(_ part: GmailPart, attachments: inout [AttachmentInfo]) -> (html: String?, text: String?) {
        let mime = (part.mimeType ?? "").lowercased()
        let children = part.parts ?? []

        if mime.hasPrefix("multipart/") || (!children.isEmpty && (part.filename ?? "").isEmpty) {
            let results = children.map { walk($0, attachments: &attachments) }
            if mime == "multipart/alternative" {
                // Renderings of the same content: one of each kind is enough.
                return (results.compactMap(\.html).first, results.compactMap(\.text).first)
            }
            let htmls = results.compactMap(\.html)
            let texts = results.compactMap(\.text)
            return (htmls.isEmpty ? nil : htmls.joined(separator: "\n"),
                    texts.isEmpty ? nil : texts.joined(separator: "\n"))
        }

        let filename = part.filename ?? ""
        let disposition = (part.header("Content-Disposition") ?? "").lowercased()
        let isBodyText = (mime == "text/plain" || mime == "text/html")
            && filename.isEmpty && !disposition.hasPrefix("attachment") && part.body?.data != nil
        if isBodyText, let encoded = part.body?.data, let data = base64URLDecode(encoded) {
            let text = string(from: data, charset: parameter("charset", in: part.header("Content-Type")))
            return mime == "text/html" ? (text, nil) : (nil, text)
        }

        let attachmentID = part.body?.attachmentId
        let hasInlineData = !(part.body?.data ?? "").isEmpty
        guard !filename.isEmpty || attachmentID != nil || (hasInlineData && !mime.hasPrefix("text/")) else {
            return (nil, nil)
        }
        let id: String
        if let attachmentID, !attachmentID.isEmpty {
            id = attachmentID
        } else if let partID = part.partId, hasInlineData {
            id = inlinePartPrefix + partID
        } else {
            return (nil, nil)
        }
        let contentID = (part.header("Content-ID") ?? part.header("X-Attachment-Id"))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }
            .flatMap { $0.isEmpty ? nil : $0 }
        attachments.append(AttachmentInfo(
            id: id,
            filename: filename.isEmpty ? defaultFilename(mime: mime, index: attachments.count + 1) : decodeHeader(filename),
            mimeType: mime.isEmpty ? "application/octet-stream" : mime,
            size: part.body?.size ?? 0,
            contentID: contentID))
        return (nil, nil)
    }

    private static func defaultFilename(mime: String, index: Int) -> String {
        let known = ["image/png": "png", "image/jpeg": "jpg", "image/gif": "gif", "image/webp": "webp",
                     "text/plain": "txt", "text/html": "html", "application/pdf": "pdf",
                     "message/rfc822": "eml", "text/calendar": "ics"]
        return "attachment-\(index)" + (known[mime].map { "." + $0 } ?? "")
    }

    /// Finds a part by its part id (for attachments that had no attachment id).
    static func part(withID partID: String, in root: GmailPart) -> GmailPart? {
        if root.partId == partID { return root }
        for child in root.parts ?? [] {
            if let found = part(withID: partID, in: child) { return found }
        }
        return nil
    }

    // MARK: Building (writing)

    /// Builds the full RFC 5322 message. `boundary` is called once per multipart.
    static func build(_ message: OutgoingMessage, date: Date = Date(),
                      boundary: () -> String = { "=_mailsmith_" + UUID().uuidString.replacingOccurrences(of: "-", with: "") }) -> Data {
        var headers: [String] = []
        headers.append("From: " + addressList([message.from], prefixLength: 6))
        if !message.to.isEmpty { headers.append("To: " + addressList(message.to, prefixLength: 4)) }
        if !message.cc.isEmpty { headers.append("Cc: " + addressList(message.cc, prefixLength: 4)) }
        // Gmail reads Bcc for delivery and strips it from what recipients get.
        if !message.bcc.isEmpty { headers.append("Bcc: " + addressList(message.bcc, prefixLength: 5)) }
        headers.append("Subject: " + encodeUnstructured(message.subject, prefixLength: 9))
        headers.append("Date: " + dateHeader(date))
        if let inReplyTo = cleanHeaderValue(message.inReplyToHeader) {
            headers.append("In-Reply-To: " + inReplyTo)
        }
        if let references = cleanHeaderValue(message.referencesHeader) ?? cleanHeaderValue(message.inReplyToHeader) {
            headers.append("References: " + foldAtSpaces(references, prefixLength: 12))
        }
        headers.append("MIME-Version: 1.0")

        var body: Entity = textEntity(message.text, subtype: "plain")
        if let html = message.html, !html.isEmpty {
            body = multipart("alternative", [body, textEntity(html, subtype: "html")], boundary: boundary())
        }
        if !message.attachments.isEmpty {
            body = multipart("mixed", [body] + message.attachments.map(attachmentEntity), boundary: boundary())
        }

        var out = Data()
        out.append(Data((headers + body.headers).joined(separator: "\r\n").utf8))
        out.append(Data("\r\n\r\n".utf8))
        out.append(body.content)
        return out
    }

    private struct Entity {
        var headers: [String]
        var content: Data
    }

    private static func textEntity(_ text: String, subtype: String) -> Entity {
        Entity(headers: ["Content-Type: text/\(subtype); charset=utf-8", "Content-Transfer-Encoding: quoted-printable"],
               content: Data(quotedPrintable(text).utf8))
    }

    private static func attachmentEntity(_ attachment: OutgoingAttachment) -> Entity {
        let type = attachment.mimeType.range(of: "^[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+$", options: .regularExpression) != nil
            ? attachment.mimeType : "application/octet-stream"
        let filename = attachment.filename.replacingOccurrences(of: "[\\r\\n\\x00/\\\\]", with: "_", options: .regularExpression)
        let name = filename.isEmpty ? "attachment" : filename
        let typeHeader: String
        let dispositionHeader: String
        if name.allSatisfy(\.isASCII) {
            let quoted = quote(name)
            typeHeader = "Content-Type: \(type); name=\(quoted)"
            dispositionHeader = "Content-Disposition: attachment; filename=\(quoted)"
        } else {
            // RFC 2231 for the disposition; an encoded word in `name` for older clients.
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._")
            let percent = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "attachment"
            typeHeader = "Content-Type: \(type);\r\n name=\"\(encodedWords(name, firstLineRoom: 60).joined(separator: "\r\n "))\""
            dispositionHeader = "Content-Disposition: attachment;\r\n filename*=UTF-8''\(percent)"
        }
        let base64 = attachment.data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        return Entity(headers: [typeHeader, dispositionHeader, "Content-Transfer-Encoding: base64"],
                      content: Data(base64.utf8))
    }

    private static func multipart(_ subtype: String, _ parts: [Entity], boundary: String) -> Entity {
        var content = Data()
        for part in parts {
            content.append(Data("--\(boundary)\r\n".utf8))
            content.append(Data(part.headers.joined(separator: "\r\n").utf8))
            content.append(Data("\r\n\r\n".utf8))
            content.append(part.content)
            content.append(Data("\r\n".utf8))
        }
        content.append(Data("--\(boundary)--\r\n".utf8))
        return Entity(headers: ["Content-Type: multipart/\(subtype); boundary=\"\(boundary)\""], content: content)
    }

    // MARK: Header encoding (writing)

    /// Strips anything that could start a new header line.
    private static func singleLine(_ value: String) -> String {
        value.replacingOccurrences(of: "[\\r\\n\\x00]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func cleanHeaderValue(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = singleLine(value).filter(\.isASCII)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func quote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func dateHeader(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: date)
    }

    /// RFC 2047 "B" encoded words covering `text`, each at most 75 characters,
    /// never splitting a character.
    static func encodedWords(_ text: String, firstLineRoom: Int) -> [String] {
        let overhead = "=?UTF-8?B??=".count
        func byteLimit(room: Int) -> Int { max(3, ((min(room, 75) - overhead) / 4) * 3) }
        var words: [String] = []
        var chunk = Data()
        var limit = byteLimit(room: firstLineRoom)
        for character in text {
            let bytes = Data(String(character).utf8)
            if !chunk.isEmpty, chunk.count + bytes.count > limit {
                words.append("=?UTF-8?B?\(chunk.base64EncodedString())?=")
                chunk = Data()
                limit = byteLimit(room: 75)
            }
            chunk.append(bytes)
        }
        if !chunk.isEmpty { words.append("=?UTF-8?B?\(chunk.base64EncodedString())?=") }
        return words
    }

    /// An unstructured header value (Subject): plain when ASCII, encoded words otherwise.
    static func encodeUnstructured(_ value: String, prefixLength: Int) -> String {
        let text = singleLine(value)
        if text.allSatisfy(\.isASCII) { return foldAtSpaces(text, prefixLength: prefixLength) }
        return encodedWords(text, firstLineRoom: 76 - prefixLength).joined(separator: "\r\n ")
    }

    private static func foldAtSpaces(_ text: String, prefixLength: Int) -> String {
        var lines: [String] = []
        var line = ""
        var room = 78 - prefixLength
        for word in text.split(separator: " ", omittingEmptySubsequences: true) {
            if !line.isEmpty, line.count + 1 + word.count > room {
                lines.append(line)
                line = String(word)
                room = 77
            } else {
                line += line.isEmpty ? String(word) : " " + word
            }
        }
        if !line.isEmpty { lines.append(line) }
        return lines.joined(separator: "\r\n ")
    }

    private static let atomCharacters = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-/=?^_`{|}~ ")

    static func encodeAddress(_ address: EmailAddress) -> String {
        let email = singleLine(address.email).replacingOccurrences(of: "[<>,;\\s]", with: "", options: .regularExpression)
        guard let rawName = address.name.map(singleLine), !rawName.isEmpty else { return email }
        let name: String
        if !rawName.allSatisfy(\.isASCII) {
            name = encodedWords(rawName, firstLineRoom: 60).joined(separator: "\r\n ")
        } else if rawName.unicodeScalars.allSatisfy(atomCharacters.contains) {
            name = rawName
        } else {
            name = quote(rawName)
        }
        return "\(name) <\(email)>"
    }

    private static func addressList(_ addresses: [EmailAddress], prefixLength: Int) -> String {
        var out = ""
        var lineLength = prefixLength
        for (index, address) in addresses.enumerated() {
            let encoded = encodeAddress(address)
            let lastLine = encoded.components(separatedBy: "\r\n ").last ?? encoded
            if index > 0 {
                if lineLength + 2 + encoded.count > 78 {
                    out += ",\r\n "
                    lineLength = 1
                } else {
                    out += ", "
                    lineLength += 2
                }
            }
            out += encoded
            lineLength = encoded.contains("\r\n") ? 1 + lastLine.count : lineLength + encoded.count
        }
        return out
    }

    // MARK: Quoted-printable

    static func quotedPrintable(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let hex = Array("0123456789ABCDEF")
        var out = ""
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        for (lineIndex, line) in lines.enumerated() {
            let bytes = Array(line.utf8)
            var column = 0
            for (i, byte) in bytes.enumerated() {
                let isLast = i == bytes.count - 1
                var token: String
                let printable = (byte >= 33 && byte <= 126 && byte != UInt8(ascii: "="))
                let space = byte == 0x20 || byte == 0x09
                // A leading dot or "From " would be mangled by some relays.
                let risky = (i == 0 && byte == UInt8(ascii: ".")) || (i == 0 && byte == UInt8(ascii: "F") && line.hasPrefix("From "))
                if (printable && !risky) || (space && !isLast) {
                    token = String(UnicodeScalar(byte))
                } else {
                    token = "=" + String(hex[Int(byte >> 4)]) + String(hex[Int(byte & 0x0F)])
                }
                if column + token.count > 75 {
                    out += "=\r\n"
                    column = 0
                }
                out += token
                column += token.count
            }
            if lineIndex < lines.count - 1 { out += "\r\n" }
        }
        return out
    }
}
