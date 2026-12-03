import Foundation

enum ComposeMode: Hashable {
    case new, reply, replyAll, forward
}

/// Everything a compose window starts from. Built by `ReplyBuilder` for
/// replies and forwards, or empty for a new message.
struct ComposeDraft: Identifiable {
    var id = UUID()
    var mode: ComposeMode = .new
    /// The account to send from; `nil` lets the window pick the default.
    var accountID: String?
    /// The preferred From address within that account (the one the original
    /// was sent to), when known.
    var from: EmailAddress?
    var to: [EmailAddress] = []
    var cc: [EmailAddress] = []
    var bcc: [EmailAddress] = []
    var subject = ""
    var body = ""
    /// The message being replied to or forwarded.
    var inReplyTo: MessageRef?
    var threadID: String?
    var inReplyToHeader: String?
    var referencesHeader: String?
    /// A forward carries the original's attachments; the window fetches them.
    var forwardedAttachments: [AttachmentInfo] = []
    /// The draft already holds text worth keeping (an AI reply), so closing
    /// the window asks first even if nothing was typed.
    var hasUnsavedContent = false

    /// The message to hand to `AppModel.send`, from the fields as the user left them.
    func outgoing(accountID: String, from: EmailAddress, to: [EmailAddress], cc: [EmailAddress],
                  bcc: [EmailAddress], subject: String, body: String,
                  attachments: [OutgoingAttachment]) -> OutgoingMessage {
        // Threading only makes sense inside the account the original lives in.
        let sameAccount = inReplyTo == nil || inReplyTo?.accountID == accountID
        return OutgoingMessage(
            // The window's own id: a second click on Send after a failure
            // (or a lost response) repeats the key instead of minting one.
            draftID: id.uuidString.lowercased(),
            accountID: accountID, from: from, to: to, cc: cc, bcc: bcc,
            subject: Self.singleLine(subject), text: body, html: nil,
            inReplyTo: sameAccount ? inReplyTo : nil,
            threadID: sameAccount ? threadID : nil,
            inReplyToHeader: inReplyToHeader,
            referencesHeader: referencesHeader,
            attachments: attachments)
    }
}

extension ComposeDraft {
    /// A header value on one line: a line break in a subject would start a new header.
    static func singleLine(_ value: String) -> String {
        value.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}

/// Reply / reply-all / forward prefill. Pure, so every rule here is tested.
enum ReplyBuilder {
    // MARK: Subject

    /// `Re: ` once, however many the subject already carries.
    static func replySubject(_ subject: String) -> String {
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^re\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return trimmed
        }
        return trimmed.isEmpty ? "Re:" : "Re: " + trimmed
    }

    /// `Fwd: ` once; `Fw:` and `FW:` count as already forwarded.
    static func forwardSubject(_ subject: String) -> String {
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^fwd?\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return trimmed
        }
        return trimmed.isEmpty ? "Fwd:" : "Fwd: " + trimmed
    }

    // MARK: Body

    /// The original as plain text: its text part, else its HTML reduced to
    /// text, else the snippet.
    static func plainText(of message: ThreadMessage) -> String {
        if let text = message.body?.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text.replacingOccurrences(of: "\r\n", with: "\n")
        }
        if let html = message.body?.html, !html.isEmpty {
            return HTMLText.plain(from: html)
        }
        return message.summary.snippet
    }

    /// Prefixes every line with `>`; a line that is already quoted gets no
    /// space, so depth reads `>>` rather than `> >`.
    static func quote(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n")
            .map { line in
                if line.isEmpty { return ">" }
                return line.hasPrefix(">") ? ">" + line : "> " + line
            }
            .joined(separator: "\n")
    }

    static func attribution(for summary: MessageSummary, calendar: Calendar = .current,
                            locale: Locale = .current) -> String {
        "On \(RelativeDate.full(summary.date, calendar: calendar, locale: locale)), \(summary.from.formatted) wrote:"
    }

    static func forwardHeader(for message: ThreadMessage, calendar: Calendar = .current,
                              locale: Locale = .current) -> String {
        var lines = ["---------- Forwarded message ---------",
                     "From: \(message.summary.from.formatted)",
                     "Date: \(RelativeDate.full(message.summary.date, calendar: calendar, locale: locale))",
                     "Subject: \(message.summary.subject)"]
        let to = originalTo(of: message)
        if !to.isEmpty {
            lines.append("To: " + to.map(\.formatted).joined(separator: ", "))
        }
        if let cc = message.body?.cc, !cc.isEmpty {
            lines.append("Cc: " + cc.map(\.formatted).joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Headers

    /// The original's To recipients: the full header when the body carries
    /// it, else the summary's list (which may hold only our own side).
    static func originalTo(of message: ThreadMessage) -> [EmailAddress] {
        if let to = message.body?.to, !to.isEmpty { return to }
        return message.summary.to
    }

    /// The References header of a reply: the original's chain plus its own id.
    static func references(for body: MessageBody?) -> String? {
        guard let body else { return nil }
        // Split on scalars, not Characters: a folded header's "\r\n" is one Character.
        var ids = (body.references ?? "")
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
            .filter { !$0.isEmpty }
        if let own = body.messageIDHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !own.isEmpty,
           !ids.contains(own) {
            ids.append(own)
        }
        return ids.isEmpty ? nil : ids.joined(separator: " ")
    }

    // MARK: Draft

    /// - Parameters:
    ///   - ownAddresses: every address the account can send as (plus its login address).
    ///   - prependText: text to put above the quote (an AI draft).
    static func draft(_ mode: ComposeMode, message: ThreadMessage, ownAddresses: [EmailAddress],
                      prependText: String? = nil, calendar: Calendar = .current,
                      locale: Locale = .current) -> ComposeDraft {
        let summary = message.summary
        let own = Set(ownAddresses.map { $0.email.lowercased() })
        let originalCc = message.body?.cc ?? []
        let originalTo = originalTo(of: message)
        var draft = ComposeDraft(mode: mode, accountID: summary.ref.accountID)
        draft.inReplyTo = summary.ref

        // Answer from the address the original was sent to, when it is one of ours.
        draft.from = (originalTo + originalCc).lazy
            .compactMap { recipient in ownAddresses.first { $0.email.lowercased() == recipient.email.lowercased() } }
            .first

        let lead = prependText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        draft.hasUnsavedContent = !lead.isEmpty

        switch mode {
        case .new:
            draft.inReplyTo = nil
            draft.body = lead

        case .forward:
            draft.subject = forwardSubject(summary.subject)
            draft.body = lead + "\n\n" + forwardHeader(for: message, calendar: calendar, locale: locale)
                + "\n\n" + plainText(of: message).trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
            draft.forwardedAttachments = (message.body?.attachments ?? []).filter { $0.contentID == nil }

        case .reply, .replyAll:
            draft.subject = replySubject(summary.subject)
            draft.threadID = summary.threadID
            draft.inReplyToHeader = message.body?.messageIDHeader?.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.referencesHeader = references(for: message.body)

            let fromSelf = own.contains(summary.from.email.lowercased())
            let replyTo = message.body?.replyTo ?? []
            // Replying to something you sent continues the conversation with
            // the people you sent it to, not with yourself.
            let primary: [EmailAddress]
            if !replyTo.isEmpty { primary = replyTo }
            else if fromSelf, !originalTo.isEmpty { primary = originalTo }
            else { primary = [summary.from] }

            if mode == .reply {
                draft.to = Recipients.unique(primary)
            } else {
                var to = Recipients.unique(primary + (fromSelf ? [] : originalTo), excluding: own)
                if to.isEmpty { to = Recipients.unique(primary) }
                draft.to = to
                draft.cc = Recipients.unique(originalCc, excluding: own.union(to.map { $0.email.lowercased() }))
            }
            draft.body = lead + "\n\n" + attribution(for: summary, calendar: calendar, locale: locale)
                + "\n" + quote(plainText(of: message)) + "\n"
        }
        return draft
    }
}
