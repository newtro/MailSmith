import Foundation

/// Which backend an account talks to. Adding a provider (e.g. Outlook/Graph)
/// means a new case here, a `MailProvider` implementation, and a sign-in flow.
enum ProviderKind: String, Codable, CaseIterable, Sendable {
    case gmail
    case remail

    var displayName: String {
        switch self {
        case .gmail: return "Gmail"
        case .remail: return "Remail"
        }
    }
}

struct Account: Identifiable, Codable, Hashable, Sendable {
    /// Local UUID string. Also the Keychain key prefix for this account's credentials.
    var id: String
    var kind: ProviderKind
    var email: String
    var displayName: String
    /// Remail only: the mail server base URL (default https://mail.remail.foo).
    var serverURL: URL?
    /// Hex colour used for the account dot in the unified list.
    var colorHex: String

    init(id: String = UUID().uuidString, kind: ProviderKind, email: String,
         displayName: String = "", serverURL: URL? = nil, colorHex: String = "#3B82F6") {
        self.id = id
        self.kind = kind
        self.email = email
        self.displayName = displayName
        self.serverURL = serverURL
        self.colorHex = colorHex
    }
}

/// The folders every provider maps onto. A message is in exactly one.
enum FolderRole: String, Codable, CaseIterable, Sendable, Identifiable {
    case inbox, sent, drafts, archive, junk, trash

    var id: String { rawValue }

    var title: String {
        switch self {
        case .inbox: return "Inbox"
        case .sent: return "Sent"
        case .drafts: return "Drafts"
        case .archive: return "Archive"
        case .junk: return "Junk"
        case .trash: return "Trash"
        }
    }

    var systemImage: String {
        switch self {
        case .inbox: return "tray"
        case .sent: return "paperplane"
        case .drafts: return "doc"
        case .archive: return "archivebox"
        case .junk: return "xmark.bin"
        case .trash: return "trash"
        }
    }
}

struct EmailAddress: Codable, Hashable, Sendable {
    var name: String?
    var email: String

    init(name: String? = nil, email: String) {
        self.name = name?.isEmpty == true ? nil : name
        self.email = email
    }

    /// `Name <email>` or just the address. The name is sender-controlled:
    /// never show it without the address somewhere nearby.
    var formatted: String {
        if let name, !name.isEmpty { return "\(name) <\(email)>" }
        return email
    }

    var shortName: String {
        if let name, !name.isEmpty { return name }
        return email
    }

    /// Parses `Name <a@b.c>`, `"Name" <a@b.c>` or a bare address.
    static func parse(_ raw: String) -> EmailAddress? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let lt = s.lastIndex(of: "<"), let gt = s.lastIndex(of: ">"), lt < gt {
            let email = s[s.index(after: lt)..<gt].trimmingCharacters(in: .whitespaces)
            var name = s[..<lt].trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 {
                name = String(name.dropFirst().dropLast())
            }
            guard email.contains("@") else { return nil }
            return EmailAddress(name: name, email: email)
        }
        guard s.contains("@") else { return nil }
        return EmailAddress(email: s)
    }

    /// Splits a header value on commas that are outside quotes and angle brackets.
    static func parseList(_ raw: String) -> [EmailAddress] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var depth = 0
        for ch in raw {
            switch ch {
            case "\"": inQuotes.toggle(); current.append(ch)
            case "<" where !inQuotes: depth += 1; current.append(ch)
            case ">" where !inQuotes: depth = max(0, depth - 1); current.append(ch)
            case "," where !inQuotes && depth == 0, ";" where !inQuotes && depth == 0:
                parts.append(current); current = ""
            default: current.append(ch)
            }
        }
        parts.append(current)
        return parts.compactMap(parse)
    }
}

/// A user label (Remail label, Gmail user label). Labels belong to one account;
/// a message can carry several, independently of its folder.
struct MailLabel: Codable, Hashable, Sendable, Identifiable {
    var accountID: String
    /// The provider's label id.
    var labelID: String
    var name: String
    /// `#RRGGBB` when the provider has a colour for it.
    var colorHex: String?

    var id: String { accountID + "|" + labelID }
}

/// Identifies one message across the whole app.
struct MessageRef: Codable, Hashable, Sendable {
    var accountID: String
    /// The provider's own message id.
    var id: String

    var key: String { "\(accountID)|\(id)" }
}

struct MessageSummary: Identifiable, Codable, Hashable, Sendable {
    var ref: MessageRef
    /// Provider thread id; messages sharing it (within one account) form a conversation.
    var threadID: String
    var folder: FolderRole
    var from: EmailAddress
    var to: [EmailAddress]
    var subject: String
    var snippet: String
    var date: Date
    var isRead: Bool
    var isStarred: Bool
    var hasAttachments: Bool
    /// Ids of the provider labels on this message (see `MailLabel`). System
    /// labels that map to a folder or flag (inbox, starred, unread…) are not listed.
    var labels: [String] = []

    var id: MessageRef { ref }
}

struct AttachmentInfo: Codable, Hashable, Sendable, Identifiable {
    /// Provider attachment id (opaque).
    var id: String
    var filename: String
    var mimeType: String
    var size: Int
    /// Content-ID for inline images, without angle brackets.
    var contentID: String?
}

struct MessageBody: Codable, Hashable, Sendable {
    var ref: MessageRef
    var html: String?
    var text: String?
    /// The full To header when the provider exposes it. Prefer this over
    /// `MessageSummary.to`, which may hold only the recipients on our side.
    var to: [EmailAddress]?
    var cc: [EmailAddress] = []
    var bcc: [EmailAddress] = []
    var replyTo: [EmailAddress] = []
    /// RFC 5322 Message-ID header (with angle brackets) when the provider exposes it.
    var messageIDHeader: String?
    /// References header value, for threading replies.
    var references: String?
    var attachments: [AttachmentInfo] = []
}

struct OutgoingAttachment: Hashable, Sendable {
    var filename: String
    var mimeType: String
    var data: Data
}

struct OutgoingMessage: Sendable {
    /// Stable for the life of one composed message (lowercase UUID). Providers
    /// use it as the idempotency key, so retrying a send cannot deliver twice.
    var draftID: String = UUID().uuidString.lowercased()
    var accountID: String
    var from: EmailAddress
    var to: [EmailAddress]
    var cc: [EmailAddress] = []
    var bcc: [EmailAddress] = []
    var subject: String
    var text: String
    var html: String?
    /// The message being replied to or forwarded, if any (same account).
    var inReplyTo: MessageRef?
    /// Thread to keep the reply in (Gmail needs it explicitly).
    var threadID: String?
    var inReplyToHeader: String?
    var referencesHeader: String?
    var attachments: [OutgoingAttachment] = []
}

enum MessageAction: Hashable, Sendable {
    case markRead(Bool)
    case star(Bool)
    /// Move to a folder. `.archive` from inbox is "archive"; `.trash` is a soft delete.
    case move(FolderRole)
    /// Permanent delete; only offered where the provider supports it.
    case deleteForever
    /// Attach / detach a label by provider label id. Does not change the folder.
    case addLabel(String)
    case removeLabel(String)
}

// MARK: - AI triage

enum TriageCategory: String, Codable, CaseIterable, Sendable, Identifiable {
    case needsReply, important, fyi, receipt, newsletter, promotion, noise

    var id: String { rawValue }

    var title: String {
        switch self {
        case .needsReply: return "Needs reply"
        case .important: return "Important"
        case .fyi: return "FYI"
        case .receipt: return "Receipt"
        case .newsletter: return "Newsletter"
        case .promotion: return "Promotion"
        case .noise: return "Noise"
        }
    }

    /// Lower sorts first in the priority view.
    var rank: Int {
        switch self {
        case .needsReply: return 0
        case .important: return 1
        case .fyi: return 2
        case .receipt: return 3
        case .newsletter: return 4
        case .promotion: return 5
        case .noise: return 6
        }
    }
}

struct Triage: Codable, Hashable, Sendable {
    var category: TriageCategory
    /// One sentence on what the message is and what, if anything, it asks of the reader.
    var summary: String
}
