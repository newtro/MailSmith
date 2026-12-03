import XCTest
@testable import MailSmith

final class UISupportTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        return calendar
    }
    private let locale = Locale(identifier: "en_US")

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func relative(_ date: Date, now: Date) -> String {
        RelativeDate.string(for: date, now: now, calendar: calendar, locale: locale)
            .replacingOccurrences(of: "\u{202F}", with: " ")
    }

    // MARK: Relative dates

    func testTodayShowsTheTime() {
        let now = date(2026, 12, 3, 16, 30)
        XCTAssertEqual(relative(date(2026, 12, 3, 9, 5), now: now), "9:05 AM")
        XCTAssertEqual(relative(date(2026, 12, 3, 0, 0), now: now), "12:00 AM")
    }

    func testYesterdayIsNamedEvenMinutesAgo() {
        XCTAssertEqual(relative(date(2026, 12, 2, 23, 59), now: date(2026, 12, 3, 0, 1)), "Yesterday")
    }

    func testThisWeekShowsTheWeekday() {
        let now = date(2026, 12, 3)   // a Thursday
        XCTAssertEqual(relative(date(2026, 12, 1), now: now), "Tuesday")
        XCTAssertEqual(relative(date(2026, 11, 27), now: now), "Friday")
    }

    func testOlderThisYearShowsMonthAndDay() {
        let now = date(2026, 12, 3)
        XCTAssertEqual(relative(date(2026, 11, 26), now: now), "Nov 26")
        XCTAssertEqual(relative(date(2026, 1, 9), now: now), "Jan 9")
    }

    func testPreviousYearsShowAShortDate() {
        XCTAssertEqual(relative(date(2025, 12, 31), now: date(2026, 12, 3)), "12/31/25")
    }

    func testAWeekAgoAcrossNewYearUsesTheShortDate() {
        XCTAssertEqual(relative(date(2025, 12, 20), now: date(2026, 1, 2)), "12/20/25")
        XCTAssertEqual(relative(date(2025, 12, 30), now: date(2026, 1, 2)), "Tuesday")
    }

    func testAFutureDateDoesNotPretendToBeToday() {
        XCTAssertEqual(relative(date(2026, 12, 5, 9, 0), now: date(2026, 12, 3)), "Dec 5")
    }

    func testDayBoundariesFollowTheCalendarsTimeZone() {
        // 05:30 UTC on Dec 3 is still Dec 2 in Chicago.
        let instant = Date(timeIntervalSince1970: 1_796_275_800)
        XCTAssertEqual(relative(instant, now: date(2026, 12, 3, 8, 0)), "Yesterday")
    }

    // MARK: Colours

    func testHexColours() {
        let blue = HexColor.components("#3B82F6")
        XCTAssertEqual(blue?.red ?? 0, 0x3B / 255.0, accuracy: 0.0001)
        XCTAssertEqual(blue?.green ?? 0, 0x82 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(blue?.blue ?? 0, 0xF6 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(HexColor.components("fff")?.red, 1)
        XCTAssertNil(HexColor.components("#12345"))
        XCTAssertNil(HexColor.components("#GGGGGG"))
        XCTAssertNil(HexColor.components(""))
    }

    // MARK: Selection and actions

    private func summary(_ id: String, account: String = "remail", folder: FolderRole = .inbox,
                         read: Bool = true, starred: Bool = false) -> MessageSummary {
        MessageSummary(ref: MessageRef(accountID: account, id: id), threadID: id, folder: folder,
                       from: EmailAddress(email: "x@example.com"), to: [], subject: "s", snippet: "",
                       date: Date(timeIntervalSince1970: 1_000), isRead: read, isStarred: starred,
                       hasAttachments: false)
    }

    private func row(_ id: String, account: String = "remail", folder: FolderRole = .inbox) -> ThreadRow {
        ThreadRow(accountID: account, threadID: id, messages: [summary(id, account: account, folder: folder)])
    }

    @MainActor
    func testOnlyRemailDraftsCanBeDeletedForever() async throws {
        let store = try MailStore(path: nil)
        try await store.saveAccount(Account(id: "remail", kind: .remail, email: "r@example.com"))
        try await store.saveAccount(Account(id: "gmail", kind: .gmail, email: "g@example.com"))
        let model = AppModel(store: store, ai: UITestEngine(), makeProvider: { UITestProvider(account: $0) })
        await model.addAccount(Account(id: "remail", kind: .remail, email: "r@example.com"))
        await model.addAccount(Account(id: "gmail", kind: .gmail, email: "g@example.com"))

        let ui = UIState()
        let rows = [row("d1", folder: .drafts), row("t1", folder: .trash), row("i1"),
                    row("d2", account: "gmail", folder: .drafts), row("t2", account: "gmail", folder: .trash)]
        XCTAssertEqual(ui.deletableDrafts(rows, model: model), [MessageRef(accountID: "remail", id: "d1")])
        XCTAssertTrue(ui.canDelete([row("i1")], model: model))
        XCTAssertFalse(ui.canDelete([row("t1", folder: .trash)], model: model))
    }

    func testMoveDestinationsExcludeSentAndDrafts() {
        XCTAssertFalse(MoveMenu.destinations.contains(.sent))
        XCTAssertFalse(MoveMenu.destinations.contains(.drafts))
        XCTAssertEqual(Set(MoveMenu.destinations), [.inbox, .archive, .junk, .trash])
    }
}

private struct UITestEngine: AIEngine {
    func status() async -> AIStatus { .unavailable("test") }
    func triage(_ inputs: [TriageInput]) async throws -> [MessageRef: Triage] { [:] }
    func draftReply(thread: [ThreadMessageText], sender: EmailAddress, instruction: String?) async throws -> String { "" }
}

private struct UITestProvider: MailProvider {
    let account: Account
    func sync(cursor: String?) async throws -> SyncDelta { SyncDelta() }
    func search(_ query: String, limit: Int) async throws -> [MessageSummary] { [] }
    func body(for messageID: String) async throws -> MessageBody { throw MailError.unsupported("test") }
    func attachmentData(messageID: String, attachment: AttachmentInfo) async throws -> Data { Data() }
    func apply(_ action: MessageAction, to messageIDs: [String]) async throws {}
    func send(_ message: OutgoingMessage) async throws {}
    func sendAddresses() async throws -> [EmailAddress] { [] }
}
