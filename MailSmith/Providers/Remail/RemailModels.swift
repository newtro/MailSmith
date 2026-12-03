import Foundation

// MARK: - Provider message ids

/// The id MailSmith stores for a Remail row.
///
/// One Remail login covers several mailboxes (its own plus linked ones) and the
/// server's row key is `(mailbox_id, id)`, never `id` alone, so the mailbox is
/// part of the stored id: `"<mailbox_id>:<id>"`. Drafts are a separate
/// resource on the server and are stored as `"draft:<mailbox_id>:<id>"`.
enum RemailMessageID: Hashable, Sendable {
    case message(mailbox: String?, id: String)
    case draft(mailbox: String?, id: String)

    init(_ raw: String) {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        func box(_ s: String) -> String? { s.isEmpty ? nil : s }
        if parts.first == "draft", parts.count == 3 {
            self = .draft(mailbox: box(parts[1]), id: parts[2])
        } else if parts.first == "draft", parts.count == 2 {
            self = .draft(mailbox: nil, id: parts[1])
        } else if parts.count == 2 {
            self = .message(mailbox: box(parts[0]), id: parts[1])
        } else {
            // A bare id (a server from before linked inboxes): any mailbox, own preferred.
            self = .message(mailbox: nil, id: raw)
        }
    }

    var encoded: String {
        switch self {
        case .message(let mailbox, let id): return mailbox.map { "\($0):\(id)" } ?? id
        case .draft(let mailbox, let id): return "draft:\(mailbox ?? ""):\(id)"
        }
    }

    var mailbox: String? {
        switch self {
        case .message(let mailbox, _), .draft(let mailbox, _): return mailbox
        }
    }

    var serverID: String {
        switch self {
        case .message(_, let id), .draft(_, let id): return id
        }
    }
}

// MARK: - Provider label ids

/// The id MailSmith stores for a Remail label.
///
/// A label belongs to one mailbox, and a message's labels are always the
/// labels of the mailbox its row belongs to. So, like a message id, a label
/// id carries its mailbox: `"<mailbox_id>:<label_id>"`. That is what says
/// which mailbox to list for a label view, and which messages a label can be
/// attached to. A server that names no mailbox gives a bare `"<label_id>"`.
struct RemailLabelID: Hashable, Sendable {
    var mailbox: String?
    var serverID: String

    init(mailbox: String?, serverID: String) {
        self.mailbox = mailbox?.isEmpty == true ? nil : mailbox
        self.serverID = serverID
    }

    init(_ raw: String) {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 2 {
            self.init(mailbox: parts[0], serverID: parts[1])
        } else {
            self.init(mailbox: nil, serverID: raw)
        }
    }

    var encoded: String { mailbox.map { "\($0):\(serverID)" } ?? serverID }
}

enum RemailColor {
    /// The server stores `#rrggbb` in whatever case it was given; MailSmith
    /// wants `#RRGGBB`. Anything else has no colour.
    static func hex(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.hasPrefix("#") { value.removeFirst() }
        if value.count == 3 { value = value.map { "\($0)\($0)" }.joined() }
        guard value.count == 6, value.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + value.uppercased()
    }
}

// MARK: - Folders

/// Remail's folders are exactly inbox, archive, trash, spam, sent. Drafts are
/// not a folder there (`/api/mail/drafts`), but they are one here.
enum RemailFolder {
    /// The folders a cold start lists, in the order they are fetched.
    static let listed = ["inbox", "sent", "archive", "spam", "trash"]

    static func role(_ name: String) -> FolderRole {
        switch name.lowercased() {
        case "inbox": return .inbox
        case "sent": return .sent
        case "archive": return .archive
        case "spam", "junk": return .junk
        case "trash": return .trash
        case "drafts": return .drafts
        default: return .archive
        }
    }

    /// The server's name for a role; nil for drafts, which no message can be moved into.
    static func name(_ role: FolderRole) -> String? {
        switch role {
        case .inbox: return "inbox"
        case .sent: return "sent"
        case .archive: return "archive"
        case .junk: return "spam"
        case .trash: return "trash"
        case .drafts: return nil
        }
    }
}

// MARK: - Decoding helpers

enum RemailDate {
    /// Timestamps arrive with millisecond, microsecond or no fraction.
    static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: raw) { return date }
        // A fraction the formatter will not take (e.g. 6+ digits): drop it.
        if let dot = raw.firstIndex(of: "."),
           let end = raw[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            return plain.date(from: String(raw[..<dot]) + String(raw[end...]))
        }
        return nil
    }

    static func string(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

/// Decodes to nil instead of failing, so one bad row cannot hide a whole page.
struct RemailLossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

private extension KeyedDecodingContainer {
    /// A missing key, a null and a value of the wrong type all read as nil.
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }
}

// MARK: - Wire shapes

/// `MessageSummary` as every list route sends it. Only `id` is required.
struct RemailWireSummary: Decodable {
    struct Label: Decodable { var id: String }

    var id: String
    var threadID: String?
    var direction: String?
    var from: String
    var fromName: String
    var to: [String]
    var subject: String
    var snippet: String
    var attachmentCount: Int
    var receivedAt: Date?
    var folder: String
    var read: Bool
    var starred: Bool
    /// The server's label ids, as sent (no mailbox).
    var labels: [String]
    var mailboxID: String?
    var mailboxEmail: String?

    enum CodingKeys: String, CodingKey {
        case id, direction, from, to, subject, snippet, folder, read, starred, labels
        case threadID = "thread_id", fromName = "from_name", attachmentCount = "attachment_count"
        case receivedAt = "received_at", mailboxID = "mailbox_id", mailboxEmail = "mailbox_email"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        threadID = c.lenient(String.self, .threadID)
        direction = c.lenient(String.self, .direction)
        from = c.lenient(String.self, .from) ?? ""
        fromName = c.lenient(String.self, .fromName) ?? ""
        to = c.lenient([String].self, .to) ?? []
        subject = c.lenient(String.self, .subject) ?? ""
        snippet = c.lenient(String.self, .snippet) ?? ""
        attachmentCount = c.lenient(Int.self, .attachmentCount) ?? 0
        receivedAt = RemailDate.parse(c.lenient(String.self, .receivedAt))
        folder = c.lenient(String.self, .folder) ?? "inbox"
        read = c.lenient(Bool.self, .read) ?? false
        starred = c.lenient(Bool.self, .starred) ?? false
        labels = (c.lenient([RemailLossy<Label>].self, .labels) ?? []).compactMap { $0.value?.id }
        mailboxID = c.lenient(String.self, .mailboxID)
        mailboxEmail = c.lenient(String.self, .mailboxEmail)
    }

    var messageID: RemailMessageID { .message(mailbox: mailboxID, id: id) }

    /// The row's labels as stored ids: they are the labels of the row's mailbox.
    var labelIDs: [String] { labels.map { RemailLabelID(mailbox: mailboxID, serverID: $0).encoded } }

    func summary(accountID: String) -> MessageSummary {
        // `from` is the header address and `from_name` its (sender-controlled)
        // display name; a row with neither still needs something to show.
        let sender = EmailAddress.parse(from).map { EmailAddress(name: fromName.isEmpty ? $0.name : fromName, email: $0.email) }
            ?? EmailAddress(name: fromName, email: from)
        return MessageSummary(
            ref: MessageRef(accountID: accountID, id: messageID.encoded),
            // The server groups conversations itself (replies inherit the
            // parent's thread_id); nothing is derived client-side.
            threadID: threadID ?? id,
            folder: RemailFolder.role(folder),
            from: sender,
            to: RemailAddresses.parse(to),
            subject: subject,
            snippet: snippet,
            date: receivedAt ?? Date(timeIntervalSince1970: 0),
            isRead: read,
            isStarred: starred,
            hasAttachments: attachmentCount > 0,
            labels: labelIDs)
    }
}

enum RemailAddresses {
    /// Address strings as stored (`a@b.c` or `Name <a@b.c>`), kept even when unparseable.
    static func parse(_ raw: [String]) -> [EmailAddress] {
        raw.compactMap { entry in
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return EmailAddress.parse(trimmed) ?? EmailAddress(email: trimmed)
        }
    }
}

struct RemailWireList: Decodable {
    var messages: [RemailWireSummary]
    var nextCursor: String?

    enum CodingKeys: String, CodingKey { case messages, nextCursor = "next_cursor" }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        messages = (c.lenient([RemailLossy<RemailWireSummary>].self, .messages) ?? []).compactMap(\.value)
        nextCursor = c.lenient(String.self, .nextCursor)
    }
}

struct RemailWireChanges: Decodable {
    struct StateChange: Decodable {
        var id: String
        var folder: String?
        var read: Bool?
        var starred: Bool?
        var mailboxID: String?

        enum CodingKeys: String, CodingKey { case id, folder, read, starred, mailboxID = "mailbox_id" }

        var messageID: RemailMessageID { .message(mailbox: mailboxID, id: id) }
    }

    struct Removed: Decodable {
        var id: String
        var mailboxID: String?

        enum CodingKeys: String, CodingKey { case id, mailboxID = "mailbox_id" }

        var messageID: RemailMessageID { .message(mailbox: mailboxID, id: id) }
    }

    var nextCursor: String
    var truncated: Bool
    var messages: [RemailWireSummary]
    var stateChanges: [StateChange]
    var removed: [Removed]

    enum CodingKeys: String, CodingKey {
        case messages, truncated, removed
        case nextCursor = "next_cursor", stateChanges = "state_changes"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Without a watermark there is nothing to resume from: that is a failure.
        nextCursor = try c.decode(String.self, forKey: .nextCursor)
        truncated = c.lenient(Bool.self, .truncated) ?? false
        messages = (c.lenient([RemailLossy<RemailWireSummary>].self, .messages) ?? []).compactMap(\.value)
        stateChanges = (c.lenient([RemailLossy<StateChange>].self, .stateChanges) ?? []).compactMap(\.value)
        removed = (c.lenient([RemailLossy<Removed>].self, .removed) ?? []).compactMap(\.value)
    }
}

/// `GET /api/mail/messages/{id}`: a summary plus the body.
struct RemailWireDetail: Decodable {
    struct Person: Decodable {
        var name: String?
        var address: String

        var emailAddress: EmailAddress { EmailAddress(name: name, email: address) }
    }

    struct People: Decodable {
        var to: [Person]
        var cc: [Person]
        var bcc: [Person]
        var replyTo: [Person]

        enum CodingKeys: String, CodingKey { case to, cc, bcc, replyTo = "reply_to" }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func list(_ key: CodingKeys) -> [Person] {
                (c.lenient([RemailLossy<Person>].self, key) ?? []).compactMap(\.value)
            }
            to = list(.to); cc = list(.cc); bcc = list(.bcc); replyTo = list(.replyTo)
        }
    }

    struct Attachment: Decodable {
        var id: String
        var filename: String
        var contentType: String
        var size: Int
        var contentID: String?

        enum CodingKeys: String, CodingKey {
            case id, filename, size
            case contentType = "content_type", sizeBytes = "size_bytes", contentID = "content_id"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            filename = c.lenient(String.self, .filename) ?? "attachment"
            contentType = c.lenient(String.self, .contentType) ?? "application/octet-stream"
            size = c.lenient(Int.self, .sizeBytes) ?? c.lenient(Int.self, .size) ?? 0
            contentID = c.lenient(String.self, .contentID)
        }

        var info: AttachmentInfo {
            var cid = contentID?.trimmingCharacters(in: .whitespaces)
            if let value = cid, value.hasPrefix("<"), value.hasSuffix(">"), value.count >= 2 {
                cid = String(value.dropFirst().dropLast())
            }
            return AttachmentInfo(id: id, filename: filename, mimeType: contentType, size: size,
                                  contentID: cid?.isEmpty == true ? nil : cid)
        }
    }

    /// A header value is a string on the wire; an array from an odd row is joined.
    private struct HeaderValue: Decodable {
        var text: String?
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) { text = s }
            else if let list = try? c.decode([String].self) { text = list.joined(separator: " ") }
            else { text = nil }
        }
    }

    var summary: RemailWireSummary
    var html: String?
    var text: String?
    var cc: [String]
    var bcc: [String]
    var addresses: People?
    var inReplyTo: String?
    var messageIDHeader: String?
    /// Lowercased header names.
    var headers: [String: String]
    var attachments: [Attachment]

    enum CodingKeys: String, CodingKey {
        case html, text, cc, bcc, addresses, headers, attachments
        case inReplyTo = "in_reply_to", messageIDHeader = "message_id_header"
    }

    init(from decoder: Decoder) throws {
        summary = try RemailWireSummary(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        html = c.lenient(String.self, .html)
        text = c.lenient(String.self, .text)
        cc = c.lenient([String].self, .cc) ?? []
        bcc = c.lenient([String].self, .bcc) ?? []
        addresses = c.lenient(People.self, .addresses)
        inReplyTo = c.lenient(String.self, .inReplyTo)
        messageIDHeader = c.lenient(String.self, .messageIDHeader)
        var folded: [String: String] = [:]
        for (name, value) in c.lenient([String: HeaderValue].self, .headers) ?? [:] {
            if let text = value.text { folded[name.lowercased()] = text }
        }
        headers = folded
        attachments = (c.lenient([RemailLossy<Attachment>].self, .attachments) ?? []).compactMap(\.value)
    }

    func body(ref: MessageRef) -> MessageBody {
        func nonEmpty(_ s: String?) -> String? { s?.isEmpty == false ? s : nil }
        return MessageBody(
            ref: ref,
            html: nonEmpty(html),
            text: nonEmpty(text),
            // `addresses` is what the message's headers name; the bare lists
            // are what the row stored (older servers send only those).
            to: addresses.map { $0.to.map(\.emailAddress) },
            cc: addresses.map { $0.cc.map(\.emailAddress) } ?? RemailAddresses.parse(cc),
            bcc: addresses.map { $0.bcc.map(\.emailAddress) } ?? RemailAddresses.parse(bcc),
            replyTo: addresses?.replyTo.map(\.emailAddress)
                ?? headers["reply-to"].map(EmailAddress.parseList) ?? [],
            messageIDHeader: nonEmpty(messageIDHeader) ?? nonEmpty(headers["message-id"]),
            references: nonEmpty(headers["references"]) ?? nonEmpty(inReplyTo),
            attachments: attachments.map(\.info))
    }
}

/// A label as `/api/mail/labels` sends it (list, and `{"label": …}` on create).
struct RemailWireLabel: Decodable {
    var id: String
    var name: String
    var color: String?
    var mailboxID: String?
    var mailboxEmail: String?

    enum CodingKeys: String, CodingKey {
        case id, name, color, mailboxID = "mailbox_id", mailboxEmail = "mailbox_email"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = c.lenient(String.self, .name) ?? ""
        color = c.lenient(String.self, .color)
        mailboxID = c.lenient(String.self, .mailboxID)
        mailboxEmail = c.lenient(String.self, .mailboxEmail)
    }

    var labelID: RemailLabelID { RemailLabelID(mailbox: mailboxID, serverID: id) }

    /// `ownEmail` is the address the account signed in as. Two mailboxes can
    /// each have a "Receipts"; a linked mailbox's label says whose it is.
    func label(accountID: String, ownEmail: String) -> MailLabel {
        var shown = name
        if let email = mailboxEmail, !email.isEmpty, email.caseInsensitiveCompare(ownEmail) != .orderedSame {
            shown += " (\(email))"
        }
        return MailLabel(accountID: accountID, labelID: labelID.encoded, name: shown,
                         colorHex: RemailColor.hex(color))
    }
}

struct RemailWireLabels: Decodable {
    var labels: [RemailWireLabel]

    enum CodingKeys: String, CodingKey { case labels }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        labels = (c.lenient([RemailLossy<RemailWireLabel>].self, .labels) ?? []).compactMap(\.value)
    }
}

struct RemailWireLabelCreated: Decodable {
    var label: RemailWireLabel
}

/// `POST /api/mail/messages/{id}/labels`: the message's labels after the change.
struct RemailWireMessageLabels: Decodable {
    var labels: [String]

    enum CodingKeys: String, CodingKey { case labels }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        labels = (c.lenient([RemailLossy<RemailWireSummary.Label>].self, .labels) ?? []).compactMap { $0.value?.id }
    }
}

/// `GET /api/mail/drafts`: autosaved compose state, not a message.
struct RemailWireDrafts: Decodable {
    struct Draft: Decodable {
        var id: String
        var from: String
        var to: [String]
        var cc: [String]
        var bcc: [String]
        var subject: String
        var text: String?
        var html: String?
        var updatedAt: String
        var mailboxID: String?
        var mailboxEmail: String?

        enum CodingKeys: String, CodingKey {
            case id, subject
            case from = "from_address", to = "to_addresses", cc = "cc_addresses", bcc = "bcc_addresses"
            case text = "body_text", html = "body_html", updatedAt = "updated_at"
            case mailboxID = "mailbox_id", mailboxEmail = "mailbox_email"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            from = c.lenient(String.self, .from) ?? ""
            to = c.lenient([String].self, .to) ?? []
            cc = c.lenient([String].self, .cc) ?? []
            bcc = c.lenient([String].self, .bcc) ?? []
            subject = c.lenient(String.self, .subject) ?? ""
            text = c.lenient(String.self, .text)
            html = c.lenient(String.self, .html)
            updatedAt = c.lenient(String.self, .updatedAt) ?? ""
            mailboxID = c.lenient(String.self, .mailboxID)
            mailboxEmail = c.lenient(String.self, .mailboxEmail)
        }

        var messageID: RemailMessageID { .draft(mailbox: mailboxID, id: id) }

        func summary(accountID: String) -> MessageSummary {
            let author = from.isEmpty ? (mailboxEmail ?? "") : from
            let plain = text?.isEmpty == false ? text! : (html.map(HTMLText.plain) ?? "")
            let snippet = plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return MessageSummary(
                ref: MessageRef(accountID: accountID, id: messageID.encoded),
                threadID: "draft:\(id)",
                folder: .drafts,
                from: EmailAddress.parse(author) ?? EmailAddress(email: author),
                to: RemailAddresses.parse(to),
                subject: subject,
                snippet: String(snippet.prefix(200)),
                date: RemailDate.parse(updatedAt) ?? Date(timeIntervalSince1970: 0),
                isRead: true,
                isStarred: false,
                hasAttachments: false)
        }

        func body(ref: MessageRef) -> MessageBody {
            MessageBody(ref: ref,
                        html: html?.isEmpty == false ? html : nil,
                        text: text?.isEmpty == false ? text : nil,
                        cc: RemailAddresses.parse(cc),
                        bcc: RemailAddresses.parse(bcc))
        }
    }

    var drafts: [Draft]

    enum CodingKeys: String, CodingKey { case drafts }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        drafts = (c.lenient([RemailLossy<Draft>].self, .drafts) ?? []).compactMap(\.value)
    }
}

/// `GET /api/mail/senders`: the From choices, per mailbox, own first.
struct RemailWireSenders: Decodable {
    struct Grant: Decodable {
        var domain: String
        var canSend: Bool
        var canUseUnassigned: Bool
        var addresses: [String]

        enum CodingKeys: String, CodingKey {
            case domain, addresses, canSend = "can_send", canUseUnassigned = "can_use_unassigned"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            domain = (c.lenient(String.self, .domain) ?? "").lowercased()
            canSend = c.lenient(Bool.self, .canSend) ?? true
            canUseUnassigned = c.lenient(Bool.self, .canUseUnassigned) ?? false
            addresses = c.lenient([String].self, .addresses) ?? []
        }
    }

    struct Mailbox: Decodable {
        var id: String
        var email: String
        var name: String
        var own: Bool
        var domains: [Grant]

        enum CodingKeys: String, CodingKey {
            case own, domains, id = "mailbox_id", email = "mailbox_email", name = "mailbox_name"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            email = c.lenient(String.self, .email) ?? ""
            name = c.lenient(String.self, .name) ?? ""
            own = c.lenient(Bool.self, .own) ?? false
            domains = (c.lenient([RemailLossy<Grant>].self, .domains) ?? []).compactMap(\.value)
        }

        /// The addresses this mailbox is known to send as: its own address
        /// when a grant covers it, then every assigned address. (A catch-all
        /// grant allows more, but only the server knows which are unclaimed.)
        var sendable: [String] {
            var out: [String] = []
            let grants = domains.filter(\.canSend)
            let mine = email.lowercased()
            if let at = mine.lastIndex(of: "@") {
                let domain = String(mine[mine.index(after: at)...])
                let covered = grants.contains { grant in
                    grant.domain == domain
                        && (grant.canUseUnassigned || grant.addresses.contains { $0.lowercased() == mine })
                }
                if covered { out.append(email) }
            }
            for grant in grants { out.append(contentsOf: grant.addresses) }
            return out
        }
    }

    var mailboxes: [Mailbox]

    enum CodingKeys: String, CodingKey { case mailboxes }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mailboxes = (c.lenient([RemailLossy<Mailbox>].self, .mailboxes) ?? []).compactMap(\.value)
    }
}

/// `GET /api/auth/me`, the parts this client reads.
struct RemailWireMe: Decodable {
    struct User: Decodable {
        var id: String?
        var email: String?
        var name: String?
    }

    struct Mailbox: Decodable {
        var id: String
    }

    var user: User
    var mailboxes: [Mailbox]

    enum CodingKeys: String, CodingKey { case user, mailboxes }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        user = try c.decode(User.self, forKey: .user)
        mailboxes = (c.lenient([RemailLossy<Mailbox>].self, .mailboxes) ?? []).compactMap(\.value)
    }

    /// The accessible mailboxes as one comparable value.
    var mailboxKey: [String] { mailboxes.map(\.id).sorted() }
}

// MARK: - Sync cursor

/// What `sync` hands the store between calls: the server's `/changes` cursor
/// for the `all` selection, plus the two things `/changes` does not report.
struct RemailCursor: Codable, Equatable {
    var v = 1
    /// The server's opaque `/changes` cursor (valid only for `mailbox=all`).
    var changes: String
    /// Mailbox ids the cursor covers. A link added or removed starts over,
    /// because a new mailbox's existing mail never arrives through `/changes`.
    var mailboxes: [String]
    /// Known drafts: provider id → `updated_at`. Drafts are not in `/changes`.
    var drafts: [String: String]

    var encoded: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self))?.base64EncodedString() ?? ""
    }

    static func decode(_ raw: String) -> RemailCursor? {
        guard let data = Data(base64Encoded: raw),
              let cursor = try? JSONDecoder().decode(RemailCursor.self, from: data),
              cursor.v == 1, !cursor.changes.isEmpty else { return nil }
        return cursor
    }
}
