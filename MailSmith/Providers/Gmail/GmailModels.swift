import Foundation

// Wire types for the Gmail REST API (only the fields MailSmith reads).

struct GmailProfile: Decodable {
    var emailAddress: String
    var historyId: String?
}

struct GmailMessageList: Decodable {
    struct Item: Decodable { var id: String }
    var messages: [Item]?
    var nextPageToken: String?
}

struct GmailHeader: Decodable {
    var name: String
    var value: String
}

struct GmailPartBody: Decodable {
    var attachmentId: String?
    var size: Int?
    var data: String?
}

struct GmailPart: Decodable {
    var partId: String?
    var mimeType: String?
    var filename: String?
    var headers: [GmailHeader]?
    var body: GmailPartBody?
    var parts: [GmailPart]?

    func header(_ name: String) -> String? {
        headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

struct GmailMessage: Decodable {
    var id: String
    var threadId: String?
    var labelIds: [String]?
    var snippet: String?
    var internalDate: String?
    var payload: GmailPart?
}

struct GmailHistoryList: Decodable {
    struct Ref: Decodable { var id: String }
    struct Change: Decodable { var message: Ref }
    struct Record: Decodable {
        var messagesAdded: [Change]?
        var messagesDeleted: [Change]?
        var labelsAdded: [Change]?
        var labelsRemoved: [Change]?
    }
    var history: [Record]?
    var nextPageToken: String?
    var historyId: String?
}

struct GmailAttachmentBody: Decodable {
    var data: String?
    var size: Int?
}

struct GmailSendAsList: Decodable {
    struct Alias: Decodable {
        var sendAsEmail: String
        var displayName: String?
        var isDefault: Bool?
        var isPrimary: Bool?
        var verificationStatus: String?
    }
    var sendAs: [Alias]?
}

struct GmailLabel: Decodable {
    struct Color: Decodable {
        var backgroundColor: String?
        var textColor: String?
    }
    var id: String
    var name: String?
    /// `system` or `user`.
    var type: String?
    var color: Color?
}

struct GmailLabelList: Decodable {
    var labels: [GmailLabel]?
}

struct GmailEmpty: Decodable {}

// MARK: - Mapping to app models

enum GmailMapping {
    /// A message is in exactly one folder; this is the precedence when several labels apply.
    static func folder(for labelIDs: [String]) -> FolderRole {
        let labels = Set(labelIDs)
        if labels.contains("TRASH") { return .trash }
        if labels.contains("SPAM") { return .junk }
        if labels.contains("DRAFT") { return .drafts }
        if labels.contains("INBOX") { return .inbox }
        if labels.contains("SENT") { return .sent }
        return .archive
    }

    /// Gmail's own labels: folders, flags and the inbox tabs. Everything else
    /// on a message is a label the user made.
    static let systemLabelIDs: Set<String> = [
        "INBOX", "SENT", "DRAFT", "TRASH", "SPAM", "UNREAD", "STARRED", "IMPORTANT", "CHAT",
        "SCHEDULED", "OUTBOX", "SNOOZED", "MUTED", "ALL", "BLOCKED", "PHISHING", "OPENED",
    ]

    static func isUserLabel(_ id: String) -> Bool {
        !systemLabelIDs.contains(id) && !id.hasPrefix("CATEGORY_") && !id.hasPrefix("^")
    }

    /// The user label ids among a message's `labelIds`, in the order given.
    static func userLabelIDs(_ labelIDs: [String]) -> [String] {
        labelIDs.filter(isUserLabel)
    }

    /// Nil for a system label. Nested names ("Parent/Child") are kept whole.
    static func label(from label: GmailLabel, account: Account) -> MailLabel? {
        guard label.type?.lowercased() == "user" || (label.type == nil && isUserLabel(label.id)) else { return nil }
        return MailLabel(accountID: account.id, labelID: label.id, name: label.name ?? label.id,
                         colorHex: hexColor(label.color?.backgroundColor))
    }

    /// `#rrggbb` (what Gmail sends) as `#RRGGBB`.
    static func hexColor(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6, value.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + value.uppercased()
    }

    static func summary(from message: GmailMessage, account: Account) -> MessageSummary {
        let labels = message.labelIds ?? []
        let payload = message.payload
        let fromRaw = payload?.header("From").map(GmailMIME.decodeHeader) ?? ""
        let from = EmailAddress.parse(fromRaw)
            ?? EmailAddress(name: fromRaw.isEmpty ? nil : fromRaw, email: fromRaw.isEmpty ? account.email : "")
        let to = EmailAddress.parseList(payload?.header("To").map(GmailMIME.decodeHeader) ?? "")
        let millis = message.internalDate.flatMap(Double.init)
        let date = millis.map { Date(timeIntervalSince1970: $0 / 1000) }
            ?? payload?.header("Date").flatMap(GmailMIME.parseDate) ?? Date(timeIntervalSince1970: 0)
        return MessageSummary(
            ref: MessageRef(accountID: account.id, id: message.id),
            threadID: message.threadId ?? message.id,
            folder: folder(for: labels),
            from: from,
            to: to,
            subject: GmailMIME.decodeHeader(payload?.header("Subject") ?? ""),
            snippet: HTMLText.decodeEntities(message.snippet ?? ""),
            date: date,
            isRead: !labels.contains("UNREAD"),
            isStarred: labels.contains("STARRED"),
            hasAttachments: hasAttachments(payload),
            labels: userLabelIDs(labels))
    }

    /// True when a part carries a filename. `format=metadata` normally omits the
    /// parts, so a top-level `multipart/mixed` (requested via the Content-Type
    /// header) is used as the fallback signal.
    static func hasAttachments(_ payload: GmailPart?) -> Bool {
        guard let payload else { return false }
        if let parts = payload.parts, !parts.isEmpty {
            return parts.contains(where: partHasFilename)
        }
        if let filename = payload.filename, !filename.isEmpty { return true }
        let type = (payload.header("Content-Type") ?? payload.mimeType ?? "").lowercased()
        return type.hasPrefix("multipart/mixed")
    }

    private static func partHasFilename(_ part: GmailPart) -> Bool {
        if let filename = part.filename, !filename.isEmpty { return true }
        return (part.parts ?? []).contains(where: partHasFilename)
    }
}

// MARK: - Sync cursor

/// The opaque cursor stored by the app.
/// - `h:<historyId>`: caught up; later syncs use `history.list` from there.
/// - `p:<historyId>:<loaded>:<pageToken>`: initial load still paging; the history id
///   was read before the first page so nothing that changes meanwhile is missed.
enum GmailCursor: Equatable {
    case history(String)
    case paging(historyID: String, loaded: Int, pageToken: String)

    var encoded: String {
        switch self {
        case .history(let id): return "h:\(id)"
        case .paging(let historyID, let loaded, let pageToken): return "p:\(historyID):\(loaded):\(pageToken)"
        }
    }

    init?(_ raw: String) {
        if raw.hasPrefix("h:") {
            let id = String(raw.dropFirst(2))
            guard !id.isEmpty else { return nil }
            self = .history(id)
        } else if raw.hasPrefix("p:") {
            let fields = raw.dropFirst(2).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, !fields[0].isEmpty, let loaded = Int(fields[1]), !fields[2].isEmpty else { return nil }
            self = .paging(historyID: String(fields[0]), loaded: loaded, pageToken: String(fields[2]))
        } else {
            return nil
        }
    }
}
