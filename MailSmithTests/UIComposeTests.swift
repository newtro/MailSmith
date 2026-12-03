import XCTest
@testable import MailSmith

final class UIComposeTests: XCTestCase {
    private let me = EmailAddress(name: "Me", email: "me@example.com")
    private let alias = EmailAddress(name: "Me", email: "alias@example.com")
    private let ann = EmailAddress(name: "Ann Lee", email: "ann@example.com")
    private let bob = EmailAddress(email: "bob@example.com")
    private let cat = EmailAddress(name: "Cat", email: "cat@example.com")

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
    private let posix = Locale(identifier: "en_US_POSIX")

    private func message(from: EmailAddress? = nil, to: [EmailAddress]? = nil, cc: [EmailAddress] = [],
                         replyTo: [EmailAddress] = [], subject: String = "Lunch?",
                         text: String? = "Shall we?\nThanks", html: String? = nil,
                         messageID: String? = "<m2@example.com>", references: String? = "<m1@example.com>",
                         attachments: [AttachmentInfo] = [], withBody: Bool = true,
                         bodyTo: [EmailAddress]? = nil) -> ThreadMessage {
        let ref = MessageRef(accountID: "acct", id: "msg-2")
        let summary = MessageSummary(
            ref: ref, threadID: "thread-1", folder: .inbox, from: from ?? ann, to: to ?? [me, bob],
            subject: subject, snippet: "Shall we?", date: Date(timeIntervalSince1970: 1_767_603_600),
            isRead: true, isStarred: false, hasAttachments: !attachments.isEmpty)
        let body = MessageBody(ref: ref, html: html, text: text, to: bodyTo, cc: cc, replyTo: replyTo,
                               messageIDHeader: messageID, references: references, attachments: attachments)
        return ThreadMessage(summary: summary, body: withBody ? body : nil)
    }

    private func draft(_ mode: ComposeMode, _ message: ThreadMessage, prepend: String? = nil) -> ComposeDraft {
        ReplyBuilder.draft(mode, message: message, ownAddresses: [me, alias], prependText: prepend,
                           calendar: utc, locale: posix)
    }

    // MARK: Subject

    func testReplySubjectIsPrefixedOnce() {
        XCTAssertEqual(ReplyBuilder.replySubject("Lunch?"), "Re: Lunch?")
        XCTAssertEqual(ReplyBuilder.replySubject("Re: Lunch?"), "Re: Lunch?")
        XCTAssertEqual(ReplyBuilder.replySubject("RE: Lunch?"), "RE: Lunch?")
        XCTAssertEqual(ReplyBuilder.replySubject("  re : Lunch?"), "re : Lunch?")
        XCTAssertEqual(ReplyBuilder.replySubject("Fwd: Lunch?"), "Re: Fwd: Lunch?")
        XCTAssertEqual(ReplyBuilder.replySubject("Regarding lunch"), "Re: Regarding lunch")
        XCTAssertEqual(ReplyBuilder.replySubject(""), "Re:")
    }

    func testForwardSubjectIsPrefixedOnce() {
        XCTAssertEqual(ReplyBuilder.forwardSubject("Lunch?"), "Fwd: Lunch?")
        XCTAssertEqual(ReplyBuilder.forwardSubject("Fwd: Lunch?"), "Fwd: Lunch?")
        XCTAssertEqual(ReplyBuilder.forwardSubject("FW: Lunch?"), "FW: Lunch?")
        XCTAssertEqual(ReplyBuilder.forwardSubject("Re: Lunch?"), "Fwd: Re: Lunch?")
        XCTAssertEqual(ReplyBuilder.forwardSubject("Fwiw"), "Fwd: Fwiw")
    }

    // MARK: Recipients

    func testReplyGoesToSenderOnly() {
        let d = draft(.reply, message(cc: [cat]))
        XCTAssertEqual(d.to, [ann])
        XCTAssertTrue(d.cc.isEmpty)
        XCTAssertEqual(d.accountID, "acct")
    }

    func testReplyHonoursReplyTo() {
        let list = EmailAddress(name: "List", email: "list@example.com")
        XCTAssertEqual(draft(.reply, message(replyTo: [list])).to, [list])
    }

    func testReplyAllIncludesEveryoneButMe() {
        let d = draft(.replyAll, message(to: [me, bob, EmailAddress(email: "ALIAS@example.com")], cc: [cat, me, bob]))
        XCTAssertEqual(d.to, [ann, bob])
        XCTAssertEqual(d.cc, [cat])
    }

    func testReplyAllDeduplicatesCaseInsensitively() {
        let d = draft(.replyAll, message(to: [EmailAddress(email: "Ann@Example.com"), bob], cc: [bob, cat]))
        XCTAssertEqual(d.to.map(\.email), ["ann@example.com", "bob@example.com"])
        XCTAssertEqual(d.cc, [cat])
    }

    func testReplyToMyOwnMessageGoesToItsRecipients() {
        let sent = message(from: me, to: [ann, bob], cc: [cat])
        XCTAssertEqual(draft(.reply, sent).to, [ann, bob])
        let all = draft(.replyAll, sent)
        XCTAssertEqual(all.to, [ann, bob])
        XCTAssertEqual(all.cc, [cat])
    }

    func testReplyAllToANoteToSelfStillHasARecipient() {
        let d = draft(.replyAll, message(from: me, to: [me]))
        XCTAssertEqual(d.to, [me])
    }

    func testFromPrefersTheAddressTheOriginalWasSentTo() {
        XCTAssertEqual(draft(.reply, message(to: [bob], cc: [EmailAddress(email: "Alias@example.com")])).from, alias)
        XCTAssertNil(draft(.reply, message(to: [bob])).from)
    }

    /// Remail's summary lists only the recipients on our side; the body has
    /// the whole To header, and Reply All must not drop the others.
    func testReplyAllUsesTheFullToHeaderFromTheBody() {
        let d = draft(.replyAll, message(to: [me], cc: [cat], bodyTo: [me, bob, EmailAddress(name: "Dee", email: "dee@example.com")]))
        XCTAssertEqual(d.to.map(\.email), ["ann@example.com", "bob@example.com", "dee@example.com"])
        XCTAssertEqual(d.cc, [cat])

        // Nothing in the body's list (an older server): the summary still serves.
        XCTAssertEqual(draft(.replyAll, message(to: [me, bob], bodyTo: [])).to, [ann, bob])
        XCTAssertEqual(draft(.replyAll, message(to: [me, bob], bodyTo: nil)).to, [ann, bob])
    }

    func testReplyAllToMyOwnMessageUsesTheFullToHeader() {
        let sent = message(from: me, to: [ann], bodyTo: [ann, bob])
        XCTAssertEqual(draft(.replyAll, sent).to, [ann, bob])
        XCTAssertEqual(draft(.reply, sent).to, [ann, bob])
    }

    func testFromPrefersAnAddressNamedOnlyInTheFullToHeader() {
        XCTAssertEqual(draft(.reply, message(to: [bob], bodyTo: [bob, EmailAddress(email: "Alias@example.com")])).from, alias)
    }

    func testForwardHeaderListsTheFullToHeader() {
        let d = draft(.forward, message(to: [me], bodyTo: [me, bob, cat]))
        XCTAssertTrue(d.body.contains("To: Me <me@example.com>, bob@example.com, Cat <cat@example.com>"))
    }

    // MARK: Idempotency

    /// Every Send click in one compose window carries the same key, so a
    /// retry after a lost response cannot deliver twice.
    func testOutgoingDraftIDIsStableAcrossAttemptsOfOneWindow() {
        let d = draft(.reply, message())
        func attempt(_ body: String) -> OutgoingMessage {
            d.outgoing(accountID: "acct", from: me, to: d.to, cc: [], bcc: [], subject: d.subject,
                       body: body, attachments: [])
        }
        let first = attempt("one"), second = attempt("one, edited after the error")
        XCTAssertEqual(first.draftID, second.draftID)
        XCTAssertEqual(first.draftID, d.id.uuidString.lowercased())
        XCTAssertNotNil(UUID(uuidString: first.draftID))

        let other = draft(.reply, message())
        XCTAssertNotEqual(other.outgoing(accountID: "acct", from: me, to: [], cc: [], bcc: [], subject: "",
                                         body: "", attachments: []).draftID, first.draftID)
    }

    func testForwardHasNoRecipients() {
        let d = draft(.forward, message(cc: [cat]))
        XCTAssertTrue(d.to.isEmpty)
        XCTAssertTrue(d.cc.isEmpty)
    }

    // MARK: Headers

    func testReplyCarriesThreadingHeaders() {
        let d = draft(.reply, message())
        XCTAssertEqual(d.inReplyToHeader, "<m2@example.com>")
        XCTAssertEqual(d.referencesHeader, "<m1@example.com> <m2@example.com>")
        XCTAssertEqual(d.threadID, "thread-1")
        XCTAssertEqual(d.inReplyTo, MessageRef(accountID: "acct", id: "msg-2"))
    }

    func testReferencesWithoutAChainIsJustTheMessageID() {
        XCTAssertEqual(draft(.reply, message(references: nil)).referencesHeader, "<m2@example.com>")
        XCTAssertEqual(draft(.reply, message(references: "<m1@example.com>\r\n <m2@example.com>")).referencesHeader,
                       "<m1@example.com> <m2@example.com>")
    }

    func testReplyWithoutALoadedBodyHasNoHeadersButStillThreads() {
        let d = draft(.reply, message(withBody: false))
        XCTAssertNil(d.inReplyToHeader)
        XCTAssertNil(d.referencesHeader)
        XCTAssertEqual(d.threadID, "thread-1")
        XCTAssertTrue(d.body.contains("> Shall we?"))
    }

    func testForwardStartsANewConversation() {
        let d = draft(.forward, message())
        XCTAssertNil(d.inReplyToHeader)
        XCTAssertNil(d.referencesHeader)
        XCTAssertNil(d.threadID)
        XCTAssertEqual(d.inReplyTo, MessageRef(accountID: "acct", id: "msg-2"))
    }

    func testOutgoingMessageCarriesTheDraftHeaders() {
        let d = draft(.reply, message())
        let out = d.outgoing(accountID: "acct", from: me, to: d.to, cc: [], bcc: [cat], subject: d.subject,
                             body: "Yes", attachments: [])
        XCTAssertEqual(out.accountID, "acct")
        XCTAssertEqual(out.from, me)
        XCTAssertEqual(out.to, [ann])
        XCTAssertEqual(out.bcc, [cat])
        XCTAssertEqual(out.subject, "Re: Lunch?")
        XCTAssertEqual(out.threadID, "thread-1")
        XCTAssertEqual(out.inReplyTo, MessageRef(accountID: "acct", id: "msg-2"))
        XCTAssertEqual(out.inReplyToHeader, "<m2@example.com>")
        XCTAssertEqual(out.referencesHeader, "<m1@example.com> <m2@example.com>")
        XCTAssertNil(out.html)
    }

    func testSendingFromAnotherAccountDropsProviderThreadingOnly() {
        let d = draft(.reply, message())
        let out = d.outgoing(accountID: "other", from: me, to: d.to, cc: [], bcc: [], subject: d.subject,
                             body: "Yes", attachments: [])
        XCTAssertNil(out.threadID)
        XCTAssertNil(out.inReplyTo)
        XCTAssertEqual(out.inReplyToHeader, "<m2@example.com>")
    }

    // MARK: Body

    func testReplyQuotesTheOriginalUnderAnAttribution() {
        let d = draft(.reply, message(text: "Shall we?\n\n> earlier\nThanks"))
        let lines = d.body.components(separatedBy: "\n")
        XCTAssertEqual(lines[0], "")
        XCTAssertEqual(lines[1], "")
        XCTAssertTrue(lines[2].hasPrefix("On "), lines[2])
        XCTAssertTrue(lines[2].hasSuffix(", Ann Lee <ann@example.com> wrote:"), lines[2])
        XCTAssertTrue(lines[2].contains("2026"), lines[2])
        XCTAssertEqual(Array(lines[3...6]), ["> Shall we?", ">", ">> earlier", "> Thanks"])
    }

    func testReplyQuotesHTMLOnlyMailAsText() {
        let d = draft(.reply, message(text: nil, html: "<p>Hello <b>there</b></p><script>x()</script>"))
        XCTAssertTrue(d.body.contains("> Hello there"))
        XCTAssertFalse(d.body.contains("<b>"))
        XCTAssertFalse(d.body.contains("x()"))
    }

    func testAIDraftSitsAboveTheQuoteAndMarksTheDraftUnsaved() {
        let d = draft(.reply, message(), prepend: "Sure, noon works.\n")
        XCTAssertTrue(d.body.hasPrefix("Sure, noon works.\n\nOn "))
        XCTAssertTrue(d.hasUnsavedContent)
        XCTAssertFalse(draft(.reply, message()).hasUnsavedContent)
    }

    func testForwardBodyCarriesTheOriginalHeaders() {
        let d = draft(.forward, message(cc: [cat]))
        XCTAssertEqual(d.subject, "Fwd: Lunch?")
        XCTAssertTrue(d.body.contains("---------- Forwarded message ---------"))
        XCTAssertTrue(d.body.contains("From: Ann Lee <ann@example.com>"))
        XCTAssertTrue(d.body.contains("Subject: Lunch?"))
        XCTAssertTrue(d.body.contains("To: Me <me@example.com>, bob@example.com"))
        XCTAssertTrue(d.body.contains("Cc: Cat <cat@example.com>"))
        XCTAssertTrue(d.body.contains("\n\nShall we?\nThanks"))
        XCTAssertFalse(d.body.contains("> Shall we?"))
    }

    func testForwardCarriesFileAttachmentsButNotInlineImages() {
        let file = AttachmentInfo(id: "1", filename: "a.pdf", mimeType: "application/pdf", size: 1, contentID: nil)
        let inline = AttachmentInfo(id: "2", filename: "logo.png", mimeType: "image/png", size: 1, contentID: "logo")
        XCTAssertEqual(draft(.forward, message(attachments: [file, inline])).forwardedAttachments, [file])
        XCTAssertTrue(draft(.reply, message(attachments: [file])).forwardedAttachments.isEmpty)
    }

    // MARK: Recipient parsing

    func testParsingSplitsOutsideQuotesAndBrackets() {
        let parsed = Recipients.parse("Ann Lee <ann@example.com>, \"Lee, Bob\" <bob@example.com>; cat@example.com\ndan@example.com")
        XCTAssertEqual(parsed.valid.map(\.email), ["ann@example.com", "bob@example.com", "cat@example.com", "dan@example.com"])
        XCTAssertEqual(parsed.valid[1].name, "Lee, Bob")
        XCTAssertTrue(parsed.invalid.isEmpty)
    }

    func testInvalidEntriesAreReportedNotDropped() {
        let parsed = Recipients.parse("ann@example.com, not an address, bob@, Cat <cat@nodot>, ,")
        XCTAssertEqual(parsed.valid.map(\.email), ["ann@example.com"])
        XCTAssertEqual(parsed.invalid, ["not an address", "bob@", "Cat <cat@nodot>"])
    }

    func testEmailValidation() {
        for good in ["a@b.co", "first.last+tag@sub.example.com", "x_y-z@example.io", "user@münchen.de"] {
            XCTAssertTrue(Recipients.isValidEmail(good), good)
        }
        for bad in ["", "a", "a@b", "a@@b.com", "a b@c.com", "a@b..com", "a@-b.com", "a@b.com.", "<a@b.com>",
                    "a@b.com\r\nBcc: x@y.com", "a@b,com", "@b.com", "a@.com"] {
            XCTAssertFalse(Recipients.isValidEmail(bad), bad)
        }
    }

    func testCommittingTypedTextKeepsTheUnfinishedEntry() {
        var tokens: [RecipientToken] = []
        var text = "ann@example.com, bob@exa"
        RecipientField.commit(text: &text, into: &tokens, keepTrailing: true)
        XCTAssertEqual(tokens.compactMap(\.address?.email), ["ann@example.com"])
        XCTAssertEqual(text, "bob@exa")
        text = "bob@example.com"
        RecipientField.commit(text: &text, into: &tokens, keepTrailing: false)
        XCTAssertEqual(tokens.compactMap(\.address?.email), ["ann@example.com", "bob@example.com"])
        XCTAssertEqual(text, "")
    }

    func testCommittingDoesNotSplitInsideAQuotedName() {
        var tokens: [RecipientToken] = []
        var text = "\"Lee, Bob\" <bob@example.com"
        RecipientField.commit(text: &text, into: &tokens, keepTrailing: true)
        XCTAssertTrue(tokens.isEmpty)
        XCTAssertEqual(text, "\"Lee, Bob\" <bob@example.com")
    }

    func testCommittingSkipsDuplicatesAndKeepsInvalidEntriesVisible() {
        var tokens: [RecipientToken] = []
        var text = "ann@example.com; ANN@example.com; nope"
        RecipientField.commit(text: &text, into: &tokens, keepTrailing: false)
        XCTAssertEqual(tokens.count, 2)
        XCTAssertTrue(tokens[0].isValid)
        XCTAssertFalse(tokens[1].isValid)
        XCTAssertEqual(tokens[1].raw, "nope")
    }

    // MARK: mailto

    func testMailtoParsing() {
        let fields = Mailto.parse(URL(string: "mailto:ann@example.com,bob@example.com?subject=Hi%20there&cc=cat@example.com&body=Line%201%0ALine%202&bcc=spy@example.com")!)
        XCTAssertEqual(fields?.to.map(\.email), ["ann@example.com", "bob@example.com"])
        XCTAssertEqual(fields?.cc.map(\.email), ["cat@example.com"])
        XCTAssertEqual(fields?.subject, "Hi there")
        XCTAssertEqual(fields?.body, "Line 1\nLine 2")
        XCTAssertNil(Mailto.parse(URL(string: "https://example.com")!))
    }

    func testMailtoSubjectCannotCarryALineBreak() {
        let fields = Mailto.parse(URL(string: "mailto:a@example.com?subject=Hi%0D%0ABcc:%20x@example.com")!)
        XCTAssertFalse(fields?.subject.contains("\n") ?? true)
        XCTAssertFalse(fields?.subject.contains("\r") ?? true)
    }

    // MARK: Server URL

    func testRemailServerURLParsing() {
        XCTAssertEqual(AddAccountSheet.serverURL(from: " mail.remail.foo/ ")?.absoluteString, "https://mail.remail.foo")
        XCTAssertEqual(AddAccountSheet.serverURL(from: "http://localhost:8080")?.absoluteString, "http://localhost:8080")
        XCTAssertNil(AddAccountSheet.serverURL(from: "ftp://example.com"))
        XCTAssertNil(AddAccountSheet.serverURL(from: "not a url"))
        XCTAssertNil(AddAccountSheet.serverURL(from: ""))
    }
}

extension UIComposeTests {
    func testSubjectAndRecipientsCannotSmuggleHeaders() {
        let d = ComposeDraft()
        let out = d.outgoing(accountID: "a", from: EmailAddress(email: "me@example.com"), to: [], cc: [], bcc: [],
                             subject: "Hi\r\nBcc: spy@example.com", body: "", attachments: [])
        XCTAssertEqual(out.subject, "Hi Bcc: spy@example.com")
        let parsed = Recipients.parse("ann@example.com\r\nbob@example.com")
        XCTAssertEqual(parsed.valid.map(\.email), ["ann@example.com", "bob@example.com"])
    }
}
