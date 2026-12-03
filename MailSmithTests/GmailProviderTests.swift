import Foundation
import XCTest
@testable import MailSmith

final class GmailProviderTests: XCTestCase {
    typealias Reply = GmailFakeServer.Reply

    // MARK: Initial sync

    func testInitialSyncReadsHistoryIDFirstThenPages() async throws {
        let server = GmailFakeServer { call, _ in
            switch call.path {
            case "/profile": return .json(["emailAddress": "me@example.com", "historyId": "5000"])
            case "/messages":
                if call.first("pageToken") == nil {
                    return .json(["messages": (1...100).map { ["id": "a\($0)"] }, "nextPageToken": "page2"])
                }
                return .json(["messages": [["id": "b1"], ["id": "gone"]]])
            case "/messages/gone": return .error(404, "Requested entity was not found.")
            default:
                let id = String(call.path.dropFirst("/messages/".count))
                return .json(GmailFixtures.metadata(id: id, labels: id == "b1" ? ["TRASH"] : ["INBOX", "UNREAD"]))
            }
        }
        let provider = GmailFixtures.provider(server)

        let first = try await provider.sync(cursor: nil)
        XCTAssertEqual(server.apiCalls.prefix(2), ["GET /profile", "GET /messages"])
        let list = server.calls[1]
        XCTAssertEqual(list.first("includeSpamTrash"), "true")
        XCTAssertEqual(list.first("maxResults"), "100")
        XCTAssertEqual(first.upserts.count, 100)
        XCTAssertEqual(first.upserts.first?.ref.id, "a1")
        XCTAssertTrue(first.hasMore)
        XCTAssertEqual(first.nextCursor, "p:5000:100:page2")
        let fetch = server.calls.first { $0.path == "/messages/a1" }!
        XCTAssertEqual(fetch.first("format"), "metadata")
        XCTAssertEqual(Set(fetch.query["metadataHeaders"] ?? []), ["From", "To", "Subject", "Date", "Content-Type"])
        XCTAssertEqual(fetch.authorization, "Bearer access-1")

        let second = try await provider.sync(cursor: first.nextCursor)
        XCTAssertEqual(server.calls.filter { $0.path == "/profile" }.count, 1)
        XCTAssertEqual(server.calls.last { $0.path == "/messages" }?.first("pageToken"), "page2")
        XCTAssertEqual(second.upserts.map(\.ref.id), ["b1"])
        XCTAssertEqual(second.upserts.first?.folder, .trash)
        XCTAssertFalse(second.hasMore)
        XCTAssertEqual(second.nextCursor, "h:5000")
    }

    func testInitialSyncStopsAtTarget() async throws {
        let server = GmailFakeServer { call, earlier in
            switch call.path {
            case "/profile": return .json(["emailAddress": "me@example.com", "historyId": "7"])
            case "/messages":
                return .json(["messages": (1...100).map { ["id": "p\(earlier)-\($0)"] }, "nextPageToken": "next\(earlier + 1)"])
            default: return .json(GmailFixtures.metadata(id: String(call.path.dropFirst("/messages/".count))))
            }
        }
        let provider = GmailFixtures.provider(server)
        var cursor: String?
        var total = 0
        var rounds = 0
        repeat {
            let delta = try await provider.sync(cursor: cursor)
            total += delta.upserts.count
            cursor = delta.nextCursor
            rounds += 1
            if !delta.hasMore { break }
        } while rounds < 10
        XCTAssertEqual(rounds, 3)
        XCTAssertEqual(total, GmailProvider.initialLoadTarget)
        XCTAssertEqual(cursor, "h:7")
    }

    func testUnreadableCursorAndStalePageTokenExpire() async {
        let server = GmailFakeServer { _, _ in .error(400, "Invalid pageToken") }
        let provider = GmailFixtures.provider(server)
        await XCTAssertThrowsMailError(.cursorExpired) { try await provider.sync(cursor: "nonsense") }
        await XCTAssertThrowsMailError(.cursorExpired) { try await provider.sync(cursor: "p:5:100:old") }
    }

    // MARK: History sync

    func testHistorySyncCollectsChangesAndDeletions() async throws {
        let server = GmailFakeServer { call, _ in
            switch call.path {
            case "/history":
                if call.first("pageToken") == nil {
                    return .json(["history": [
                        ["id": "101", "messagesAdded": [["message": ["id": "new1", "threadId": "t", "labelIds": ["INBOX"]]]]],
                        ["id": "102", "labelsAdded": [["message": ["id": "old1"], "labelIds": ["STARRED"]]]],
                        ["id": "103", "messagesAdded": [["message": ["id": "draft1"]]]],
                    ], "nextPageToken": "h2", "historyId": "150"])
                }
                return .json(["history": [
                    ["id": "104", "labelsRemoved": [["message": ["id": "old2"], "labelIds": ["UNREAD"]]]],
                    ["id": "105", "messagesDeleted": [["message": ["id": "draft1"]]]],
                    ["id": "106", "messagesDeleted": [["message": ["id": "dead1"]]]],
                    ["id": "107", "labelsAdded": [["message": ["id": "new1"], "labelIds": ["UNREAD"]]]],
                    ["id": "108", "labelsAdded": [["message": ["id": "vanished"], "labelIds": ["UNREAD"]]]],
                ], "historyId": "200"])
            case "/messages/vanished": return .error(404, "Requested entity was not found.")
            case "/messages/old1": return .json(GmailFixtures.metadata(id: "old1", labels: ["INBOX", "STARRED"]))
            case "/messages/old2": return .json(GmailFixtures.metadata(id: "old2", labels: []))
            case "/messages/new1": return .json(GmailFixtures.metadata(id: "new1", labels: ["INBOX", "UNREAD"]))
            default: return .error(500, "unexpected \(call.path)")
            }
        }
        let provider = GmailFixtures.provider(server)
        let delta = try await provider.sync(cursor: "h:100")

        let history = server.calls.filter { $0.path == "/history" }
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(history[0].first("startHistoryId"), "100")
        XCTAssertEqual(history[1].first("startHistoryId"), "100")
        XCTAssertEqual(history[1].first("pageToken"), "h2")

        XCTAssertEqual(delta.upserts.map(\.ref.id), ["new1", "old1", "old2"])
        XCTAssertEqual(delta.upserts.map(\.folder), [.inbox, .inbox, .archive])
        XCTAssertEqual(delta.upserts[1].isStarred, true)
        XCTAssertEqual(Set(delta.removedIDs), ["draft1", "dead1", "vanished"])
        XCTAssertEqual(delta.nextCursor, "h:200")
        XCTAssertFalse(delta.hasMore)
        // Each changed message is fetched once; deleted ones are never fetched.
        XCTAssertEqual(server.calls.filter { $0.path == "/messages/new1" }.count, 1)
        XCTAssertTrue(server.calls.filter { $0.path == "/messages/draft1" || $0.path == "/messages/dead1" }.isEmpty)
    }

    func testHistorySyncWithNoChangesKeepsCursorMoving() async throws {
        let server = GmailFakeServer { _, _ in .json(["historyId": "321"]) }
        let delta = try await GmailFixtures.provider(server).sync(cursor: "h:300")
        XCTAssertTrue(delta.upserts.isEmpty)
        XCTAssertTrue(delta.removedIDs.isEmpty)
        XCTAssertEqual(delta.nextCursor, "h:321")
    }

    func testHistory404MeansCursorExpired() async {
        let server = GmailFakeServer { _, _ in .error(404, "Requested entity was not found.") }
        let provider = GmailFixtures.provider(server)
        await XCTAssertThrowsMailError(.cursorExpired) { try await provider.sync(cursor: "h:1") }
    }

    // MARK: Tokens, errors, retries

    func testRefreshesOnceOn401AndRetries() async throws {
        let tokens = GmailFixtures.validTokens()
        let server = GmailFakeServer { call, _ in
            if call.path == "/token" { return .json(["access_token": "access-2", "expires_in": 3599, "token_type": "Bearer"]) }
            if call.authorization == "Bearer access-1" { return .error(401, "Invalid Credentials") }
            return .json(["historyId": "9"])
        }
        let provider = GmailFixtures.provider(server, tokens: tokens)
        let delta = try await provider.sync(cursor: "h:1")
        XCTAssertEqual(delta.nextCursor, "h:9")
        XCTAssertEqual(server.calls.map(\.path), ["/history", "/token", "/history"])
        XCTAssertEqual(server.calls[2].authorization, "Bearer access-2")
        let form = server.tokenCalls[0].form
        XCTAssertEqual(form["grant_type"], "refresh_token")
        XCTAssertEqual(form["refresh_token"], "refresh-1")
        XCTAssertEqual(form["client_id"], "client-id")
        XCTAssertEqual(form["client_secret"], "client-secret")
        XCTAssertEqual(tokens.get(GmailTokenKey.accessToken), "access-2")

        // The new token is reused; no further refresh.
        _ = try await provider.sync(cursor: "h:9")
        XCTAssertEqual(server.tokenCalls.count, 1)
    }

    func testPersistent401BecomesAuthRequired() async {
        let server = GmailFakeServer { call, _ in
            call.path == "/token" ? .json(["access_token": "access-2", "expires_in": 3599]) : .error(401, "Invalid Credentials")
        }
        let provider = GmailFixtures.provider(server)
        await XCTAssertThrowsMailError(.authRequired("me@example.com")) { try await provider.sync(cursor: "h:1") }
        XCTAssertEqual(server.calls.map(\.path), ["/history", "/token", "/history"])
    }

    func testExpiredTokenIsRefreshedOnceForConcurrentCalls() async throws {
        let tokens = GmailMemoryTokenStore([
            GmailTokenKey.refreshToken: "refresh-1", GmailTokenKey.accessToken: "stale",
            GmailTokenKey.accessTokenExpiry: String(Date().addingTimeInterval(-10).timeIntervalSince1970),
        ])
        let server = GmailFakeServer { call, _ in
            if call.path == "/token" { return .json(["access_token": "fresh", "expires_in": 3600]) }
            return call.authorization == "Bearer fresh" ? .json(["historyId": "2"]) : .error(401, "stale")
        }
        let provider = GmailFixtures.provider(server, tokens: tokens)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { _ = try await provider.sync(cursor: "h:1") } }
            try await group.waitForAll()
        }
        XCTAssertEqual(server.tokenCalls.count, 1)
        XCTAssertEqual(server.calls.filter { $0.path == "/history" }.count, 12)
    }

    func testInvalidGrantMeansAuthRequired() async {
        let tokens = GmailMemoryTokenStore([GmailTokenKey.refreshToken: "revoked"])
        let server = GmailFakeServer { _, _ in
            .json(["error": "invalid_grant", "error_description": "Token has been expired or revoked."], status: 400)
        }
        let provider = GmailFixtures.provider(server, tokens: tokens)
        await XCTAssertThrowsMailError(.authRequired("me@example.com")) { try await provider.sync(cursor: nil) }
        XCTAssertEqual(server.calls.map(\.path), ["/token"])
    }

    func testMissingRefreshTokenMeansAuthRequiredAndOtherTokenErrorsAreHTTP() async {
        let none = GmailFixtures.provider(GmailFakeServer { _, _ in .empty }, tokens: GmailMemoryTokenStore())
        await XCTAssertThrowsMailError(.authRequired("me@example.com")) { try await none.sendAddresses() }

        let server = GmailFakeServer { _, _ in .json(["error": "invalid_client", "error_description": "The OAuth client was not found."], status: 401) }
        let provider = GmailFixtures.provider(server, tokens: GmailMemoryTokenStore([GmailTokenKey.refreshToken: "r"]))
        await XCTAssertThrowsMailError(.http(status: 401, message: "The OAuth client was not found.")) { try await provider.sendAddresses() }
    }

    func testBackoffRetriesOn429And5xxThenGivesUp() async throws {
        let flaky = GmailFakeServer { _, earlier in
            switch earlier {
            case 0: return .error(429, "Too many requests")
            case 1: return .error(503, "Backend Error")
            case 2: return .error(403, "User-rate limit exceeded.", reason: "userRateLimitExceeded")
            default: return .json(["historyId": "5"])
            }
        }
        let delta = try await GmailFixtures.provider(flaky).sync(cursor: "h:1")
        XCTAssertEqual(delta.nextCursor, "h:5")
        XCTAssertEqual(flaky.calls.count, 4)

        let down = GmailFakeServer { _, _ in .error(503, "The service is currently unavailable.") }
        let provider = GmailFixtures.provider(down)
        await XCTAssertThrowsMailError(.http(status: 503, message: "The service is currently unavailable.")) {
            try await provider.sync(cursor: "h:1")
        }
        XCTAssertEqual(down.calls.count, 4) // first try + 3 retries
    }

    func testErrorsCarryGooglesMessageAndAreNotRetried() async {
        let server = GmailFakeServer { _, _ in .error(403, "Request had insufficient authentication scopes.", reason: "insufficientPermissions") }
        let provider = GmailFixtures.provider(server)
        await XCTAssertThrowsMailError(.http(status: 403, message: "Request had insufficient authentication scopes.")) {
            try await provider.body(for: "m1")
        }
        XCTAssertEqual(server.calls.count, 1)
    }

    // MARK: Search, body, attachments

    func testSearchListsThenFetchesInOrder() async throws {
        let server = GmailFakeServer { call, _ in
            if call.path == "/messages" { return .json(["messages": [["id": "s1"], ["id": "s2"], ["id": "s3"]]]) }
            if call.path == "/messages/s2" { return .error(404, "gone") }
            return .json(GmailFixtures.metadata(id: String(call.path.dropFirst("/messages/".count))))
        }
        let hits = try await GmailFixtures.provider(server).search("from:ann a+b", limit: 2)
        XCTAssertEqual(server.calls[0].first("q"), "from:ann a+b")
        XCTAssertEqual(server.calls[0].first("maxResults"), "2")
        XCTAssertEqual(hits.map(\.ref.id), ["s1"])
        XCTAssertFalse(server.calls.contains { $0.path == "/messages/s3" })
        let none = try await GmailFixtures.provider(server).search("   ", limit: 10)
        XCTAssertTrue(none.isEmpty)
    }

    func testBodyParsesFullMessage() async throws {
        let server = GmailFakeServer { _, _ in
            .json(["id": "m1", "threadId": "t1", "labelIds": ["INBOX"], "payload": [
                "mimeType": "multipart/mixed", "filename": "",
                "headers": [
                    ["name": "To", "value": "me@example.com, \"Lee, Ann\" <ann@example.com>, bob@example.com"],
                    ["name": "Cc", "value": "=?UTF-8?B?SsO8cmdlbg==?= <j@example.com>, c2@example.com"],
                    ["name": "Bcc", "value": "b@example.com"],
                    ["name": "Reply-To", "value": "Replies <r@example.com>"],
                    ["name": "Message-Id", "value": "<abc@mail.gmail.com>"],
                    ["name": "References", "value": "<a@x> <b@x>"],
                ],
                "parts": [
                    ["partId": "0", "mimeType": "text/html", "filename": "", "body": ["data": GmailFixtures.b64("<b>hi</b>")]],
                    ["partId": "1", "mimeType": "application/zip", "filename": "a.zip", "body": ["attachmentId": "ATT", "size": 77]],
                ],
            ]])
        }
        let body = try await GmailFixtures.provider(server).body(for: "m1")
        XCTAssertEqual(server.calls[0].first("format"), "full")
        XCTAssertEqual(body.ref, MessageRef(accountID: "acct-1", id: "m1"))
        XCTAssertEqual(body.html, "<b>hi</b>")
        XCTAssertNil(body.text)
        XCTAssertEqual(body.to, [EmailAddress(email: "me@example.com"), EmailAddress(name: "Lee, Ann", email: "ann@example.com"),
                                 EmailAddress(email: "bob@example.com")])
        XCTAssertEqual(body.cc, [EmailAddress(name: "Jürgen", email: "j@example.com"), EmailAddress(email: "c2@example.com")])
        XCTAssertEqual(body.bcc.map(\.email), ["b@example.com"])
        XCTAssertEqual(body.replyTo, [EmailAddress(name: "Replies", email: "r@example.com")])
        XCTAssertEqual(body.messageIDHeader, "<abc@mail.gmail.com>")
        XCTAssertEqual(body.references, "<a@x> <b@x>")
        XCTAssertEqual(body.attachments, [AttachmentInfo(id: "ATT", filename: "a.zip", mimeType: "application/zip", size: 77, contentID: nil)])
    }

    func testAttachmentData() async throws {
        let bytes = Data([0, 1, 2, 250, 251, 252, 253, 254, 255])
        let server = GmailFakeServer { call, _ in
            if call.path == "/messages/m1/attachments/ATT" { return .json(["size": 9, "data": GmailMIME.base64URLEncode(bytes)]) }
            if call.path == "/messages/m1/attachments/OLD" { return .error(400, "Invalid attachment token") }
            return .json(["id": "m1", "payload": ["mimeType": "multipart/mixed", "parts": [
                ["partId": "0", "mimeType": "text/plain", "filename": "n.txt", "body": ["size": 5, "data": GmailFixtures.b64("notes")]],
                ["partId": "1", "mimeType": "application/zip", "filename": "a.zip", "body": ["attachmentId": "ATT", "size": 9]],
            ]]])
        }
        let provider = GmailFixtures.provider(server)
        let info = AttachmentInfo(id: "ATT", filename: "a.zip", mimeType: "application/zip", size: 9)
        let direct = try await provider.attachmentData(messageID: "m1", attachment: info)
        XCTAssertEqual(direct, bytes)
        XCTAssertEqual(server.calls.count, 1)

        var stale = info
        stale.id = "OLD"
        let recovered = try await provider.attachmentData(messageID: "m1", attachment: stale)
        XCTAssertEqual(recovered, bytes)

        let inline = AttachmentInfo(id: "part:0", filename: "n.txt", mimeType: "text/plain", size: 5)
        let inlineData = try await provider.attachmentData(messageID: "m1", attachment: inline)
        XCTAssertEqual(inlineData, Data("notes".utf8))
    }

    // MARK: Actions

    private func actionServer(labels: [String: [String]]) -> GmailFakeServer {
        GmailFakeServer { call, _ in
            guard call.method == "GET" else { return call.path.hasSuffix("batchModify") ? .empty : .json(["id": "x"]) }
            let id = String(call.path.dropFirst("/messages/".count))
            guard let found = labels[id] else { return .error(404, "Requested entity was not found.") }
            return .json(["id": id, "threadId": "t", "labelIds": found])
        }
    }

    func testMarkReadAndStarUseBatchModify() async throws {
        let server = actionServer(labels: [:])
        let provider = GmailFixtures.provider(server)
        try await provider.apply(.markRead(true), to: ["a", "b"])
        try await provider.apply(.markRead(false), to: ["a"])
        try await provider.apply(.star(true), to: ["a"])
        try await provider.apply(.star(false), to: ["a"])
        XCTAssertEqual(server.apiCalls, Array(repeating: "POST /messages/batchModify", count: 4))
        let bodies = server.calls.map(\.json)
        XCTAssertEqual(bodies[0]["ids"] as? [String], ["a", "b"])
        XCTAssertEqual(bodies[0]["removeLabelIds"] as? [String], ["UNREAD"])
        XCTAssertNil(bodies[0]["addLabelIds"])
        XCTAssertEqual(bodies[1]["addLabelIds"] as? [String], ["UNREAD"])
        XCTAssertEqual(bodies[2]["addLabelIds"] as? [String], ["STARRED"])
        XCTAssertEqual(bodies[3]["removeLabelIds"] as? [String], ["STARRED"])
    }

    func testMoveToTrashUsesTrashEndpoint() async throws {
        let server = actionServer(labels: [:])
        try await GmailFixtures.provider(server).apply(.move(.trash), to: ["a", "b"])
        XCTAssertEqual(Set(server.apiCalls), ["POST /messages/a/trash", "POST /messages/b/trash"])
        XCTAssertEqual(server.calls.count, 2)
    }

    func testArchiveFromInboxIsOneBatchModify() async throws {
        let server = actionServer(labels: ["a": ["INBOX"], "b": ["INBOX", "UNREAD"]])
        try await GmailFixtures.provider(server).apply(.move(.archive), to: ["a", "b", "missing"])
        let posts = server.calls.filter { $0.method == "POST" }
        XCTAssertEqual(posts.map(\.path), ["/messages/batchModify"])
        XCTAssertEqual(posts[0].json["ids"] as? [String], ["a", "b"])
        XCTAssertEqual(posts[0].json["removeLabelIds"] as? [String], ["INBOX"])
        XCTAssertNil(posts[0].json["addLabelIds"])
        XCTAssertEqual(server.calls.filter { $0.method == "GET" }.compactMap { $0.first("format") }, ["minimal", "minimal", "minimal"])
    }

    func testMoveToInboxLeavesTrashAndSpamProperly() async throws {
        let server = actionServer(labels: ["trashed": ["TRASH", "INBOX"], "spam": ["SPAM"], "archived": ["STARRED"]])
        try await GmailFixtures.provider(server).apply(.move(.inbox), to: ["trashed", "spam", "archived"])
        let posts = server.calls.filter { $0.method == "POST" }
        XCTAssertEqual(posts.map(\.path), ["/messages/trashed/untrash", "/messages/spam/modify", "/messages/batchModify"])
        XCTAssertEqual(posts[1].json["addLabelIds"] as? [String], ["INBOX"])
        XCTAssertEqual(posts[1].json["removeLabelIds"] as? [String], ["SPAM"])
        XCTAssertEqual(posts[2].json["ids"] as? [String], ["trashed", "archived"])
        XCTAssertEqual(posts[2].json["addLabelIds"] as? [String], ["INBOX"])
        XCTAssertNil(posts[2].json["removeLabelIds"])
    }

    func testMoveToJunkUsesPerMessageModifyAndCacheFromSync() async throws {
        let server = GmailFakeServer { call, _ in
            if call.path == "/history" {
                return .json(["history": [["messagesAdded": [["message": ["id": "m1"]]]]], "historyId": "2"])
            }
            if call.method == "GET" { return .json(GmailFixtures.metadata(id: "m1", labels: ["TRASH"])) }
            return .json(["id": "m1"])
        }
        let provider = GmailFixtures.provider(server)
        _ = try await provider.sync(cursor: "h:1")
        let before = server.calls.count
        try await provider.apply(.move(.junk), to: ["m1"])
        let after = Array(server.calls.dropFirst(before))
        // Labels were learned during sync: no extra lookup.
        XCTAssertEqual(after.map { "\($0.method) \($0.path)" }, ["POST /messages/m1/untrash", "POST /messages/m1/modify"])
        XCTAssertEqual(after[1].json["addLabelIds"] as? [String], ["SPAM"])
        XCTAssertEqual(after[1].json["removeLabelIds"] as? [String], ["INBOX"])

        // The cache followed the move: archiving now needs no untrash, but does leave Spam.
        try await provider.apply(.move(.archive), to: ["m1"])
        let last = server.calls.last!
        XCTAssertEqual(last.path, "/messages/m1/modify")
        XCTAssertEqual(last.json["removeLabelIds"] as? [String], ["INBOX", "SPAM"])
        XCTAssertEqual(server.calls.count, before + 3)
    }

    func testUnsupportedActions() async {
        let server = actionServer(labels: [:])
        let provider = GmailFixtures.provider(server)
        await XCTAssertThrowsMailError(.unsupported("Gmail empties Trash itself after 30 days.")) {
            try await provider.apply(.deleteForever, to: ["a"])
        }
        await XCTAssertThrowsMailError(.unsupported("Gmail does not allow moving messages to Sent.")) {
            try await provider.apply(.move(.sent), to: ["a"])
        }
        XCTAssertTrue(server.calls.isEmpty)
    }

    // MARK: Sending

    func testSendPostsBase64URLMessageWithThread() async throws {
        let server = GmailFakeServer { _, _ in .json(["id": "sent1", "threadId": "thread-9", "labelIds": ["SENT"]]) }
        let message = OutgoingMessage(accountID: "acct-1", from: EmailAddress(name: "Me", email: "me@example.com"),
                                      to: [EmailAddress(email: "ann@example.com")], bcc: [EmailAddress(email: "hidden@example.com")],
                                      subject: "Re: Größe?", text: "ok ✓", threadID: "thread-9",
                                      inReplyToHeader: "<orig@x>", referencesHeader: "<root@x> <orig@x>")
        try await GmailFixtures.provider(server).send(message)
        XCTAssertEqual(server.apiCalls, ["POST /messages/send"])
        let json = server.calls[0].json
        XCTAssertEqual(json["threadId"] as? String, "thread-9")
        let rawField = try XCTUnwrap(json["raw"] as? String)
        XCTAssertNil(rawField.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
        let raw = String(decoding: try XCTUnwrap(GmailMIME.base64URLDecode(rawField)), as: UTF8.self)
        XCTAssertTrue(raw.contains("From: Me <me@example.com>\r\n"))
        XCTAssertTrue(raw.contains("To: ann@example.com\r\n"))
        XCTAssertTrue(raw.contains("Bcc: hidden@example.com\r\n"))
        XCTAssertTrue(raw.contains("In-Reply-To: <orig@x>\r\n"))
        XCTAssertTrue(raw.contains("References: <root@x> <orig@x>\r\n"))
        XCTAssertTrue(raw.contains("Subject: =?UTF-8?B?"))
        XCTAssertTrue(raw.hasSuffix("\r\n\r\nok =E2=9C=93"))

        var fresh = message
        fresh.threadID = nil
        try await GmailFixtures.provider(server).send(fresh)
        XCTAssertNil(server.calls[1].json["threadId"])
    }

    /// `messages/send` has no idempotency key: after a 5xx the mail may
    /// already be on its way, so the client must not send it again.
    func testSendIsNotRetriedOnAServerError() async {
        let server = GmailFakeServer { _, _ in .error(503, "Backend Error") }
        let message = OutgoingMessage(accountID: "acct-1", from: EmailAddress(email: "me@example.com"),
                                      to: [EmailAddress(email: "ann@example.com")], subject: "Hi", text: "ok")
        let provider = GmailFixtures.provider(server)
        await XCTAssertThrowsMailError(.http(status: 503, message: "Backend Error")) {
            try await provider.send(message)
        }
        XCTAssertEqual(server.apiCalls, ["POST /messages/send"])
    }

    /// A 429 (or a rate-limit 403) is a refusal — nothing was sent — and a
    /// 401 only means the token aged out. Both are still retried.
    func testSendIsStillRetriedWhenTheRequestWasRefused() async throws {
        let message = OutgoingMessage(accountID: "acct-1", from: EmailAddress(email: "me@example.com"),
                                      to: [EmailAddress(email: "ann@example.com")], subject: "Hi", text: "ok")
        let limited = GmailFakeServer { call, earlier in
            if call.path == "/token" { return .json(["access_token": "access-2", "expires_in": 3600]) }
            switch earlier {
            case 0: return .error(429, "Too many requests")
            case 1: return .error(403, "User-rate limit exceeded.", reason: "userRateLimitExceeded")
            case 2: return .error(401, "Invalid Credentials")
            default: return .json(["id": "sent1"])
            }
        }
        try await GmailFixtures.provider(limited).send(message)
        XCTAssertEqual(limited.apiCalls, Array(repeating: "POST /messages/send", count: 4))

        // A refusal followed by a server error: the retry stops there.
        let mixed = GmailFakeServer { _, earlier in
            earlier == 0 ? .error(429, "Too many requests") : .error(500, "Internal error")
        }
        let provider = GmailFixtures.provider(mixed)
        await XCTAssertThrowsMailError(.http(status: 500, message: "Internal error")) {
            try await provider.send(message)
        }
        XCTAssertEqual(mixed.apiCalls.count, 2)
    }

    func testSendAddressesDefaultFirstAndFallbackOn403() async throws {
        let server = GmailFakeServer { _, _ in
            .json(["sendAs": [
                ["sendAsEmail": "me@example.com", "displayName": "", "isPrimary": true, "isDefault": false],
                ["sendAsEmail": "pending@example.com", "displayName": "Pending", "verificationStatus": "pending"],
                ["sendAsEmail": "work@example.org", "displayName": "Me at Work", "isDefault": true, "verificationStatus": "accepted"],
                ["sendAsEmail": "alias@example.com", "verificationStatus": "accepted"],
            ]])
        }
        let addresses = try await GmailFixtures.provider(server).sendAddresses()
        XCTAssertEqual(server.apiCalls, ["GET /settings/sendAs"])
        XCTAssertEqual(addresses, [
            EmailAddress(name: "Me at Work", email: "work@example.org"),
            EmailAddress(name: "Me Myself", email: "me@example.com"),
            EmailAddress(email: "alias@example.com"),
        ])

        let forbidden = GmailFakeServer { _, _ in .error(403, "Insufficient Permission", reason: "insufficientPermissions") }
        let fallback = try await GmailFixtures.provider(forbidden).sendAddresses()
        XCTAssertEqual(fallback, [EmailAddress(name: "Me Myself", email: "me@example.com")])
    }

    // MARK: Labels

    func testLabelsKeepsUserLabelsOnlyWithColourAndNestedNames() async throws {
        let server = GmailFakeServer { _, _ in
            .json(["labels": [
                ["id": "INBOX", "name": "INBOX", "type": "system"],
                ["id": "CATEGORY_SOCIAL", "name": "CATEGORY_SOCIAL", "type": "system"],
                ["id": "Label_2", "name": "Work/Clients", "type": "user",
                 "color": ["backgroundColor": "#16a765", "textColor": "#ffffff"]],
                ["id": "Label_1", "name": "Work", "type": "user", "messageListVisibility": "show"],
                ["id": "Label_3", "name": "archive-me", "type": "user", "color": ["textColor": "#000000"]],
            ]])
        }
        let labels = try await GmailFixtures.provider(server).labels()
        XCTAssertEqual(server.apiCalls, ["GET /labels"])
        XCTAssertEqual(labels, [
            MailLabel(accountID: "acct-1", labelID: "Label_3", name: "archive-me", colorHex: nil),
            MailLabel(accountID: "acct-1", labelID: "Label_1", name: "Work", colorHex: nil),
            MailLabel(accountID: "acct-1", labelID: "Label_2", name: "Work/Clients", colorHex: "#16A765"),
        ])
    }

    func testSummaryLabelsAreTheUserLabelIDs() {
        let message = GmailFixtures.decode(GmailMessage.self, GmailFixtures.metadata(
            id: "m1", labels: ["INBOX", "Label_7", "UNREAD", "IMPORTANT", "CATEGORY_UPDATES", "STARRED", "Label_12", "SENT"]))
        let summary = GmailMapping.summary(from: message, account: GmailFixtures.account)
        XCTAssertEqual(summary.labels, ["Label_7", "Label_12"])
        XCTAssertEqual(summary.folder, .inbox)
        XCTAssertTrue(summary.isStarred)
        XCTAssertEqual(GmailMapping.userLabelIDs(["DRAFT", "TRASH", "SPAM", "CHAT", "CATEGORY_PERSONAL"]), [])
    }

    func testMessagesForALabelListsByLabelIDAndPages() async throws {
        let server = GmailFakeServer { call, _ in
            if call.path == "/messages" {
                if call.first("pageToken") == nil {
                    return .json(["messages": [["id": "a"], ["id": "b"]], "nextPageToken": "p2"])
                }
                return .json(["messages": [["id": "c"], ["id": "gone"]]])
            }
            if call.path == "/messages/gone" { return .error(404, "Requested entity was not found.") }
            let id = String(call.path.dropFirst("/messages/".count))
            return .json(GmailFixtures.metadata(id: id, labels: ["Label_1", "INBOX"]))
        }
        let provider = GmailFixtures.provider(server)
        let found = try await provider.messages(labelID: "Label_1", limit: 50)
        XCTAssertEqual(found.map(\.ref.id), ["a", "b", "c"])
        XCTAssertEqual(found.map(\.labels), [["Label_1"], ["Label_1"], ["Label_1"]])
        let lists = server.calls.filter { $0.path == "/messages" }
        XCTAssertEqual(lists.count, 2)
        XCTAssertEqual(lists[0].query["labelIds"], ["Label_1"])
        XCTAssertEqual(lists[0].first("maxResults"), "50")
        // Spam and Trash stay out of a label view.
        XCTAssertNil(lists[0].first("includeSpamTrash"))
        XCTAssertNil(lists[0].first("q"))
        XCTAssertEqual(lists[1].first("pageToken"), "p2")
        XCTAssertEqual(lists[1].first("maxResults"), "48")
        XCTAssertEqual(server.calls.first { $0.path == "/messages/a" }?.first("format"), "metadata")
    }

    func testMessagesForALabelStopsAtTheLimit() async throws {
        let server = GmailFakeServer { call, _ in
            if call.path == "/messages" {
                return .json(["messages": [["id": "a"], ["id": "b"], ["id": "c"]], "nextPageToken": "more"])
            }
            let id = String(call.path.dropFirst("/messages/".count))
            return .json(GmailFixtures.metadata(id: id, labels: ["Label_1"]))
        }
        let found = try await GmailFixtures.provider(server).messages(labelID: "Label_1", limit: 2)
        XCTAssertEqual(found.map(\.ref.id), ["a", "b"])
        XCTAssertEqual(server.calls.filter { $0.path == "/messages" }.count, 1)
        XCTAssertEqual(server.calls.count, 3)
    }

    func testAddAndRemoveLabelUseBatchModify() async throws {
        let server = actionServer(labels: [:])
        let provider = GmailFixtures.provider(server)
        try await provider.apply(.addLabel("Label_1"), to: ["a", "b"])
        try await provider.apply(.removeLabel("Label_1"), to: ["a"])
        XCTAssertEqual(server.apiCalls, ["POST /messages/batchModify", "POST /messages/batchModify"])
        let bodies = server.calls.map(\.json)
        XCTAssertEqual(bodies[0]["ids"] as? [String], ["a", "b"])
        XCTAssertEqual(bodies[0]["addLabelIds"] as? [String], ["Label_1"])
        XCTAssertNil(bodies[0]["removeLabelIds"])
        XCTAssertEqual(bodies[1]["ids"] as? [String], ["a"])
        XCTAssertEqual(bodies[1]["removeLabelIds"] as? [String], ["Label_1"])
        XCTAssertNil(bodies[1]["addLabelIds"])
    }

    func testCreateLabelPostsVisibleLabel() async throws {
        let server = GmailFakeServer { _, _ in
            .json(["id": "Label_42", "name": "Travel/2027", "type": "user",
                   "labelListVisibility": "labelShow", "messageListVisibility": "show"])
        }
        let label = try await GmailFixtures.provider(server).createLabel(name: " Travel/2027 ")
        XCTAssertEqual(server.apiCalls, ["POST /labels"])
        let body = server.calls[0].json
        XCTAssertEqual(body["name"] as? String, "Travel/2027")
        XCTAssertEqual(body["labelListVisibility"] as? String, "labelShow")
        XCTAssertEqual(body["messageListVisibility"] as? String, "show")
        XCTAssertEqual(body.count, 3)
        XCTAssertEqual(label, MailLabel(accountID: "acct-1", labelID: "Label_42", name: "Travel/2027", colorHex: nil))
    }
}
