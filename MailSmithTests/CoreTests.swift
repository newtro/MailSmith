import XCTest
@testable import MailSmith

private func summary(_ id: String, account: String = "a1", thread: String? = nil, folder: FolderRole = .inbox,
                     read: Bool = false, starred: Bool = false, date: TimeInterval = 1_000,
                     subject: String = "Hello", from: String = "x@example.com") -> MessageSummary {
    MessageSummary(ref: MessageRef(accountID: account, id: id), threadID: thread ?? id, folder: folder,
                   from: EmailAddress(name: "X", email: from), to: [EmailAddress(email: "me@example.com")],
                   subject: subject, snippet: "snippet \(id)", date: Date(timeIntervalSince1970: date),
                   isRead: read, isStarred: starred, hasAttachments: false)
}

/// A scriptable in-memory provider.
final class FakeProvider: MailProvider, @unchecked Sendable {
    let account: Account
    private let lock = NSLock()
    private var _syncs: [Result<SyncDelta, Error>] = []
    private var _cursors: [String?] = []
    private var _applied: [(MessageAction, [String])] = []
    private var _sent: [OutgoingMessage] = []
    var applyError: Error?
    var searchHits: [MessageSummary] = []
    var bodies: [String: MessageBody] = [:]

    init(account: Account, syncs: [Result<SyncDelta, Error>] = []) {
        self.account = account
        _syncs = syncs
    }

    var cursors: [String?] { lock.withLock { _cursors } }
    var applied: [(MessageAction, [String])] { lock.withLock { _applied } }
    var sent: [OutgoingMessage] { lock.withLock { _sent } }

    func sync(cursor: String?) async throws -> SyncDelta {
        let next: Result<SyncDelta, Error> = lock.withLock {
            _cursors.append(cursor)
            return _syncs.isEmpty ? .success(SyncDelta(nextCursor: cursor)) : _syncs.removeFirst()
        }
        return try next.get()
    }
    func search(_ query: String, limit: Int) async throws -> [MessageSummary] { searchHits }
    func body(for messageID: String) async throws -> MessageBody {
        guard let body = bodies[messageID] else { throw MailError.http(status: 404, message: "gone") }
        return body
    }
    func attachmentData(messageID: String, attachment: AttachmentInfo) async throws -> Data { Data([1, 2, 3]) }
    func apply(_ action: MessageAction, to messageIDs: [String]) async throws {
        lock.withLock { _applied.append((action, messageIDs)) }
        if let applyError { throw applyError }
    }
    func send(_ message: OutgoingMessage) async throws { lock.withLock { _sent.append(message) } }
    func sendAddresses() async throws -> [EmailAddress] { [EmailAddress(email: account.email)] }
    var labelList: [MailLabel] = []
    var labelMessages: [String: [MessageSummary]] = [:]
    func labels() async throws -> [MailLabel] { labelList }
    func messages(labelID: String, limit: Int) async throws -> [MessageSummary] { labelMessages[labelID] ?? [] }
    func createLabel(name: String) async throws -> MailLabel {
        let label = MailLabel(accountID: account.id, labelID: "new-" + name, name: name)
        labelList.append(label)
        return label
    }
}

struct FakeAI: AIEngine {
    var result: @Sendable ([TriageInput]) -> [MessageRef: Triage] = { _ in [:] }
    func status() async -> AIStatus { .ready("fake") }
    func triage(_ inputs: [TriageInput]) async throws -> [MessageRef: Triage] { result(inputs) }
    func draftReply(thread: [ThreadMessageText], sender: EmailAddress, instruction: String?) async throws -> String {
        "draft for \(thread.count) as \(sender.email)"
    }
}

final class EmailAddressTests: XCTestCase {
    func testParseForms() {
        XCTAssertEqual(EmailAddress.parse("a@b.c"), EmailAddress(email: "a@b.c"))
        XCTAssertEqual(EmailAddress.parse("Ann Lee <ann@b.c>"), EmailAddress(name: "Ann Lee", email: "ann@b.c"))
        XCTAssertEqual(EmailAddress.parse("\"Lee, Ann\" <ann@b.c>"), EmailAddress(name: "Lee, Ann", email: "ann@b.c"))
        XCTAssertNil(EmailAddress.parse("not an address"))
        XCTAssertNil(EmailAddress.parse("   "))
    }

    func testParseListKeepsQuotedCommas() {
        let list = EmailAddress.parseList("\"Lee, Ann\" <ann@b.c>, bob@b.c; Carl <carl@b.c>")
        XCTAssertEqual(list.map(\.email), ["ann@b.c", "bob@b.c", "carl@b.c"])
        XCTAssertEqual(list[0].name, "Lee, Ann")
    }
}

final class HTMLTextTests: XCTestCase {
    func testPlainStripsMarkupAndScripts() {
        let html = "<html><head><style>p{color:red}</style></head><body><p>Hi&nbsp;there &amp; welcome</p><script>alert(1)</script><div>Line&#8217;s end<br>next</div></body></html>"
        XCTAssertEqual(HTMLText.plain(from: html), "Hi there & welcome\nLine’s end\nnext")
    }

    func testBareAngleBracketsStayText() {
        XCTAssertEqual(HTMLText.plain(from: "<p>I <3 this, 1 < 2</p><P>Next</P>"), "I <3 this, 1 < 2\nNext")
    }

    func testHostileUnclosedMarkupIsLinear() {
        let scripts = String(repeating: "<script>x", count: 100_000)
        let comments = String(repeating: "<!-- x", count: 100_000)
        let start = Date()
        XCTAssertEqual(HTMLText.plain(from: "before" + scripts), "before")
        XCTAssertEqual(HTMLText.plain(from: "before" + comments), "before")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testBareAmpersandsAreLinear() {
        let text = String(repeating: "x=1&y=2 ", count: 100_000)
        let start = Date()
        XCTAssertEqual(HTMLText.decodeEntities(text), text)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testUnclosedHeadKeepsTheBody() {
        XCTAssertEqual(HTMLText.plain(from: "<html><head><meta charset=utf-8><body><p>Hello</p>"), "Hello")
    }

    func testUnknownEntityIsLeftAlone() {
        XCTAssertEqual(HTMLText.decodeEntities("AT&T &bogus; &#x41;"), "AT&T &bogus; A")
    }
}

final class MailStoreTests: XCTestCase {
    func testAccountsRoundTripAndKeepOrder() async throws {
        let store = try MailStore()
        let a = Account(id: "a1", kind: .gmail, email: "a@gmail.com")
        let b = Account(id: "b1", kind: .remail, email: "b@remail.foo", serverURL: URL(string: "https://mail.remail.foo"))
        try await store.saveAccount(a)
        try await store.saveAccount(b)
        var renamed = a
        renamed.displayName = "Renamed"
        try await store.saveAccount(renamed)
        let loaded = try await store.accounts()
        XCTAssertEqual(loaded, [renamed, b])
    }

    func testApplyUpsertsRemovesAndAdvancesCursor() async throws {
        let store = try MailStore()
        try await store.apply(SyncDelta(upserts: [summary("m1"), summary("m2", date: 2_000)], nextCursor: "c1"), accountID: "a1")
        let first = try await store.messages(folder: .inbox, accountID: nil)
        XCTAssertEqual(first.map(\.ref.id), ["m2", "m1"])
        let cursor1 = try await store.cursor(accountID: "a1")
        XCTAssertEqual(cursor1, "c1")

        try await store.apply(SyncDelta(upserts: [summary("m2", folder: .archive, read: true, date: 2_000)],
                                        removedIDs: ["m1"], nextCursor: "c2"), accountID: "a1")
        let inbox = try await store.messages(folder: .inbox, accountID: nil)
        let archive = try await store.messages(folder: .archive, accountID: "a1")
        XCTAssertTrue(inbox.isEmpty)
        XCTAssertEqual(archive.map(\.ref.id), ["m2"])
        XCTAssertTrue(archive[0].isRead)
        let cursor2 = try await store.cursor(accountID: "a1")
        XCTAssertEqual(cursor2, "c2")
    }

    func testSameMessageIDInTwoAccountsStaysSeparate() async throws {
        let store = try MailStore()
        try await store.upsert([summary("m1", account: "a1"), summary("m1", account: "a2", read: true)])
        let counts = try await store.unreadInboxCounts()
        XCTAssertEqual(counts, ["a1": 1])
        let scoped = try await store.messages(folder: .inbox, accountID: "a2")
        XCTAssertEqual(scoped.count, 1)
    }

    func testDeleteAccountDropsItsMailOnly() async throws {
        let store = try MailStore()
        try await store.saveAccount(Account(id: "a1", kind: .gmail, email: "a@gmail.com"))
        try await store.apply(SyncDelta(upserts: [summary("m1", account: "a1")], nextCursor: "c"), accountID: "a1")
        try await store.upsert([summary("m9", account: "a2")])
        try await store.saveTriage([MessageRef(accountID: "a1", id: "m1"): Triage(category: .fyi, summary: "s")])
        try await store.deleteAccount(id: "a1")
        let left = try await store.messages(folder: .inbox, accountID: nil)
        XCTAssertEqual(left.map(\.ref.accountID), ["a2"])
        let cursor = try await store.cursor(accountID: "a1")
        XCTAssertNil(cursor)
        let triage = try await store.triage()
        XCTAssertTrue(triage.isEmpty)
    }

    func testSearchLocalEscapesWildcards() async throws {
        let store = try MailStore()
        try await store.upsert([summary("m1", subject: "100% done"), summary("m2", subject: "1000 done")])
        let hits = try await store.searchLocal("100%", accountID: nil)
        XCTAssertEqual(hits.map(\.ref.id), ["m1"])
    }

    func testBodyAndTriageRoundTrip() async throws {
        let store = try MailStore()
        let ref = MessageRef(accountID: "a1", id: "m1")
        try await store.saveBody(MessageBody(ref: ref, html: "<p>x</p>", text: nil,
                                             attachments: [AttachmentInfo(id: "att", filename: "f.pdf", mimeType: "application/pdf", size: 3)]))
        let body = try await store.body(ref)
        XCTAssertEqual(body?.attachments.first?.filename, "f.pdf")
        try await store.saveTriage([ref: Triage(category: .needsReply, summary: "Asks for a date")])
        let triage = try await store.triage()
        XCTAssertEqual(triage[ref]?.category, .needsReply)
    }
}

@MainActor
final class AppModelTests: XCTestCase {
    private func makeModel(_ provider: FakeProvider, ai: AIEngine = FakeAI()) async throws -> AppModel {
        let store = try MailStore()
        try await store.saveAccount(provider.account)
        return AppModel(store: store, ai: ai, makeProvider: { _ in provider })
    }

    private func waitUntil(_ what: String, _ condition: @escaping () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(what)")
    }

    func testSyncPagesUntilDoneAndGroupsThreads() async throws {
        let account = Account(id: "a1", kind: .gmail, email: "a@gmail.com")
        let provider = FakeProvider(account: account, syncs: [
            .success(SyncDelta(upserts: [summary("m1", thread: "t1", date: 1), summary("m2", thread: "t1", date: 2)],
                               nextCursor: "c1", hasMore: true)),
            .success(SyncDelta(upserts: [summary("m3", thread: "t2", date: 3)], nextCursor: "c2")),
        ])
        let model = try await makeModel(provider)
        await model.start()
        try await waitUntil("sync") { !model.isSyncing && model.threads.count == 2 }
        XCTAssertEqual(provider.cursors, [nil, "c1"])
        XCTAssertEqual(model.threads.map(\.threadID), ["t2", "t1"])
        XCTAssertEqual(model.threads[1].messages.map(\.ref.id), ["m2", "m1"])
        XCTAssertEqual(model.unreadCounts, ["a1": 3])
    }

    func testCursorExpiredClearsAndRestartsOnce() async throws {
        let account = Account(id: "a1", kind: .gmail, email: "a@gmail.com")
        let provider = FakeProvider(account: account, syncs: [
            .failure(MailError.cursorExpired),
            .success(SyncDelta(upserts: [summary("fresh")], nextCursor: "new")),
        ])
        let model = try await makeModel(provider)
        try await model.store.apply(SyncDelta(upserts: [summary("stale")], nextCursor: "old"), accountID: "a1")
        await model.start()
        try await waitUntil("resync") { !model.isSyncing && model.threads.map(\.threadID) == ["fresh"] }
        XCTAssertEqual(provider.cursors, ["old", nil])
        XCTAssertNil(model.errorMessage)
    }

    func testAuthRequiredFlagsTheAccount() async throws {
        let account = Account(id: "a1", kind: .gmail, email: "a@gmail.com")
        let provider = FakeProvider(account: account, syncs: [.failure(MailError.authRequired("a@gmail.com"))])
        let model = try await makeModel(provider)
        await model.start()
        try await waitUntil("auth flag") { model.accountsNeedingSignIn == ["a1"] }
        XCTAssertNil(model.errorMessage)
    }

    func testPerformIsOptimisticAndCallsProvider() async throws {
        let account = Account(id: "a1", kind: .gmail, email: "a@gmail.com")
        let provider = FakeProvider(account: account, syncs: [.success(SyncDelta(upserts: [summary("m1")], nextCursor: "c"))])
        let model = try await makeModel(provider)
        await model.start()
        try await waitUntil("sync") { model.threads.count == 1 && !model.isSyncing }
        await model.perform(.move(.archive), on: [MessageRef(accountID: "a1", id: "m1")])
        XCTAssertTrue(model.threads.isEmpty)
        XCTAssertEqual(provider.applied.count, 1)
        XCTAssertEqual(provider.applied[0].0, .move(.archive))
        XCTAssertEqual(provider.applied[0].1, ["m1"])
        model.folder = .archive
        try await waitUntil("archive list") { model.threads.count == 1 }
    }

    func testFailedActionIsUndoneLocally() async throws {
        let account = Account(id: "a1", kind: .gmail, email: "a@gmail.com")
        let provider = FakeProvider(account: account, syncs: [.success(SyncDelta(upserts: [summary("m1")], nextCursor: "c"))])
        provider.applyError = MailError.http(status: 503, message: "down")
        let model = try await makeModel(provider)
        await model.start()
        try await waitUntil("sync") { model.threads.count == 1 && !model.isSyncing }
        await model.perform(.move(.trash), on: [MessageRef(accountID: "a1", id: "m1")])
        XCTAssertEqual(model.threads.map(\.threadID), ["m1"])
        XCTAssertNotNil(model.errorMessage)
        let stored = try await model.store.message(MessageRef(accountID: "a1", id: "m1"))
        XCTAssertEqual(stored?.folder, .inbox)
    }

    func testRefreshDuringSyncRunsAgain() async throws {
        let account = Account(id: "a1", kind: .gmail, email: "a@gmail.com")
        let provider = FakeProvider(account: account, syncs: [.success(SyncDelta(upserts: [summary("m1")], nextCursor: "c1"))])
        let model = try await makeModel(provider)
        await model.start()
        model.refresh()
        try await waitUntil("second pass") { provider.cursors.count >= 2 && !model.isSyncing }
        XCTAssertEqual(Array(provider.cursors.prefix(2)), [nil, "c1"])
    }

    func testLabelViewFollowsTheServerAndLabelActionsAreOptimistic() async throws {
        let account = Account(id: "a1", kind: .remail, email: "a@remail.foo")
        var kept = summary("m1", date: 1); kept.labels = ["L1"]
        var dropped = summary("m2", folder: .archive, date: 2); dropped.labels = ["L1"]
        var trashed = summary("m3", folder: .trash, date: 3); trashed.labels = ["L1"]
        let provider = FakeProvider(account: account, syncs: [
            .success(SyncDelta(upserts: [kept, dropped, trashed, summary("m4", date: 4)], nextCursor: "c")),
        ])
        let label = MailLabel(accountID: "a1", labelID: "L1", name: "Receipts", colorHex: "#22c55e")
        provider.labelList = [label]
        provider.labelMessages["L1"] = [kept]   // m2 lost the label on another device
        let model = try await makeModel(provider)
        await model.start()
        try await waitUntil("labels") { model.labels == [label] && !model.isSyncing }

        model.labelFilter = label
        try await waitUntil("label view") { model.threads.map(\.threadID) == ["m1"] }
        let m2 = try await model.store.message(MessageRef(accountID: "a1", id: "m2"))
        XCTAssertEqual(m2?.labels, [])

        await model.perform(.addLabel("L1"), on: [MessageRef(accountID: "a1", id: "m4")])
        XCTAssertEqual(model.threads.map(\.threadID), ["m4", "m1"])
        await model.perform(.removeLabel("L1"), on: [MessageRef(accountID: "a1", id: "m1")])
        XCTAssertEqual(model.threads.map(\.threadID), ["m4"])
        XCTAssertEqual(provider.applied.map(\.0), [.addLabel("L1"), .removeLabel("L1")])

        provider.applyError = MailError.http(status: 500, message: "no")
        await model.perform(.removeLabel("L1"), on: [MessageRef(accountID: "a1", id: "m4")])
        XCTAssertEqual(model.threads.map(\.threadID), ["m4"])
    }

    func testCategoryFilterAndTriage() async throws {
        let account = Account(id: "a1", kind: .gmail, email: "a@gmail.com")
        let provider = FakeProvider(account: account, syncs: [
            .success(SyncDelta(upserts: [summary("m1", date: 1), summary("m2", date: 2)], nextCursor: "c")),
        ])
        let ai = FakeAI(result: { inputs in
            var out: [MessageRef: Triage] = [:]
            for input in inputs where input.ref.id == "m1" { out[input.ref] = Triage(category: .needsReply, summary: "Reply") }
            // An id the app never asked about must be ignored.
            out[MessageRef(accountID: "a1", id: "invented")] = Triage(category: .noise, summary: "x")
            return out
        })
        let model = try await makeModel(provider, ai: ai)
        await model.start()
        try await waitUntil("sync") { model.threads.count == 2 && !model.isSyncing }
        model.runTriage()
        try await waitUntil("triage") { !model.isTriaging && model.threads.contains { $0.triage != nil } }
        model.categoryFilter = .needsReply
        try await waitUntil("filter") { model.threads.map(\.threadID) == ["m1"] }
        let stored = try await model.store.triage()
        XCTAssertEqual(Array(stored.keys), [MessageRef(accountID: "a1", id: "m1")])
    }

    func testLoadThreadFetchesAndCachesBodies() async throws {
        let account = Account(id: "a1", kind: .gmail, email: "a@gmail.com")
        let provider = FakeProvider(account: account, syncs: [
            .success(SyncDelta(upserts: [summary("m1", thread: "t", date: 1), summary("m2", thread: "t", date: 2)], nextCursor: "c")),
        ])
        provider.bodies["m1"] = MessageBody(ref: MessageRef(accountID: "a1", id: "m1"), html: nil, text: "one")
        let model = try await makeModel(provider)
        await model.start()
        try await waitUntil("sync") { model.threads.count == 1 && !model.isSyncing }
        let thread = await model.loadThread(accountID: "a1", threadID: "t")
        XCTAssertEqual(thread.map(\.summary.ref.id), ["m1", "m2"])
        XCTAssertEqual(thread[0].body?.text, "one")
        XCTAssertNotNil(thread[1].loadError)
        let cached = try await model.store.body(MessageRef(accountID: "a1", id: "m1"))
        XCTAssertEqual(cached?.text, "one")
    }
}
