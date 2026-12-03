import Foundation
import XCTest
@testable import MailSmith

final class GmailMIMETests: XCTestCase {

    // MARK: Label mapping

    func testFolderPrecedence() {
        XCTAssertEqual(GmailMapping.folder(for: ["INBOX", "TRASH", "SPAM"]), .trash)
        XCTAssertEqual(GmailMapping.folder(for: ["SPAM", "INBOX", "DRAFT"]), .junk)
        XCTAssertEqual(GmailMapping.folder(for: ["DRAFT", "INBOX", "SENT"]), .drafts)
        XCTAssertEqual(GmailMapping.folder(for: ["SENT", "INBOX"]), .inbox)
        XCTAssertEqual(GmailMapping.folder(for: ["SENT", "IMPORTANT"]), .sent)
        XCTAssertEqual(GmailMapping.folder(for: ["CATEGORY_UPDATES", "Label_12", "UNREAD"]), .archive)
        XCTAssertEqual(GmailMapping.folder(for: []), .archive)
    }

    func testSummaryMapping() {
        let json = GmailFixtures.metadata(id: "m1", labels: ["INBOX", "UNREAD", "STARRED"],
                                          subject: "=?UTF-8?B?w5xiZXJyYXNjaHVuZw==?= =?UTF-8?Q?_f=C3=BCr_dich?=",
                                          from: "\"Doe, Ann\" <ann@example.com>",
                                          snippet: "Tom &amp; Jerry &#39;hi&#39; &lt;3", internalDate: "1700000000123",
                                          contentType: "multipart/mixed; boundary=x")
        let summary = GmailMapping.summary(from: GmailFixtures.decode(GmailMessage.self, json), account: GmailFixtures.account)
        XCTAssertEqual(summary.ref, MessageRef(accountID: "acct-1", id: "m1"))
        XCTAssertEqual(summary.threadID, "t-m1")
        XCTAssertEqual(summary.folder, .inbox)
        XCTAssertFalse(summary.isRead)
        XCTAssertTrue(summary.isStarred)
        XCTAssertEqual(summary.subject, "Überraschung für dich")
        XCTAssertEqual(summary.snippet, "Tom & Jerry 'hi' <3")
        XCTAssertEqual(summary.from, EmailAddress(name: "Doe, Ann", email: "ann@example.com"))
        XCTAssertEqual(summary.to.map(\.email), ["me@example.com", "bob@example.com"])
        XCTAssertEqual(summary.date.timeIntervalSince1970, 1_700_000_000.123, accuracy: 0.001)
        XCTAssertTrue(summary.hasAttachments)
        XCTAssertEqual(summary.labels, [])

        let plain = GmailMapping.summary(from: GmailFixtures.decode(GmailMessage.self, GmailFixtures.metadata(id: "m2", labels: ["SENT"])),
                                         account: GmailFixtures.account)
        XCTAssertTrue(plain.isRead)
        XCTAssertFalse(plain.isStarred)
        XCTAssertFalse(plain.hasAttachments)
        XCTAssertEqual(plain.folder, .sent)
    }

    func testHasAttachmentsFromParts() {
        let withFile: [String: Any] = ["mimeType": "multipart/alternative", "parts": [
            ["mimeType": "text/plain", "filename": ""],
            ["mimeType": "multipart/mixed", "parts": [["mimeType": "application/pdf", "filename": "a.pdf"]]],
        ]]
        XCTAssertTrue(GmailMapping.hasAttachments(GmailFixtures.decode(GmailPart.self, withFile)))
        let without: [String: Any] = ["mimeType": "multipart/mixed", "parts": [["mimeType": "text/plain", "filename": ""]]]
        XCTAssertFalse(GmailMapping.hasAttachments(GmailFixtures.decode(GmailPart.self, without)))
    }

    func testCursorRoundTrip() {
        XCTAssertEqual(GmailCursor("h:123"), .history("123"))
        XCTAssertEqual(GmailCursor.history("123").encoded, "h:123")
        let paging = GmailCursor.paging(historyID: "9", loaded: 100, pageToken: "tok:with:colons")
        XCTAssertEqual(GmailCursor(paging.encoded), paging)
        XCTAssertNil(GmailCursor("garbage"))
        XCTAssertNil(GmailCursor("h:"))
    }

    // MARK: Header decoding

    func testDecodeHeader() {
        XCTAssertEqual(GmailMIME.decodeHeader("plain subject"), "plain subject")
        XCTAssertEqual(GmailMIME.decodeHeader("=?ISO-8859-1?Q?Caf=E9_au_lait?="), "Café au lait")
        XCTAssertEqual(GmailMIME.decodeHeader("Re: =?utf-8?b?5pel5pys6Kqe?= ok"), "Re: 日本語 ok")
        // A character split across two adjacent words (é = C3 A9).
        XCTAssertEqual(GmailMIME.decodeHeader("=?UTF-8?Q?caf=C3?=\r\n =?UTF-8?Q?=A9?="), "café")
        XCTAssertEqual(GmailMIME.decodeHeader("=?UTF-8?B?QQ==?= and =?UTF-8?B?Qg==?="), "A and B")
        XCTAssertEqual(GmailMIME.decodeHeader("=?bogus"), "=?bogus")
    }

    // MARK: Part tree

    func testParseNestedMultipartWithAttachments() {
        let payload: [String: Any] = [
            "partId": "", "mimeType": "multipart/mixed", "filename": "",
            "headers": [["name": "Subject", "value": "x"]],
            "parts": [
                ["partId": "0", "mimeType": "multipart/related", "filename": "", "parts": [
                    ["partId": "0.0", "mimeType": "multipart/alternative", "filename": "", "parts": [
                        ["partId": "0.0.0", "mimeType": "text/plain", "filename": "",
                         "headers": [["name": "Content-Type", "value": "text/plain; charset=\"ISO-8859-1\""]],
                         "body": ["size": 9, "data": GmailFixtures.b64("Café plain", encoding: .isoLatin1)]],
                        ["partId": "0.0.1", "mimeType": "text/html", "filename": "",
                         "headers": [["name": "Content-Type", "value": "text/html; charset=UTF-8"]],
                         "body": ["size": 20, "data": GmailFixtures.b64("<p>Café <b>html</b> ✓</p>")]],
                    ]],
                    ["partId": "0.1", "mimeType": "image/png", "filename": "logo.png",
                     "headers": [["name": "Content-ID", "value": "<logo@cid>"], ["name": "Content-Disposition", "value": "inline; filename=logo.png"]],
                     "body": ["attachmentId": "ATT-LOGO", "size": 1234]],
                ]],
                ["partId": "1", "mimeType": "application/pdf", "filename": "=?UTF-8?B?UmVjaG51bmcg4oKsLnBkZg==?=",
                 "headers": [["name": "Content-Disposition", "value": "attachment"]],
                 "body": ["attachmentId": "ATT-PDF", "size": 99_000]],
                ["partId": "2", "mimeType": "text/plain", "filename": "notes.txt",
                 "headers": [["name": "Content-Disposition", "value": "attachment; filename=notes.txt"]],
                 "body": ["size": 5, "data": GmailFixtures.b64("notes")]],
                ["partId": "3", "mimeType": "text/plain", "filename": "",
                 "body": ["size": 6, "data": GmailFixtures.b64("footer")]],
            ],
        ]
        let parsed = GmailMIME.parseBody(GmailFixtures.decode(GmailPart.self, payload))
        XCTAssertEqual(parsed.html, "<p>Café <b>html</b> ✓</p>")
        XCTAssertEqual(parsed.text, "Café plain\nfooter")
        XCTAssertEqual(parsed.attachments, [
            AttachmentInfo(id: "ATT-LOGO", filename: "logo.png", mimeType: "image/png", size: 1234, contentID: "logo@cid"),
            AttachmentInfo(id: "ATT-PDF", filename: "Rechnung €.pdf", mimeType: "application/pdf", size: 99_000, contentID: nil),
            AttachmentInfo(id: "part:2", filename: "notes.txt", mimeType: "text/plain", size: 5, contentID: nil),
        ])
        let root = GmailFixtures.decode(GmailPart.self, payload)
        XCTAssertEqual(GmailMIME.part(withID: "2", in: root)?.filename, "notes.txt")
    }

    func testParseSinglePartAndUnnamedInlineImage() {
        let single: [String: Any] = ["mimeType": "text/plain", "filename": "", "body": ["size": 2, "data": GmailFixtures.b64("hi")]]
        let parsed = GmailMIME.parseBody(GmailFixtures.decode(GmailPart.self, single))
        XCTAssertEqual(parsed, GmailMIME.ParsedBody(html: nil, text: "hi", attachments: []))

        let related: [String: Any] = ["mimeType": "multipart/related", "parts": [
            ["mimeType": "text/html", "filename": "", "body": ["data": GmailFixtures.b64("<img src=cid:x>")]],
            ["partId": "1", "mimeType": "image/jpeg", "filename": "",
             "headers": [["name": "Content-Id", "value": "<x>"]], "body": ["attachmentId": "A1", "size": 10]],
        ]]
        let withImage = GmailMIME.parseBody(GmailFixtures.decode(GmailPart.self, related))
        XCTAssertEqual(withImage.html, "<img src=cid:x>")
        XCTAssertNil(withImage.text)
        XCTAssertEqual(withImage.attachments, [AttachmentInfo(id: "A1", filename: "attachment-1.jpg", mimeType: "image/jpeg", size: 10, contentID: "x")])
    }

    // MARK: Building

    private func parts(of raw: String) -> (headers: [String: String], body: String) {
        let split = raw.range(of: "\r\n\r\n")!
        let unfolded = String(raw[..<split.lowerBound]).replacingOccurrences(of: "\r\n ", with: " ")
        var headers: [String: String] = [:]
        for line in unfolded.components(separatedBy: "\r\n") {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 { headers[String(kv[0])] = kv[1].trimmingCharacters(in: .whitespaces) }
        }
        return (headers, String(raw[split.upperBound...]))
    }

    private func assertWellFormed(_ raw: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(raw.replacingOccurrences(of: "\r\n", with: "").contains("\n"), "bare LF", file: file, line: line)
        XCTAssertFalse(raw.replacingOccurrences(of: "\r\n", with: "").contains("\r"), "bare CR", file: file, line: line)
        for row in raw.components(separatedBy: "\r\n") {
            XCTAssertLessThanOrEqual(row.utf8.count, 78, "long line: \(row)", file: file, line: line)
            XCTAssertTrue(row.allSatisfy(\.isASCII), "non-ASCII line: \(row)", file: file, line: line)
        }
    }

    func testBuildPlainTextWithNonASCIIHeaders() {
        let message = OutgoingMessage(
            accountID: "acct-1",
            from: EmailAddress(name: "Jürgen Müller", email: "me@example.com"),
            to: [EmailAddress(name: "Doe, Ann", email: "ann@example.com"), EmailAddress(email: "bob@example.com")],
            cc: [EmailAddress(name: "Carl", email: "carl@example.com")],
            bcc: [EmailAddress(email: "hidden@example.com")],
            subject: "Überraschung: 日本語のとても長い件名がここに入りますので折り返しが必要です 🎉 and more",
            text: "Grüße,\nline two = done\n.leading dot\nFrom here\n" + String(repeating: "long ", count: 40) + "\ntrailing space \n")
        let raw = String(decoding: GmailMIME.build(message, date: Date(timeIntervalSince1970: 1_700_000_000)), as: UTF8.self)
        assertWellFormed(raw)
        let (headers, body) = parts(of: raw)
        XCTAssertEqual(GmailMIME.decodeHeader(headers["Subject"]!), message.subject)
        XCTAssertEqual(GmailMIME.decodeHeader(headers["From"]!), "Jürgen Müller <me@example.com>")
        XCTAssertEqual(headers["To"], "\"Doe, Ann\" <ann@example.com>, bob@example.com")
        XCTAssertEqual(headers["Cc"], "Carl <carl@example.com>")
        XCTAssertEqual(headers["Bcc"], "hidden@example.com")
        XCTAssertEqual(headers["MIME-Version"], "1.0")
        XCTAssertEqual(headers["Content-Type"], "text/plain; charset=utf-8")
        XCTAssertEqual(headers["Content-Transfer-Encoding"], "quoted-printable")
        XCTAssertEqual(GmailMIME.parseDate(headers["Date"]!), Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertNil(headers["In-Reply-To"])
        XCTAssertNil(headers["References"])
        XCTAssertEqual(decodeQuotedPrintable(body), message.text.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertTrue(body.contains("=2Eleading dot"))
        XCTAssertTrue(body.contains("=46rom here"))
        XCTAssertTrue(body.contains("trailing space=20\r\n"))
    }

    func testBuildReplyWithHTMLAndAttachments() throws {
        let pdf = Data((0..<300).map { UInt8($0 % 251) })
        let message = OutgoingMessage(
            accountID: "acct-1", from: EmailAddress(email: "me@example.com"), to: [EmailAddress(email: "ann@example.com")],
            subject: "Re: Plan", text: "plain body", html: "<p>html body é</p>",
            threadID: "thread-9", inReplyToHeader: "<orig@mail.example>",
            referencesHeader: "<root@mail.example> <orig@mail.example>",
            attachments: [OutgoingAttachment(filename: "report \"final\".pdf", mimeType: "application/pdf", data: pdf),
                          OutgoingAttachment(filename: "Übersicht.txt", mimeType: "not a mime type", data: Data("hi".utf8))])
        var counter = 0
        let raw = String(decoding: GmailMIME.build(message, boundary: { counter += 1; return "BOUNDARY\(counter)" }), as: UTF8.self)
        assertWellFormed(raw)
        let (headers, body) = parts(of: raw)
        XCTAssertEqual(headers["Subject"], "Re: Plan")
        XCTAssertEqual(headers["In-Reply-To"], "<orig@mail.example>")
        XCTAssertEqual(headers["References"], "<root@mail.example> <orig@mail.example>")
        XCTAssertEqual(headers["Content-Type"], "multipart/mixed; boundary=\"BOUNDARY2\"")

        let mixed = body.components(separatedBy: "--BOUNDARY2")
        XCTAssertEqual(mixed.count, 5) // preamble, alternative, 2 attachments, closing "--"
        XCTAssertEqual(mixed[4], "--\r\n")
        XCTAssertTrue(mixed[1].contains("Content-Type: multipart/alternative; boundary=\"BOUNDARY1\""))
        let alternative = mixed[1].components(separatedBy: "--BOUNDARY1")
        XCTAssertEqual(alternative.count, 4)
        XCTAssertTrue(alternative[1].contains("Content-Type: text/plain; charset=utf-8"))
        XCTAssertTrue(alternative[1].contains("\r\n\r\nplain body\r\n"))
        XCTAssertTrue(alternative[2].contains("Content-Type: text/html; charset=utf-8"))
        XCTAssertTrue(alternative[2].contains("<p>html body =C3=A9</p>"))

        XCTAssertTrue(mixed[2].contains("Content-Type: application/pdf; name=\"report \\\"final\\\".pdf\""))
        XCTAssertTrue(mixed[2].contains("Content-Disposition: attachment; filename=\"report \\\"final\\\".pdf\""))
        XCTAssertTrue(mixed[2].contains("Content-Transfer-Encoding: base64"))
        let encoded = try XCTUnwrap(mixed[2].components(separatedBy: "\r\n\r\n").last)
        XCTAssertEqual(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), pdf)

        XCTAssertTrue(mixed[3].contains("Content-Type: application/octet-stream;"))
        XCTAssertTrue(mixed[3].contains("filename*=UTF-8''%C3%9Cbersicht.txt"))
        XCTAssertTrue(mixed[3].contains("\r\n\r\naGk=\r\n"))
    }

    func testReferencesFallBackToInReplyToAndHeaderInjectionIsStripped() {
        let message = OutgoingMessage(accountID: "a", from: EmailAddress(name: "Evil\r\nBcc: x@evil.test", email: "me@example.com"),
                                      to: [EmailAddress(email: "ann@example.com")],
                                      subject: "Hi\r\nBcc: y@evil.test", text: "", inReplyToHeader: "<one@x>")
        let raw = String(decoding: GmailMIME.build(message), as: UTF8.self)
        let (headers, _) = parts(of: raw)
        XCTAssertEqual(headers["References"], "<one@x>")
        XCTAssertNil(headers["Bcc"])
        XCTAssertEqual(headers["Subject"], "Hi Bcc: y@evil.test")
    }

    func testEncodedWordsStayWithinLimitAndRoundTrip() {
        let text = String(repeating: "žluťoučký kůň 🎉 ", count: 12)
        let words = GmailMIME.encodedWords(text, firstLineRoom: 67)
        XCTAssertGreaterThan(words.count, 1)
        for word in words { XCTAssertLessThanOrEqual(word.count, 75) }
        XCTAssertEqual(GmailMIME.decodeHeader(words.joined(separator: "\r\n ")), text)
    }

    func testBase64URL() {
        let data = Data([0xfb, 0xff, 0xfe, 0x01])
        XCTAssertEqual(GmailMIME.base64URLEncode(data), "-__-AQ")
        XCTAssertEqual(GmailMIME.base64URLDecode("-__-AQ"), data)
        XCTAssertEqual(GmailMIME.base64URLDecode("-__-AQ=="), data)
    }

    private func decodeQuotedPrintable(_ text: String) -> String {
        var bytes: [UInt8] = []
        let input = Array(text.replacingOccurrences(of: "=\r\n", with: "").utf8)
        var i = 0
        while i < input.count {
            if input[i] == UInt8(ascii: "="), i + 2 < input.count,
               let value = UInt8(String(decoding: input[(i + 1)...(i + 2)], as: UTF8.self), radix: 16) {
                bytes.append(value); i += 3
            } else {
                bytes.append(input[i]); i += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
