import XCTest
@testable import MailSmith

// MARK: - Fake server

/// Records every request and answers from a closure. Never touches the network.
final class RemailFakeServer: RemailTransport, @unchecked Sendable {
    struct Call {
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var body: [String: Any]
    }

    typealias Handler = (Call) -> (Int, String)

    private let lock = NSLock()
    private var recorded: [Call] = []
    private var handler: Handler

    init(_ handler: @escaping Handler) { self.handler = handler }

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func calls(_ path: String) -> [Call] { calls.filter { $0.path == path } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let call = Call(method: request.httpMethod ?? "GET", path: components.path, query: query,
                        headers: request.allHTTPHeaderFields ?? [:], body: body)
        lock.lock()
        recorded.append(call)
        let handler = self.handler
        lock.unlock()
        let (status, json) = handler(call)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data(json.utf8), response)
    }
}

private let own = "11111111-1111-4111-8111-111111111111"
private let linked = "22222222-2222-4222-8222-222222222222"
private let msgA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
private let msgB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
private let msgC = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
private let thread1 = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
private let draft1 = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"

private func summaryJSON(id: String, mailbox: String = own, folder: String = "inbox", read: Bool = false,
                         starred: Bool = false, subject: String = "Hello", thread: String = thread1,
                         labels: String = "") -> String {
    """
    {"id":"\(id)","thread_id":"\(thread)","domain":"example.com","direction":"inbound",
     "from":"sender@external.test","from_name":"Sender","envelope_from":null,"to":["sam@example.com"],
     "subject":"\(subject)","snippet":"snip","attachment_count":0,"spam_score":null,
     "jev_spam_probability":null,"jev_priority_score":null,"jev_priority_level":null,"jev_classified_at":null,
     "is_junk":false,"received_at":"2026-09-21T08:11:58.442Z","folder":"\(folder)","read":\(read),
     "starred":\(starred),"labels":[\(labels)],"mailbox_id":"\(mailbox)","mailbox_email":"sam@example.com"}
    """
}

private let meJSON = """
{"user":{"id":"\(own)","email":"sam@example.com","name":"Scott","role":"admin"},"domains":[],
 "mailboxes":[{"id":"\(own)","email":"sam@example.com","name":"Scott","own":true,"enabled":true},
              {"id":"\(linked)","email":"scott@newtro.test","name":"Scott N","own":false,"enabled":true}]}
"""

private func changesJSON(next: String = "NEXT", truncated: Bool = false, messages: String = "",
                         stateChanges: String = "", removed: String = "") -> String {
    """
    {"now":"2026-09-21T09:00:00.481236Z","since":null,"next_since":"2026-09-21T08:59:12.740881Z",
     "next_cursor":"\(next)","truncated":\(truncated),"messages":[\(messages)],
     "state_changes":[\(stateChanges)],"removed":[\(removed)],
     "counts":{"folders":{"inbox":{"total":1,"unread":1}},"badge":1}}
    """
}

private func makeProvider(_ server: RemailFakeServer, token: String? = "tok") -> RemailProvider {
    let account = Account(id: "acct", kind: .remail, email: "sam@example.com", displayName: "Scott",
                          serverURL: URL(string: "https://mail.example.test"))
    return RemailProvider(account: account, transport: server, token: { token })
}

private func cursor(_ changes: String = "CUR", drafts: [String: String] = [:]) -> String {
    RemailCursor(changes: changes, mailboxes: [own, linked].sorted(), drafts: drafts).encoded
}

/// Answers the routes every sync touches; `extra` wins when it returns something.
private func standardServer(changes: String = changesJSON(), drafts: String = #"{"drafts":[]}"#,
                            extra: @escaping (RemailFakeServer.Call) -> (Int, String)? = { _ in nil }) -> RemailFakeServer {
    RemailFakeServer { call in
        if let answer = extra(call) { return answer }
        switch call.path {
        case "/api/mail/changes": return (200, changes)
        case "/api/auth/me": return (200, meJSON)
        case "/api/mail/drafts": return (200, drafts)
        case "/api/mail/messages": return (200, #"{"messages":[],"total":0,"next_cursor":null}"#)
        default: return (200, #"{"ok":true}"#)
        }
    }
}

// MARK: - Decoding

final class RemailDecodingTests: XCTestCase {
    func testSummaryDecodesWithNullableFields() throws {
        let json = """
        {"id":"\(msgA)","thread_id":"\(thread1)","domain":"example.com","direction":"inbound",
         "from":"sender@external.test","from_name":"Sender Name","envelope_from":null,
         "to":["sam@example.com","Bob <bob@x.test>"],"subject":"Quarterly invoice","snippet":"The budget.",
         "attachment_count":1,"spam_score":null,"jev_spam_probability":null,"jev_priority_score":null,
         "jev_priority_level":null,"jev_classified_at":null,"is_junk":true,
         "received_at":"2026-09-21T08:11:58.442Z","folder":"spam","read":false,"starred":true,
         "labels":[{"id":"l1","name":"Receipts","color":"#22c55e"}],
         "mailbox_id":"\(linked)","mailbox_email":"scott@newtro.test"}
        """
        let wire = try JSONDecoder().decode(RemailWireSummary.self, from: Data(json.utf8))
        let summary = wire.summary(accountID: "acct")
        XCTAssertEqual(summary.ref, MessageRef(accountID: "acct", id: "\(linked):\(msgA)"))
        XCTAssertEqual(summary.threadID, thread1)
        XCTAssertEqual(summary.folder, .junk)
        XCTAssertEqual(summary.from, EmailAddress(name: "Sender Name", email: "sender@external.test"))
        XCTAssertEqual(summary.to.map(\.email), ["sam@example.com", "bob@x.test"])
        XCTAssertEqual(summary.to[1].name, "Bob")
        XCTAssertEqual(summary.subject, "Quarterly invoice")
        XCTAssertFalse(summary.isRead)
        XCTAssertTrue(summary.isStarred)
        XCTAssertTrue(summary.hasAttachments)
        // Label ids, not names, carrying the mailbox the row (and so the label) belongs to.
        XCTAssertEqual(summary.labels, ["\(linked):l1"])
        XCTAssertEqual(summary.date.timeIntervalSince1970, 1_789_978_318.442, accuracy: 0.001)
    }

    func testSummaryToleratesMissingAndNullFields() throws {
        // labels null, no from_name, no mailbox, no thread, microsecond timestamp.
        let json = """
        {"id":"\(msgA)","from":"a@b.test","to":null,"subject":null,"labels":null,
         "received_at":"2026-09-21T08:11:58.442100Z","folder":"sent","read":true}
        """
        let summary = try JSONDecoder().decode(RemailWireSummary.self, from: Data(json.utf8)).summary(accountID: "acct")
        XCTAssertEqual(summary.ref.id, msgA)
        XCTAssertEqual(summary.threadID, msgA)
        XCTAssertEqual(summary.folder, .sent)
        XCTAssertEqual(summary.from, EmailAddress(email: "a@b.test"))
        XCTAssertEqual(summary.to, [])
        XCTAssertEqual(summary.subject, "")
        XCTAssertEqual(summary.labels, [])
        XCTAssertTrue(summary.isRead)
        XCTAssertEqual(summary.date.timeIntervalSince1970, 1_789_978_318.442, accuracy: 0.001)
    }

    func testOneBadRowDoesNotHideThePage() throws {
        let json = #"{"messages":[{"subject":"no id"},\#(summaryJSON(id: msgA))],"total":2,"next_cursor":null}"#
        let list = try JSONDecoder().decode(RemailWireList.self, from: Data(json.utf8))
        XCTAssertEqual(list.messages.map(\.id), [msgA])
        XCTAssertNil(list.nextCursor)
    }

    func testFolderMapping() {
        XCTAssertEqual(RemailFolder.role("inbox"), .inbox)
        XCTAssertEqual(RemailFolder.role("sent"), .sent)
        XCTAssertEqual(RemailFolder.role("archive"), .archive)
        XCTAssertEqual(RemailFolder.role("spam"), .junk)
        XCTAssertEqual(RemailFolder.role("trash"), .trash)
        XCTAssertEqual(RemailFolder.role("something-new"), .archive)
        XCTAssertEqual(RemailFolder.name(.junk), "spam")
        XCTAssertEqual(RemailFolder.name(.inbox), "inbox")
        XCTAssertEqual(RemailFolder.name(.archive), "archive")
        XCTAssertEqual(RemailFolder.name(.trash), "trash")
        XCTAssertEqual(RemailFolder.name(.sent), "sent")
        XCTAssertNil(RemailFolder.name(.drafts))
        // Every folder the server has is listed on a cold start.
        XCTAssertEqual(Set(RemailFolder.listed), ["inbox", "sent", "archive", "spam", "trash"])
    }

    func testCompositeIDRoundTrip() {
        let message = RemailMessageID.message(mailbox: own, id: msgA)
        XCTAssertEqual(message.encoded, "\(own):\(msgA)")
        XCTAssertEqual(RemailMessageID(message.encoded), message)
        XCTAssertEqual(RemailMessageID(message.encoded).mailbox, own)
        XCTAssertEqual(RemailMessageID(message.encoded).serverID, msgA)

        // The same message in two mailboxes is two different stored ids.
        XCTAssertNotEqual(RemailMessageID.message(mailbox: linked, id: msgA).encoded, message.encoded)

        let draft = RemailMessageID.draft(mailbox: linked, id: draft1)
        XCTAssertEqual(draft.encoded, "draft:\(linked):\(draft1)")
        XCTAssertEqual(RemailMessageID(draft.encoded), draft)

        // A bare id (no mailbox) still resolves.
        XCTAssertEqual(RemailMessageID(msgA), .message(mailbox: nil, id: msgA))
        XCTAssertEqual(RemailMessageID(msgA).encoded, msgA)
    }

    func testCursorRoundTrip() {
        let cursor = RemailCursor(changes: "abc", mailboxes: [own], drafts: ["draft:\(own):\(draft1)": "t"])
        XCTAssertEqual(RemailCursor.decode(cursor.encoded), cursor)
        XCTAssertNil(RemailCursor.decode("not a cursor"))
        XCTAssertNil(RemailCursor.decode(""))
    }
}

// MARK: - Sync

final class RemailSyncTests: XCTestCase {
    func testColdStartTakesWatermarkBeforeListingFolders() async throws {
        let draftsJSON = """
        {"drafts":[{"id":"\(draft1)","from_address":"sam@example.com","to_addresses":["a@b.test"],
          "cc_addresses":[],"bcc_addresses":[],"subject":"WIP","body_text":"half  written\\nnote",
          "body_html":null,"reply_to_message":null,"updated_at":"2026-09-21T08:00:00.000Z",
          "mailbox_id":"\(own)","mailbox_email":"sam@example.com"}]}
        """
        let server = standardServer(changes: changesJSON(next: "WATERMARK"), drafts: draftsJSON) { call in
            guard call.path == "/api/mail/messages" else { return nil }
            switch (call.query["folder"], call.query["cursor"]) {
            case ("inbox", nil):
                return (200, #"{"messages":[\#(summaryJSON(id: msgA))],"total":2,"next_cursor":"PAGE2"}"#)
            case ("inbox", "PAGE2"):
                return (200, #"{"messages":[\#(summaryJSON(id: msgB, mailbox: linked))],"total":2,"next_cursor":null}"#)
            case ("spam", nil):
                return (200, #"{"messages":[\#(summaryJSON(id: msgC, folder: "spam"))],"total":1,"next_cursor":null}"#)
            default:
                return nil
            }
        }
        let delta = try await makeProvider(server).sync(cursor: nil)

        // The watermark is the very first request, with no cursor, for every mailbox.
        let calls = server.calls
        XCTAssertEqual(calls.first?.path, "/api/mail/changes")
        XCTAssertNil(calls.first?.query["cursor"])
        XCTAssertNil(calls.first?.query["since"])
        XCTAssertEqual(calls.first?.query["mailbox"], "all")
        XCTAssertEqual(server.calls("/api/mail/changes").count, 1)
        let firstList = calls.firstIndex { $0.path == "/api/mail/messages" || $0.path == "/api/mail/drafts" }
        XCTAssertNotNil(firstList)
        XCTAssertGreaterThan(firstList ?? 0, 0)

        // Every server folder is listed, across all mailboxes, and pages are followed.
        let lists = server.calls("/api/mail/messages")
        XCTAssertEqual(Set(lists.compactMap { $0.query["folder"] }), ["inbox", "sent", "archive", "spam", "trash"])
        XCTAssertTrue(lists.allSatisfy { $0.query["mailbox"] == "all" && $0.query["limit"] == "200" })
        XCTAssertEqual(lists.filter { $0.query["folder"] == "inbox" }.count, 2)
        XCTAssertEqual(server.calls("/api/mail/drafts").first?.query["mailbox"], "all")
        XCTAssertTrue(calls.allSatisfy { $0.headers["Authorization"] == "Bearer tok" })

        XCTAssertEqual(Set(delta.upserts.map(\.ref.id)),
                       ["\(own):\(msgA)", "\(linked):\(msgB)", "\(own):\(msgC)", "draft:\(own):\(draft1)"])
        XCTAssertEqual(delta.upserts.first { $0.ref.id == "\(own):\(msgC)" }?.folder, .junk)
        let draft = try XCTUnwrap(delta.upserts.first { $0.folder == .drafts })
        XCTAssertEqual(draft.subject, "WIP")
        XCTAssertEqual(draft.snippet, "half written note")
        XCTAssertTrue(delta.removedIDs.isEmpty)
        XCTAssertFalse(delta.hasMore)

        let next = try XCTUnwrap(delta.nextCursor.flatMap(RemailCursor.decode))
        XCTAssertEqual(next.changes, "WATERMARK")
        XCTAssertEqual(next.mailboxes, [own, linked].sorted())
        XCTAssertEqual(next.drafts, ["draft:\(own):\(draft1)": "2026-09-21T08:00:00.000Z"])
    }

    func testColdStartStopsAtThePerFolderCap() async throws {
        // An endless inbox: every page has a next_cursor.
        let server = standardServer { call in
            guard call.path == "/api/mail/messages", call.query["folder"] == "inbox" else { return nil }
            let rows = (0..<200).map { i in
                summaryJSON(id: String(format: "%08x-0000-4000-8000-%012x", i, call.query["cursor"] == nil ? 0 : 1))
            }
            return (200, #"{"messages":[\#(rows.joined(separator: ","))],"total":9999,"next_cursor":"MORE"}"#)
        }
        let delta = try await makeProvider(server).sync(cursor: nil)
        XCTAssertEqual(server.calls("/api/mail/messages").filter { $0.query["folder"] == "inbox" }.count, 2)
        XCTAssertEqual(delta.upserts.count, RemailProvider.coldStartPerFolder)
    }

    func testIncrementalSyncMapsMessagesStateChangesRemovedAndTruncated() async throws {
        let changes = changesJSON(
            next: "NEXT2", truncated: true,
            messages: summaryJSON(id: msgA, subject: "New mail"),
            stateChanges: """
            {"id":"\(msgB)","folder":"archive","read":true,"starred":true,"synced_at":"2026-09-21T08:44:10.912447Z","mailbox_id":"\(linked)"},
            {"id":"\(msgC)","folder":"trash","read":true,"starred":false,"synced_at":"2026-09-21T08:44:11.000000Z","mailbox_id":"\(own)"}
            """,
            removed: #"{"id":"\#(msgA)","mailbox_id":"\#(linked)","removed_at":"2026-09-21T08:50:01.004211Z"}"#)
        let server = standardServer(changes: changes) { call in
            switch call.path {
            case "/api/mail/messages/\(msgB)":
                // The server's current row; the change's flags are what count.
                return (200, summaryJSON(id: msgB, mailbox: linked, folder: "inbox", read: false, subject: "Old mail"))
            case "/api/mail/messages/\(msgC)":
                return (404, #"{"error":"No such message."}"#)
            default:
                return nil
            }
        }
        let known = "draft:\(own):\(draft1)"
        let delta = try await makeProvider(server).sync(cursor: cursor("CUR", drafts: [known: "t0"]))

        let request = try XCTUnwrap(server.calls("/api/mail/changes").first)
        XCTAssertEqual(request.query, ["cursor": "CUR", "mailbox": "all", "limit": "200"])

        // state_changes carry no summary: the unknown one is fetched, pinned and unread-safe.
        let refetch = try XCTUnwrap(server.calls("/api/mail/messages/\(msgB)").first)
        XCTAssertEqual(refetch.method, "GET")
        XCTAssertEqual(refetch.query, ["mailbox": linked, "peek": "1"])

        XCTAssertEqual(delta.upserts.map(\.ref.id), ["\(own):\(msgA)", "\(linked):\(msgB)"])
        let changed = try XCTUnwrap(delta.upserts.last)
        XCTAssertEqual(changed.subject, "Old mail")
        XCTAssertEqual(changed.folder, .archive)
        XCTAssertTrue(changed.isRead)
        XCTAssertTrue(changed.isStarred)

        // removed rows, a state change whose message is gone, and a draft no longer listed.
        XCTAssertEqual(Set(delta.removedIDs), ["\(linked):\(msgA)", "\(own):\(msgC)", known])
        XCTAssertTrue(delta.hasMore)
        let next = try XCTUnwrap(delta.nextCursor.flatMap(RemailCursor.decode))
        XCTAssertEqual(next.changes, "NEXT2")
        XCTAssertEqual(next.drafts, [:])
    }

    func testStateChangeForAMessageAlreadySeenNeedsNoRefetch() async throws {
        // One provider, two polls: the first delivers the message, the second only its new flags.
        var phase = 0
        let lock = NSLock()
        let both = standardServer { call in
            guard call.path == "/api/mail/changes" else { return nil }
            lock.lock(); defer { lock.unlock() }
            phase += 1
            return phase == 1
                ? (200, changesJSON(messages: summaryJSON(id: msgA, subject: "Seen")))
                : (200, changesJSON(stateChanges:
                    #"{"id":"\#(msgA)","folder":"spam","read":true,"starred":false,"mailbox_id":"\#(own)"}"#))
        }
        let sharing = makeProvider(both)
        _ = try await sharing.sync(cursor: cursor())
        let delta = try await sharing.sync(cursor: cursor())
        XCTAssertTrue(both.calls("/api/mail/messages/\(msgA)").isEmpty)
        XCTAssertEqual(delta.upserts.map(\.ref.id), ["\(own):\(msgA)"])
        XCTAssertEqual(delta.upserts.first?.subject, "Seen")
        XCTAssertEqual(delta.upserts.first?.folder, .junk)
        XCTAssertEqual(delta.upserts.first?.isRead, true)
    }

    func testDraftsAreUpsertedOnlyWhenChanged() async throws {
        let draftsJSON = """
        {"drafts":[{"id":"\(draft1)","from_address":"","to_addresses":[],"subject":"WIP","body_text":"x",
          "updated_at":"t1","mailbox_id":"\(own)","mailbox_email":"sam@example.com"}]}
        """
        let id = "draft:\(own):\(draft1)"
        let unchanged = try await makeProvider(standardServer(drafts: draftsJSON)).sync(cursor: cursor(drafts: [id: "t1"]))
        XCTAssertTrue(unchanged.upserts.isEmpty)
        XCTAssertTrue(unchanged.removedIDs.isEmpty)

        let edited = try await makeProvider(standardServer(drafts: draftsJSON)).sync(cursor: cursor(drafts: [id: "t0"]))
        XCTAssertEqual(edited.upserts.map(\.ref.id), [id])
        XCTAssertEqual(edited.upserts.first?.from.email, "sam@example.com")
    }

    func testUnauthorizedBecomesAuthRequired() async {
        let server = RemailFakeServer { _ in (401, #"{"error":"Sign in again."}"#) }
        let provider = makeProvider(server)
        for run in [{ try await provider.sync(cursor: nil) }, { try await provider.sync(cursor: cursor()) }] {
            do {
                _ = try await run()
                XCTFail("expected authRequired")
            } catch {
                XCTAssertEqual(error as? MailError, .authRequired("sam@example.com"))
            }
        }
    }

    func testMissingTokenIsAuthRequiredWithoutARequest() async {
        let server = standardServer()
        do {
            _ = try await makeProvider(server, token: nil).sync(cursor: nil)
            XCTFail("expected authRequired")
        } catch {
            XCTAssertEqual(error as? MailError, .authRequired("sam@example.com"))
        }
        XCTAssertTrue(server.calls.isEmpty)
    }

    func testMalformedCursorBecomesCursorExpired() async {
        let server = standardServer { call in
            call.path == "/api/mail/changes" ? (400, #"{"error":"Malformed cursor."}"#) : nil
        }
        do {
            _ = try await makeProvider(server).sync(cursor: cursor("STALE"))
            XCTFail("expected cursorExpired")
        } catch {
            XCTAssertEqual(error as? MailError, .cursorExpired)
        }
        XCTAssertEqual(server.calls("/api/mail/changes").first?.query["cursor"], "STALE")
    }

    func testUnreadableStoredCursorBecomesCursorExpired() async {
        let server = standardServer()
        do {
            _ = try await makeProvider(server).sync(cursor: "garbage from another build")
            XCTFail("expected cursorExpired")
        } catch {
            XCTAssertEqual(error as? MailError, .cursorExpired)
        }
        XCTAssertTrue(server.calls.isEmpty)
    }

    func testChangedMailboxListBecomesCursorExpired() async {
        // The cursor was issued when only the own mailbox existed; a link has been added since.
        let stale = RemailCursor(changes: "CUR", mailboxes: [own], drafts: [:]).encoded
        let server = standardServer()
        do {
            _ = try await makeProvider(server).sync(cursor: stale)
            XCTFail("expected cursorExpired")
        } catch {
            XCTAssertEqual(error as? MailError, .cursorExpired)
        }
        XCTAssertTrue(server.calls("/api/mail/changes").isEmpty)
    }

    func testOtherFailuresCarryTheServersErrorSentence() async {
        let server = standardServer { call in
            call.path == "/api/mail/changes" ? (503, #"{"error":"Remail is not configured."}"#) : nil
        }
        do {
            _ = try await makeProvider(server).sync(cursor: cursor())
            XCTFail("expected http")
        } catch {
            XCTAssertEqual(error as? MailError, .http(status: 503, message: "Remail is not configured."))
        }
    }
}

// MARK: - Reading, searching, acting, sending

final class RemailRequestTests: XCTestCase {
    func testSearchAsksEveryFolderOfEveryMailbox() async throws {
        let server = standardServer { call in
            call.path == "/api/mail/messages"
                ? (200, #"{"messages":[\#(summaryJSON(id: msgA, mailbox: linked, folder: "archive"))],"total":1,"next_cursor":null}"#)
                : nil
        }
        let hits = try await makeProvider(server).search("invoice a+b", limit: 50)
        let call = try XCTUnwrap(server.calls.first)
        XCTAssertEqual(call.method, "GET")
        XCTAssertEqual(call.path, "/api/mail/messages")
        XCTAssertEqual(call.query, ["q": "invoice a+b", "folder": "all", "mailbox": "all", "limit": "50"])
        XCTAssertEqual(hits.map(\.ref.id), ["\(linked):\(msgA)"])
        XCTAssertEqual(hits.first?.folder, .archive)
    }

    func testBodyMapsDetailAndPeeks() async throws {
        let detail = """
        {"id":"\(msgA)","thread_id":"\(thread1)","from":"sender@external.test","from_name":"Sender",
         "to":["sam@example.com"],"subject":"Hi","snippet":"s","attachment_count":1,
         "received_at":"2026-09-21T08:11:58.442Z","folder":"inbox","read":false,"starred":false,"labels":[],
         "mailbox_id":"\(linked)","mailbox_email":"scott@newtro.test",
         "cc":["raw-cc@x.test"],"bcc":[],
         "addresses":{"to":[{"name":"Scott","address":"sam@example.com"}],
                      "cc":[{"name":"Carol","address":"carol@x.test"}],"bcc":[],
                      "reply_to":[{"name":"","address":"replies@external.test"}],"delivered_to":["sam@example.com"]},
         "has_original":true,"in_reply_to":"<parent@ext.test>","message_id_header":"<this@ext.test>",
         "html":"<p>Hello</p>","text":"Hello",
         "headers":{"Message-ID":"<this@ext.test>","References":"<root@ext.test> <parent@ext.test>"},
         "attachments":[{"id":"att 1","filename":"invoice.pdf","content_type":"application/pdf",
                         "content_id":"<img1@ext>","content_disposition":"inline","size_bytes":81234},
                        {"id":"att2","filename":"old.txt","content_type":"text/plain","size_bytes":5}]}
        """
        let server = standardServer { call in
            call.path == "/api/mail/messages/\(msgA)" ? (200, detail) : nil
        }
        let id = "\(linked):\(msgA)"
        let body = try await makeProvider(server).body(for: id)

        let call = try XCTUnwrap(server.calls.first)
        XCTAssertEqual(call.method, "GET")
        XCTAssertEqual(call.path, "/api/mail/messages/\(msgA)")
        XCTAssertEqual(call.query, ["mailbox": linked, "peek": "1"])

        XCTAssertEqual(body.ref, MessageRef(accountID: "acct", id: id))
        XCTAssertEqual(body.html, "<p>Hello</p>")
        XCTAssertEqual(body.text, "Hello")
        XCTAssertEqual(body.to, [EmailAddress(name: "Scott", email: "sam@example.com")])
        XCTAssertEqual(body.cc, [EmailAddress(name: "Carol", email: "carol@x.test")])
        XCTAssertEqual(body.bcc, [])
        XCTAssertEqual(body.replyTo, [EmailAddress(email: "replies@external.test")])
        XCTAssertEqual(body.messageIDHeader, "<this@ext.test>")
        XCTAssertEqual(body.references, "<root@ext.test> <parent@ext.test>")
        XCTAssertEqual(body.attachments, [
            AttachmentInfo(id: "att 1", filename: "invoice.pdf", mimeType: "application/pdf", size: 81234, contentID: "img1@ext"),
            AttachmentInfo(id: "att2", filename: "old.txt", mimeType: "text/plain", size: 5, contentID: nil),
        ])
    }

    func testOutboundBodyWithEmptyBlockDecodes() async throws {
        let detail = """
        {"id":"\(msgA)","from":"sam@example.com","to":["a@b.test"],"folder":"sent","read":true,
         "mailbox_id":"\(own)","cc":["c@d.test"],"bcc":["e@f.test"],"in_reply_to":null,
         "message_id_header":null,"html":null,"text":null,"headers":{},"attachments":[]}
        """
        let server = standardServer { call in call.path == "/api/mail/messages/\(msgA)" ? (200, detail) : nil }
        let body = try await makeProvider(server).body(for: "\(own):\(msgA)")
        XCTAssertNil(body.html)
        XCTAssertNil(body.text)
        XCTAssertEqual(body.cc.map(\.email), ["c@d.test"])
        XCTAssertEqual(body.bcc.map(\.email), ["e@f.test"])
        XCTAssertNil(body.messageIDHeader)
        XCTAssertNil(body.references)
    }

    func testAttachmentDownloadPath() async throws {
        let server = RemailFakeServer { _ in (200, "RAWBYTES") }
        let info = AttachmentInfo(id: "att 1", filename: "a.pdf", mimeType: "application/pdf", size: 8)
        let data = try await makeProvider(server).attachmentData(messageID: "\(linked):\(msgA)", attachment: info)
        XCTAssertEqual(String(data: data, encoding: .utf8), "RAWBYTES")
        let call = try XCTUnwrap(server.calls.first)
        XCTAssertEqual(call.method, "GET")
        XCTAssertEqual(call.path, "/api/mail/messages/\(msgA)/attachments/att 1")
        XCTAssertEqual(call.query, ["mailbox": linked])
        XCTAssertEqual(call.headers["Authorization"], "Bearer tok")
    }

    func testSingleMessageActionsUseTheStateRoutePinnedToTheMailbox() async throws {
        let cases: [(MessageAction, [String: Any])] = [
            (.markRead(true), ["read": true]),
            (.markRead(false), ["read": false]),
            (.star(true), ["starred": true]),
            (.move(.archive), ["folder": "archive"]),
            (.move(.trash), ["folder": "trash"]),
            (.move(.junk), ["folder": "spam"]),
            (.move(.inbox), ["folder": "inbox"]),
        ]
        for (action, expected) in cases {
            let server = standardServer()
            try await makeProvider(server).apply(action, to: ["\(linked):\(msgA)"])
            XCTAssertEqual(server.calls.count, 1)
            let call = try XCTUnwrap(server.calls.first)
            XCTAssertEqual(call.method, "POST")
            XCTAssertEqual(call.path, "/api/mail/messages/\(msgA)/state")
            XCTAssertEqual(call.headers["Content-Type"], "application/json")
            var want = expected
            want["mailbox"] = linked
            XCTAssertEqual(call.body as NSDictionary, want as NSDictionary, "\(action)")
        }
    }

    func testSeveralMessagesGoThroughBulkAsExactRows() async throws {
        let server = RemailFakeServer { _ in (200, #"{"updated":2}"#) }
        try await makeProvider(server).apply(.move(.trash), to: ["\(own):\(msgA)", "\(linked):\(msgA)"])
        XCTAssertEqual(server.calls.count, 1)
        let call = try XCTUnwrap(server.calls.first)
        XCTAssertEqual(call.method, "POST")
        XCTAssertEqual(call.path, "/api/mail/messages/bulk")
        let want: [String: Any] = [
            "folder": "trash",
            "items": [["id": msgA, "mailbox_id": own], ["id": msgA, "mailbox_id": linked]],
        ]
        XCTAssertEqual(call.body as NSDictionary, want as NSDictionary)
    }

    func testPermanentDeleteIsRefusedBecauseTheServerHasNone() async {
        let server = standardServer()
        do {
            try await makeProvider(server).apply(.deleteForever, to: ["\(own):\(msgA)"])
            XCTFail("expected unsupported")
        } catch {
            guard case .unsupported = error as? MailError else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(server.calls.isEmpty)
    }

    func testDiscardingADraftDeletesIt() async throws {
        for action in [MessageAction.move(.trash), .deleteForever] {
            let server = standardServer()
            try await makeProvider(server).apply(action, to: ["draft:\(own):\(draft1)"])
            XCTAssertEqual(server.calls.count, 1)
            XCTAssertEqual(server.calls.first?.method, "DELETE")
            XCTAssertEqual(server.calls.first?.path, "/api/mail/drafts/\(draft1)")
        }
        // Read/star mean nothing for a draft and send nothing.
        let server = standardServer()
        try await makeProvider(server).apply(.markRead(true), to: ["draft:\(own):\(draft1)"])
        XCTAssertTrue(server.calls.isEmpty)
    }

    func testActionFailureSurfacesStatusAndMessage() async {
        let server = RemailFakeServer { _ in (404, #"{"error":"No such message."}"#) }
        do {
            try await makeProvider(server).apply(.star(true), to: ["\(own):\(msgA)"])
            XCTFail("expected http")
        } catch {
            XCTAssertEqual(error as? MailError, .http(status: 404, message: "No such message."))
        }
    }

    func testSendReplyShape() async throws {
        let server = RemailFakeServer { _ in
            (200, #"{"id":"x","remail_id":"y","thread_id":"\#(thread1)","scheduled_at":null,"mailbox_id":"\#(linked)"}"#)
        }
        let message = OutgoingMessage(
            accountID: "acct",
            from: EmailAddress(name: "Scott N", email: "scott@newtro.test"),
            to: [EmailAddress(name: "Sender", email: "sender@external.test")],
            cc: [EmailAddress(email: "carol@x.test")],
            bcc: [EmailAddress(email: "hidden@x.test")],
            subject: "Re: Hi",
            text: "Thanks",
            html: "<p>Thanks</p>",
            inReplyTo: MessageRef(accountID: "acct", id: "\(linked):\(msgA)"),
            threadID: thread1,
            inReplyToHeader: "<this@ext.test>",
            referencesHeader: "<root@ext.test> <this@ext.test>",
            attachments: [OutgoingAttachment(filename: "a.txt", mimeType: "text/plain", data: Data("hi".utf8))])
        try await makeProvider(server).send(message)

        // A reply is pinned to the parent's mailbox, so no /senders lookup is needed.
        XCTAssertEqual(server.calls.count, 1)
        let call = try XCTUnwrap(server.calls.first)
        XCTAssertEqual(call.method, "POST")
        XCTAssertEqual(call.path, "/api/mail/send")
        XCTAssertEqual(call.headers["Authorization"], "Bearer tok")
        var body = call.body
        let draftID = try XCTUnwrap(body.removeValue(forKey: "draft_id") as? String)
        XCTAssertNotNil(UUID(uuidString: draftID))
        XCTAssertEqual(draftID, draftID.lowercased())
        XCTAssertEqual(draftID, message.draftID)
        let want: [String: Any] = [
            "from": "scott@newtro.test",
            "to": ["sender@external.test"],
            "cc": ["carol@x.test"],
            "bcc": ["hidden@x.test"],
            "subject": "Re: Hi",
            "text": "Thanks",
            "html": "<p>Thanks</p>",
            "reply_to_message": msgA,
            "mailbox": linked,
            "attachments": [["filename": "a.txt", "content": "aGk=", "content_type": "text/plain"]],
        ]
        // Threading headers are the server's to derive: none are sent.
        XCTAssertEqual(body as NSDictionary, want as NSDictionary)
    }

    /// The idempotency key belongs to the message, not to the attempt: a
    /// retry after a failure (or a lost response) repeats it.
    func testRetryingASendRepeatsTheDraftID() async throws {
        let attempts = LockedCounter()
        let server = RemailFakeServer { call in
            guard call.path == "/api/mail/send" else { return (200, sendersJSON) }
            return attempts.next() == 0 ? (502, #"{"error":"Bad gateway."}"#) : (200, #"{"id":"x"}"#)
        }
        let message = OutgoingMessage(accountID: "acct", from: EmailAddress(email: "scott@newtro.test"),
                                      to: [EmailAddress(email: "a@b.test")], subject: "Hi", text: "Body")
        let provider = makeProvider(server)
        do {
            try await provider.send(message)
            XCTFail("expected the first attempt to fail")
        } catch {}
        try await provider.send(message)

        let keys = server.calls("/api/mail/send").map { $0.body["draft_id"] as? String }
        XCTAssertEqual(keys, [message.draftID, message.draftID])

        let another = OutgoingMessage(accountID: "acct", from: message.from, to: message.to, subject: "Hi", text: "Body")
        XCTAssertNotEqual(another.draftID, message.draftID)
    }

    /// A forward names the original (its attachments come from there) but
    /// has no thread id; it must not be filed as a reply to it.
    func testForwardIsNotThreadedAsAReply() async throws {
        let server = RemailFakeServer { _ in (200, #"{"id":"x"}"#) }
        let forward = OutgoingMessage(
            accountID: "acct", from: EmailAddress(email: "scott@newtro.test"),
            to: [EmailAddress(email: "a@b.test")], subject: "Fwd: Hi", text: "FYI",
            inReplyTo: MessageRef(accountID: "acct", id: "\(linked):\(msgA)"), threadID: nil)
        try await makeProvider(server).send(forward)
        let call = try XCTUnwrap(server.calls("/api/mail/send").first)
        XCTAssertNil(call.body["reply_to_message"])
        // Still sent from the mailbox that holds the original.
        XCTAssertEqual(call.body["mailbox"] as? String, linked)
    }

    func testNewMessageIsPinnedToTheMailboxItsFromBelongsTo() async throws {
        let server = standardServer { call in
            call.path == "/api/mail/senders" ? (200, sendersJSON) : nil
        }
        let message = OutgoingMessage(accountID: "acct", from: EmailAddress(email: "Scott@Newtro.test"),
                                      to: [EmailAddress(email: "a@b.test")], subject: "Hi", text: "Body")
        try await makeProvider(server).send(message)
        let call = try XCTUnwrap(server.calls("/api/mail/send").first)
        XCTAssertEqual(call.body["mailbox"] as? String, linked)
        XCTAssertNil(call.body["reply_to_message"])
        XCTAssertNil(call.body["html"])
        XCTAssertNil(call.body["attachments"])
    }

    func testSendAddressesOwnFirstWithTheSignInAddressAsDefault() async throws {
        let server = standardServer { call in
            call.path == "/api/mail/senders" ? (200, sendersJSON) : nil
        }
        let addresses = try await makeProvider(server).sendAddresses()
        XCTAssertEqual(addresses.map(\.email),
                       ["sam@example.com", "billing@example.com", "scott@newtro.test"])
        XCTAssertEqual(addresses.first?.name, "Scott")
        XCTAssertEqual(addresses.last?.name, "Scott N")
    }
}

private let sendersJSON = """
{"mailboxes":[
  {"mailbox_id":"\(linked)","mailbox_email":"scott@newtro.test","mailbox_name":"Scott N","own":false,
   "domains":[{"domain":"newtro.test","can_send":true,"can_receive":true,"is_owner":false,
               "can_use_unassigned":false,"addresses":["scott@newtro.test"]},
              {"domain":"readonly.test","can_send":false,"addresses":["nope@readonly.test"]}]},
  {"mailbox_id":"\(own)","mailbox_email":"sam@example.com","mailbox_name":"Scott","own":true,
   "domains":[{"domain":"example.com","can_send":true,"can_receive":true,"is_owner":true,
               "can_use_unassigned":true,"addresses":["billing@example.com","sam@example.com"]}]}
]}
"""

// MARK: - Sign-in

final class RemailAuthTests: XCTestCase {
    private final class Vault: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: String] = [:]
        func set(_ value: String, _ key: String) { lock.lock(); values[key] = value; lock.unlock() }
        var all: [String: String] { lock.lock(); defer { lock.unlock() }; return values }
    }

    func testSignInStoresTokenAndFillsTheAccountFromMe() async throws {
        let server = RemailFakeServer { call in
            switch call.path {
            case "/api/auth/login":
                return (200, #"{"ok":true,"token":"TOKEN123","expires_at":"2026-10-21T09:14:02.118Z"}"#)
            case "/api/auth/me":
                return (200, meJSON)
            default:
                return (404, #"{"error":"nope"}"#)
            }
        }
        let vault = Vault()
        let url = URL(string: "https://mail.example.test/")!
        let account = try await RemailAuth.signIn(server: url, email: " Sam@example.com ", password: "hunter2hunter2",
                                                  transport: server, store: { vault.set($0, $1) })

        XCTAssertEqual(server.calls.map(\.path), ["/api/auth/login", "/api/auth/me"])
        let login = server.calls[0]
        XCTAssertEqual(login.method, "POST")
        XCTAssertEqual(login.headers["X-Client"], "mobile")
        XCTAssertNil(login.headers["Authorization"])
        XCTAssertEqual(login.body as NSDictionary, ["email": "Sam@example.com", "password": "hunter2hunter2"] as NSDictionary)
        XCTAssertEqual(server.calls[1].headers["Authorization"], "Bearer TOKEN123")

        XCTAssertEqual(account.kind, .remail)
        XCTAssertEqual(account.email, "sam@example.com")
        XCTAssertEqual(account.displayName, "Scott")
        XCTAssertEqual(account.serverURL, url)

        // The token and its expiry, under the account's id. Never the password.
        XCTAssertEqual(vault.all, ["\(account.id).token": "TOKEN123",
                                   "\(account.id).tokenExpiry": "2026-10-21T09:14:02.118Z"])
        XCTAssertFalse(vault.all.values.contains("hunter2hunter2"))
    }

    func testSignInAgainKeepsTheExistingAccountID() async throws {
        let server = RemailFakeServer { call in
            call.path == "/api/auth/login" ? (200, #"{"ok":true,"token":"T2","expires_at":"x"}"#) : (200, meJSON)
        }
        let vault = Vault()
        let existing = Account(id: "keep-me", kind: .remail, email: "sam@example.com", colorHex: "#FF0000")
        let account = try await RemailAuth.signIn(server: URL(string: "https://mail.example.test")!,
                                                  email: "sam@example.com", password: "pw", replacing: existing,
                                                  transport: server, store: { vault.set($0, $1) })
        XCTAssertEqual(account.id, "keep-me")
        XCTAssertEqual(account.colorHex, "#FF0000")
        XCTAssertEqual(vault.all["keep-me.token"], "T2")
    }

    func testSignInFailureSurfacesTheServersSentence() async {
        let server = RemailFakeServer { _ in (401, #"{"error":"Invalid email or password."}"#) }
        let vault = Vault()
        do {
            _ = try await RemailAuth.signIn(server: URL(string: "https://mail.example.test")!, email: "a@b.test",
                                            password: "wrong", transport: server, store: { vault.set($0, $1) })
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? MailError, .http(status: 401, message: "Invalid email or password."))
            XCTAssertEqual(error.localizedDescription.contains("Invalid email or password."), true)
        }
        XCTAssertTrue(vault.all.isEmpty)
        XCTAssertEqual(server.calls.count, 1)
    }

    func testLoginWithoutATokenIsAnError() async {
        let server = RemailFakeServer { _ in (200, #"{"ok":true}"#) }
        do {
            _ = try await RemailAuth.signIn(server: URL(string: "https://mail.example.test")!, email: "a@b.test",
                                            password: "pw", transport: server, store: { _, _ in })
            XCTFail("expected failure")
        } catch {
            guard case .decoding = error as? MailError else { return XCTFail("\(error)") }
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value - 1
    }
}

// MARK: - Labels

private let labelOwn = "99999999-9999-4999-8999-999999999991"
private let labelLinked = "99999999-9999-4999-8999-999999999992"

private func labelJSON(_ id: String, _ name: String, color: String = "#22c55e") -> String {
    #"{"id":"\#(id)","name":"\#(name)","color":"\#(color)"}"#
}

final class RemailLabelTests: XCTestCase {
    func testLabelsListEveryMailboxWithCompositeIDsAndColours() async throws {
        let server = standardServer { call in
            guard call.path == "/api/mail/labels" else { return nil }
            return (200, """
            {"labels":[
              {"id":"\(labelOwn)","name":"Receipts","color":"#22c55e","uses":3,"mailbox_id":"\(own)","mailbox_email":"Sam@example.com"},
              {"id":"\(labelLinked)","name":"Receipts","color":"not-a-colour","uses":0,"mailbox_id":"\(linked)","mailbox_email":"scott@newtro.test"},
              {"name":"no id, skipped"}
            ]}
            """)
        }
        let labels = try await makeProvider(server).labels()
        let call = try XCTUnwrap(server.calls("/api/mail/labels").first)
        XCTAssertEqual(call.method, "GET")
        XCTAssertEqual(call.query, ["mailbox": "all"])
        XCTAssertEqual(labels, [
            MailLabel(accountID: "acct", labelID: "\(own):\(labelOwn)", name: "Receipts", colorHex: "#22C55E"),
            // A linked mailbox's label says whose it is; a colour that is not one is dropped.
            MailLabel(accountID: "acct", labelID: "\(linked):\(labelLinked)", name: "Receipts (scott@newtro.test)", colorHex: nil),
        ])
    }

    func testLabelWithoutAMailboxKeepsABareID() throws {
        let wire = try JSONDecoder().decode(RemailWireLabel.self, from: Data(labelJSON("l9", "Old", color: "#abc").utf8))
        XCTAssertEqual(wire.label(accountID: "acct", ownEmail: "sam@example.com"),
                       MailLabel(accountID: "acct", labelID: "l9", name: "Old", colorHex: "#AABBCC"))
        XCTAssertEqual(RemailLabelID("l9"), RemailLabelID(mailbox: nil, serverID: "l9"))
        XCTAssertEqual(RemailLabelID("\(own):l9"), RemailLabelID(mailbox: own, serverID: "l9"))
        XCTAssertEqual(RemailLabelID("\(own):l9").encoded, "\(own):l9")
    }

    func testSummaryLabelIDsMatchLabelsInListsChangesAndRefetch() async throws {
        let labelled = summaryJSON(id: msgA, mailbox: linked, labels: labelJSON(labelLinked, "Receipts"))
        let row = summaryJSON(id: msgB, labels: labelJSON(labelOwn, "Receipts"))
        let detail = String(row[..<row.lastIndex(of: "}")!])
            + #","html":null,"text":"hi","cc":[],"bcc":[],"headers":{},"attachments":[]}"#
        let server = standardServer(
            changes: changesJSON(messages: labelled,
                                 stateChanges: #"{"id":"\#(msgB)","mailbox_id":"\#(own)","folder":"archive","read":true,"starred":false}"#)
        ) { call in
            call.path == "/api/mail/messages/\(msgB)" ? (200, detail) : nil
        }
        let delta = try await makeProvider(server).sync(cursor: cursor())
        XCTAssertEqual(delta.upserts.map(\.ref.id), ["\(linked):\(msgA)", "\(own):\(msgB)"])
        XCTAssertEqual(delta.upserts[0].labels, ["\(linked):\(labelLinked)"])
        // A state change for a row not seen before is refetched, labels included.
        XCTAssertEqual(delta.upserts[1].labels, ["\(own):\(labelOwn)"])
        XCTAssertEqual(delta.upserts[1].folder, .archive)
    }

    func testMessagesForALabelAsksItsMailboxAndPagesToTheLimit() async throws {
        let ids = (0..<5).map { "aaaaaaaa-aaaa-4aaa-8aaa-00000000000\($0)" }
        func page(_ slice: ArraySlice<String>, next: String?) -> String {
            let rows = slice.map { summaryJSON(id: $0, mailbox: linked, folder: "archive", labels: labelJSON(labelLinked, "Receipts")) }
            return #"{"messages":[\#(rows.joined(separator: ",")),{"bad":true}],"total":5,"next_cursor":\#(next.map { "\"\($0)\"" } ?? "null")}"#
        }
        let server = standardServer { call in
            guard call.path == "/api/mail/messages" else { return nil }
            switch call.query["cursor"] {
            case nil: return (200, page(ids[0..<2], next: "P2"))
            case "P2": return (200, page(ids[2..<4], next: "P3"))
            default: return (200, page(ids[4..<5], next: nil))
            }
        }
        let provider = makeProvider(server)
        let all = try await provider.messages(labelID: "\(linked):\(labelLinked)", limit: 200)
        XCTAssertEqual(all.map(\.ref.id), ids.map { "\(linked):\($0)" })
        XCTAssertEqual(all.first?.labels, ["\(linked):\(labelLinked)"])
        XCTAssertEqual(all.first?.folder, .archive)
        let calls = server.calls("/api/mail/messages")
        XCTAssertEqual(calls.count, 3)
        // The default folder with `label` is Inbox + Archive + Sent on the server;
        // `folder=all` would add Spam and Trash.
        XCTAssertEqual(calls[0].query, ["label": labelLinked, "folder": "inbox", "mailbox": linked, "limit": "200"])
        XCTAssertEqual(calls.map { $0.query["cursor"] }, [nil, "P2", "P3"])

        // The limit stops the paging and trims the answer.
        let some = try await provider.messages(labelID: "\(linked):\(labelLinked)", limit: 3)
        XCTAssertEqual(some.count, 3)
        let later = server.calls("/api/mail/messages").dropFirst(3)
        XCTAssertEqual(later.map { $0.query["limit"] }, ["3", "1"])

        // A bare label id (no mailbox known) looks in every mailbox.
        _ = try await provider.messages(labelID: labelOwn, limit: 1)
        XCTAssertEqual(server.calls("/api/mail/messages").last?.query["mailbox"], "all")
        XCTAssertEqual(server.calls("/api/mail/messages").last?.query["label"], labelOwn)
    }

    func testAddAndRemoveLabelUseThePerMessageRoutePinnedToTheMailbox() async throws {
        let server = standardServer { call in
            call.path.hasSuffix("/labels") && call.method == "POST"
                ? (200, #"{"labels":[\#(labelJSON(labelOwn, "Receipts"))]}"#) : nil
        }
        let provider = makeProvider(server)
        try await provider.apply(.addLabel("\(own):\(labelOwn)"), to: ["\(own):\(msgA)", "\(own):\(msgB)", "draft:\(own):\(draft1)"])
        try await provider.apply(.removeLabel("\(own):\(labelOwn)"), to: ["\(own):\(msgA)"])

        let calls = server.calls.filter { $0.path.hasSuffix("/labels") }
        XCTAssertEqual(Set(calls.prefix(2).map(\.path)),
                       ["/api/mail/messages/\(msgA)/labels", "/api/mail/messages/\(msgB)/labels"])
        XCTAssertEqual(calls.count, 3) // The draft is skipped: a draft carries no labels.
        for call in calls.prefix(2) {
            XCTAssertEqual(call.method, "POST")
            XCTAssertEqual(call.body["add"] as? [String], [labelOwn])
            XCTAssertNil(call.body["remove"])
            XCTAssertEqual(call.body["mailbox"] as? String, own)
        }
        XCTAssertEqual(calls[2].path, "/api/mail/messages/\(msgA)/labels")
        XCTAssertEqual(calls[2].body["remove"] as? [String], [labelOwn])
        XCTAssertNil(calls[2].body["add"])
        XCTAssertEqual(calls[2].body["mailbox"] as? String, own)
        // Nothing went through the state or bulk routes: labels leave the folder alone.
        XCTAssertTrue(server.calls.allSatisfy { !$0.path.hasSuffix("/state") && !$0.path.hasSuffix("/bulk") })
    }

    func testLabelChangeIsRememberedForLaterStateChanges() async throws {
        // `/changes` never reports a label change, and a state change is rebuilt
        // from what the provider remembers: the label has to be in that memory.
        var first = true
        let lock = NSLock()
        let server = standardServer { call in
            if call.path == "/api/mail/changes" {
                lock.lock(); defer { lock.unlock() }
                if first {
                    first = false
                    return (200, changesJSON(messages: summaryJSON(id: msgA)))
                }
                return (200, changesJSON(stateChanges: #"{"id":"\#(msgA)","mailbox_id":"\#(own)","folder":"inbox","read":true,"starred":false}"#))
            }
            if call.path.hasSuffix("/labels") { return (200, #"{"labels":[\#(labelJSON(labelOwn, "Receipts"))]}"#) }
            return nil
        }
        let provider = makeProvider(server)
        let seen = try await provider.sync(cursor: cursor())
        XCTAssertEqual(seen.upserts.first?.labels, [])
        try await provider.apply(.addLabel("\(own):\(labelOwn)"), to: ["\(own):\(msgA)"])
        let delta = try await provider.sync(cursor: cursor())
        XCTAssertEqual(delta.upserts.first?.labels, ["\(own):\(labelOwn)"])
        XCTAssertEqual(delta.upserts.first?.isRead, true)
    }

    func testALabelOfAnotherMailboxIsRefusedBeforeAnyRequest() async {
        let server = standardServer()
        let provider = makeProvider(server)
        do {
            try await provider.apply(.addLabel("\(linked):\(labelLinked)"), to: ["\(linked):\(msgA)", "\(own):\(msgB)"])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? MailError,
                           .unsupported("That label belongs to a different mailbox than the message."))
        }
        XCTAssertTrue(server.calls.isEmpty)
    }

    func testCreateLabelPostsTheNameToTheOwnMailbox() async throws {
        let server = standardServer { call in
            guard call.path == "/api/mail/labels", call.method == "POST" else { return nil }
            return (200, ##"{"label":{"id":"\##(labelOwn)","name":"Travel","color":"#6b7280","mailbox_id":"\##(own)","mailbox_email":"sam@example.com"}}"##)
        }
        let label = try await makeProvider(server).createLabel(name: "  Travel ")
        let call = try XCTUnwrap(server.calls("/api/mail/labels").first)
        XCTAssertEqual(call.method, "POST")
        // No `mailbox` (the server's default is the own one) and no `color` (its default grey).
        XCTAssertEqual(call.body.keys.sorted(), ["name"])
        XCTAssertEqual(call.body["name"] as? String, "Travel")
        XCTAssertEqual(label, MailLabel(accountID: "acct", labelID: "\(own):\(labelOwn)", name: "Travel", colorHex: "#6B7280"))
    }

    func testCreateLabelConflictSurfacesTheServersSentence() async {
        let server = standardServer { call in
            call.path == "/api/mail/labels" ? (409, #"{"error":"A label named \"Travel\" already exists."}"#) : nil
        }
        do {
            _ = try await makeProvider(server).createLabel(name: "Travel")
            XCTFail("expected a conflict")
        } catch {
            XCTAssertEqual(error as? MailError, .http(status: 409, message: "A label named \"Travel\" already exists."))
        }
    }
}
