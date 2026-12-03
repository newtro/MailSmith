import XCTest
@testable import MailSmith

final class UILabelTests: XCTestCase {
    private func label(_ id: String, _ name: String? = nil, account: String = "a", color: String? = nil) -> MailLabel {
        MailLabel(accountID: account, labelID: id, name: name ?? id, colorHex: color)
    }

    private func message(_ id: String, account: String = "a", thread: String? = nil, folder: FolderRole = .inbox,
                         labels: [String] = []) -> MessageSummary {
        MessageSummary(ref: MessageRef(accountID: account, id: id), threadID: thread ?? id, folder: folder,
                       from: EmailAddress(email: "x@example.com"), to: [], subject: "s", snippet: "",
                       date: Date(timeIntervalSince1970: 1_000), isRead: true, isStarred: false,
                       hasAttachments: false, labels: labels)
    }

    private func row(_ id: String, account: String = "a", labels: [String] = []) -> ThreadRow {
        ThreadRow(accountID: account, threadID: id, messages: [message(id, account: account, labels: labels)])
    }

    // MARK: Nested names

    func testChildrenNestUnderALabelThatExists() {
        let nodes = LabelDisplay.tree([
            label("1", "Work"), label("2", "Work/Clients"), label("3", "Work/Clients/Acme"), label("4", "Home"),
        ])
        XCTAssertEqual(nodes.map(\.title), ["Work", "Clients", "Acme", "Home"])
        XCTAssertEqual(nodes.map(\.depth), [0, 1, 2, 0])
        XCTAssertEqual(nodes.map(\.label.labelID), ["1", "2", "3", "4"])
    }

    func testASlashWithoutAParentLabelIsJustAName() {
        let nodes = LabelDisplay.tree([label("1", "Bills/2026"), label("2", "A / B")])
        XCTAssertEqual(nodes.map(\.title), ["Bills/2026", "A / B"])
        XCTAssertEqual(nodes.map(\.depth), [0, 0])
    }

    func testChildrenFollowTheirParentWhateverTheProvidersOrder() {
        let nodes = LabelDisplay.tree([
            label("c", "Work/Clients"), label("h", "Home"), label("w", "Work"), label("a", "Work/Admin"),
        ])
        XCTAssertEqual(nodes.map(\.label.labelID), ["h", "w", "c", "a"])
        XCTAssertEqual(nodes.map(\.depth), [0, 0, 1, 1])
    }

    func testAMissingMiddleLevelNestsUnderTheNearestAncestor() {
        let nodes = LabelDisplay.tree([label("1", "Work"), label("2", "Work/Clients/Acme")])
        XCTAssertEqual(nodes.map(\.title), ["Work", "Clients/Acme"])
        XCTAssertEqual(nodes.map(\.depth), [0, 1])
    }

    func testOddNamesNeitherVanishNorRepeat() {
        let nodes = LabelDisplay.tree([
            label("1", "Work"), label("2", "Work"), label("3", "Work/"), label("4", "Work/Sub"), label("5", "/"),
        ])
        XCTAssertEqual(nodes.map(\.label.labelID).sorted(), ["1", "2", "3", "4", "5"])
        XCTAssertFalse(nodes.contains { $0.title.isEmpty })
        // Children attach to the first label of a duplicated name.
        XCTAssertEqual(nodes.map(\.label.labelID), ["1", "3", "4", "2", "5"])
        XCTAssertTrue(LabelDisplay.tree([]).isEmpty)
    }

    // MARK: Sidebar groups

    func testUnifiedScopeGroupsLabelsUnderEachAccountThatHasAny() {
        let accounts = [Account(id: "a", kind: .remail, email: "a@example.com"),
                        Account(id: "b", kind: .gmail, email: "b@example.com"),
                        Account(id: "c", kind: .gmail, email: "c@example.com")]
        let labels = [label("1", "One"), label("2", "Two", account: "c"), label("3", "Three")]
        let all = LabelDisplay.groups(labels: labels, accounts: accounts, scope: .all)
        XCTAssertEqual(all.map(\.account.id), ["a", "c"])
        XCTAssertEqual(all[0].nodes.map(\.title), ["One", "Three"])

        let one = LabelDisplay.groups(labels: labels, accounts: accounts, scope: .account("c"))
        XCTAssertEqual(one.map(\.account.id), ["c"])
        XCTAssertEqual(one[0].nodes.map(\.title), ["Two"])
        XCTAssertTrue(LabelDisplay.groups(labels: labels, accounts: accounts, scope: .account("b")).isEmpty)
    }

    func testFiftyLabelsAllComeThrough() {
        let labels = (0..<60).map { label("l\($0)", "Label \($0)") }
        let groups = LabelDisplay.groups(labels: labels, accounts: [Account(id: "a", kind: .remail, email: "a@example.com")],
                                         scope: .all)
        XCTAssertEqual(groups.first?.nodes.count, 60)
    }

    // MARK: Chips

    func testChipsResolveAgainstTheAccountsLabelsInItsOrder() {
        let known = [label("w", "Work", color: "#FF0000"), label("h", "Home"), label("t", "Travel")]
        let messages = [message("1", labels: ["t", "gone"]), message("2", labels: ["w", "t"])]
        XCTAssertEqual(LabelDisplay.labels(on: messages, known: known).map(\.name), ["Work", "Travel"])
        XCTAssertEqual(LabelDisplay.labels(on: messages, known: known).first?.colorHex, "#FF0000")
        XCTAssertTrue(LabelDisplay.labels(on: [message("3")], known: known).isEmpty)
        XCTAssertTrue(LabelDisplay.labels(on: messages, known: []).isEmpty)
    }

    func testChipsAreCappedAndCountTheRest() {
        let known = ["a", "b", "c", "d"].map { label($0) }
        let messages = [message("1", labels: ["d", "c", "b", "a"])]
        let chips = LabelDisplay.chips(on: messages, known: known)
        XCTAssertEqual(chips.shown.map(\.labelID), ["a", "b"])
        XCTAssertEqual(chips.hidden.map(\.labelID), ["c", "d"])
        XCTAssertEqual(chips.overflow, 2)

        let exact = LabelDisplay.chips(on: [message("2", labels: ["a", "b"])], known: known)
        XCTAssertEqual(exact.shown.count, 2)
        XCTAssertEqual(exact.overflow, 0)
        XCTAssertTrue(LabelDisplay.chips(on: [message("3")], known: known).isEmpty)
        XCTAssertEqual(LabelDisplay.chips(on: messages, known: known, limit: 0).overflow, 4)
    }

    func testALabelViewLeavesOutTheLabelBeingViewed() {
        let known = ["a", "b", "c"].map { label($0) }
        let messages = [message("1", labels: ["a", "b", "c"])]
        let chips = LabelDisplay.chips(on: messages, known: known, excluding: "a")
        XCTAssertEqual(chips.shown.map(\.labelID), ["b", "c"])
        XCTAssertEqual(chips.overflow, 0)
        XCTAssertTrue(LabelDisplay.chips(on: [message("2", labels: ["a"])], known: known, excluding: "a").isEmpty)
    }

    func testFolderBadgeOnlyInALabelViewAndNotForTheInbox() {
        XCTAssertNil(LabelDisplay.folderBadge(for: .inbox, inLabelView: true))
        XCTAssertEqual(LabelDisplay.folderBadge(for: .archive, inLabelView: true), .archive)
        XCTAssertEqual(LabelDisplay.folderBadge(for: .sent, inLabelView: true), .sent)
        XCTAssertNil(LabelDisplay.folderBadge(for: .archive, inLabelView: false))
    }

    // MARK: Check marks and toggling

    func testCheckStateIsNoneSomeOrAll() {
        let messages = [message("1", labels: ["a", "b"]), message("2", labels: ["a"])]
        XCTAssertEqual(LabelDisplay.check("a", in: messages), .all)
        XCTAssertEqual(LabelDisplay.check("b", in: messages), .some)
        XCTAssertEqual(LabelDisplay.check("c", in: messages), LabelCheck.none)
        XCTAssertEqual(LabelDisplay.check("a", in: []), LabelCheck.none)
    }

    func testTogglingAddsToTheMessagesWithoutItUnlessEveryOneHasIt() {
        let messages = [message("1", labels: ["a", "b"]), message("2", labels: ["a"]), message("3", labels: ["a"])]

        let off = LabelDisplay.toggle("a", in: messages)
        XCTAssertEqual(off?.action, .removeLabel("a"))
        XCTAssertEqual(off?.refs.map(\.id), ["1", "2", "3"])

        let mixed = LabelDisplay.toggle("b", in: messages)
        XCTAssertEqual(mixed?.action, .addLabel("b"))
        XCTAssertEqual(mixed?.refs.map(\.id), ["2", "3"])

        let on = LabelDisplay.toggle("c", in: messages)
        XCTAssertEqual(on?.action, .addLabel("c"))
        XCTAssertEqual(on?.refs.count, 3)
        XCTAssertNil(LabelDisplay.toggle("a", in: []))
    }

    func testASelectionAcrossAccountsHasNoLabelMenu() {
        XCTAssertEqual(LabelDisplay.singleAccountID(of: [row("1"), row("2")]), "a")
        XCTAssertNil(LabelDisplay.singleAccountID(of: [row("1"), row("2", account: "b")]))
        XCTAssertNil(LabelDisplay.singleAccountID(of: []))

        let some = [label("x")]
        // Labels fit the selection: on.
        XCTAssertEqual(LabelDisplay.menuAccountID(rows: [row("1")], applicable: some, accountHasLabels: { _ in true }), "a")
        // The account has labels but none fit (several mailboxes): off.
        XCTAssertNil(LabelDisplay.menuAccountID(rows: [row("1"), row("2")], applicable: [], accountHasLabels: { _ in true }))
        // Across accounts: off, whatever else.
        XCTAssertNil(LabelDisplay.menuAccountID(rows: [row("1"), row("2", account: "b")], applicable: some,
                                                accountHasLabels: { _ in false }))
        // No labels anywhere yet: on, so the first one can be created.
        XCTAssertEqual(LabelDisplay.menuAccountID(rows: [row("1")], applicable: [], accountHasLabels: { _ in false }), "a")
    }

    // MARK: New label names

    func testNewLabelNamesAreTrimmedAndMustBeNew() {
        let existing = [label("1", "Work")]
        XCTAssertEqual(LabelDisplay.cleanName("  Home \n"), "Home")
        XCTAssertNil(LabelDisplay.nameProblem(" Home ", existing: existing))
        XCTAssertNotNil(LabelDisplay.nameProblem("   ", existing: existing))
        XCTAssertNotNil(LabelDisplay.nameProblem("work", existing: existing))
        XCTAssertNotNil(LabelDisplay.nameProblem(" Work ", existing: existing))
        XCTAssertNil(LabelDisplay.nameProblem("Work/Clients", existing: existing))
    }

    // MARK: What leaves the list

    func testInALabelViewOnlyJunkTrashAndUnlabellingRemoveARow() {
        func leaves(_ action: MessageAction, starredOnly: Bool = false, viewing: String? = "a") -> Bool {
            UIState.removesFromList(action, starredOnly: starredOnly, viewedLabelID: viewing)
        }
        XCTAssertFalse(leaves(.move(.archive)))
        XCTAssertFalse(leaves(.move(.inbox)))
        XCTAssertTrue(leaves(.move(.trash)))
        XCTAssertTrue(leaves(.move(.junk)))
        XCTAssertTrue(leaves(.removeLabel("a")))
        XCTAssertFalse(leaves(.removeLabel("b")))
        XCTAssertFalse(leaves(.addLabel("b")))
        XCTAssertFalse(leaves(.star(false), starredOnly: true))
        XCTAssertFalse(leaves(.markRead(true)))
        XCTAssertTrue(leaves(.deleteForever))

        // A folder view is as before, and label changes never empty it.
        XCTAssertTrue(leaves(.move(.archive), viewing: nil))
        XCTAssertTrue(leaves(.star(false), starredOnly: true, viewing: nil))
        XCTAssertFalse(leaves(.star(false), viewing: nil))
        XCTAssertFalse(leaves(.removeLabel("a"), viewing: nil))
        XCTAssertFalse(leaves(.addLabel("a"), viewing: nil))
    }

    // MARK: Sidebar selection

    @MainActor
    private func makeModel(labels: [MailLabel] = [], messages: [MessageSummary] = [],
                           provider: LabelTestProvider.Log = .init()) async throws -> AppModel {
        let store = try MailStore(path: nil)
        let accounts = [Account(id: "a", kind: .remail, email: "a@example.com"),
                        Account(id: "b", kind: .gmail, email: "b@example.com")]
        for account in accounts {
            try await store.saveAccount(account)
            try await store.replaceLabels(accountID: account.id, with: labels.filter { $0.accountID == account.id })
        }
        try await store.upsert(messages)
        let model = AppModel(store: store, ai: LabelTestEngine(),
                             makeProvider: { LabelTestProvider(account: $0, known: labels, log: provider) })
        await model.start()
        return model
    }

    @MainActor
    func testALabelAndEveryOtherSidebarChoiceAreMutuallyExclusive() async throws {
        let work = label("w", "Work", account: "b")
        let model = try await makeModel(labels: [work])
        let ui = UIState()

        ui.select(label: work, model: model)
        XCTAssertEqual(model.labelFilter, work)
        XCTAssertEqual(model.scope, .account("b"), "the scope follows the label's account")
        XCTAssertEqual(ui.viewedLabel(in: model), work)

        ui.select(folder: .archive, model: model)
        XCTAssertNil(model.labelFilter)
        XCTAssertEqual(model.folder, .archive)

        ui.select(label: work, model: model)
        ui.select(scope: .all, model: model)
        XCTAssertNil(model.labelFilter)
        XCTAssertEqual(model.scope, .all)

        ui.select(label: work, model: model)
        ui.select(scope: .account("a"), model: model)
        XCTAssertNil(model.labelFilter)
        XCTAssertEqual(model.scope, .account("a"))

        ui.select(label: work, model: model)
        ui.select(category: .important, model: model)
        XCTAssertNil(model.labelFilter)
        XCTAssertEqual(model.categoryFilter, .important)

        ui.select(label: work, model: model)
        ui.select(category: nil, model: model)
        XCTAssertNil(model.labelFilter)
        XCTAssertNil(model.categoryFilter)
    }

    @MainActor
    func testStarredLeavesALabelViewWithTheFilterOn() async throws {
        let work = label("w", "Work")
        let model = try await makeModel(labels: [work])
        let ui = UIState()

        ui.select(label: work, model: model)
        ui.toggleStarredOnly(model: model)
        XCTAssertNil(model.labelFilter)
        XCTAssertTrue(model.starredOnly)

        // Already on underneath the label view: stays on rather than flipping off.
        ui.select(label: work, model: model)
        ui.toggleStarredOnly(model: model)
        XCTAssertNil(model.labelFilter)
        XCTAssertTrue(model.starredOnly)

        ui.toggleStarredOnly(model: model)
        XCTAssertFalse(model.starredOnly)
    }

    @MainActor
    func testSearchingIsNotALabelView() async throws {
        let work = label("w", "Work")
        let model = try await makeModel(labels: [work])
        let ui = UIState()
        ui.select(label: work, model: model)
        model.searchText = "invoice"
        XCTAssertNil(ui.viewedLabel(in: model))
        model.searchText = "  "
        XCTAssertEqual(ui.viewedLabel(in: model), work)
    }

    // MARK: Applying through the model

    @MainActor
    private func wait(_ what: String, until condition: @MainActor () -> Bool) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    @MainActor
    func testTogglingALabelOnAMixedSelectionLabelsTheRestOnce() async throws {
        let work = label("a:w", "Work")
        let log = LabelTestProvider.Log()
        let model = try await makeModel(labels: [work],
                                        messages: [message("a:1", labels: ["a:w"]), message("a:2"), message("a:3")],
                                        provider: log)
        await wait("the inbox") { model.threads.count == 3 && !model.isSyncing }
        XCTAssertEqual(model.labels(applicableTo: model.threads.flatMap(\.refs)), [work])

        let ui = UIState()
        // A menu item can report the same choice twice; it is one change.
        ui.toggleLabel(work, on: model.threads, model: model)
        ui.toggleLabel(work, on: model.threads, model: model)
        await wait("the label on every message") {
            model.threads.allSatisfy { $0.messages.allSatisfy { $0.labels == ["a:w"] } }
        }
        await wait("the server call") { !log.applied.isEmpty }
        XCTAssertEqual(log.applied.count, 1)
        XCTAssertEqual(log.applied.first?.action, .addLabel("a:w"))
        XCTAssertEqual(log.applied.first?.ids.sorted(), ["a:2", "a:3"])
    }

    @MainActor
    func testRemovingTheViewedLabelMovesTheSelectionOn() async throws {
        let work = label("a:w", "Work")
        let log = LabelTestProvider.Log()
        let model = try await makeModel(
            labels: [work],
            messages: [message("a:1", labels: ["a:w"]), message("a:2", folder: .archive, labels: ["a:w"])],
            provider: log)
        let ui = UIState()
        ui.select(label: work, model: model)
        await wait("the label's mail") { model.threads.count == 2 && !model.isSyncing }

        let first = try XCTUnwrap(model.threads.first { $0.latest.folder == .inbox })
        let second = try XCTUnwrap(model.threads.first { $0.latest.folder == .archive })
        ui.selection = [first.id]

        // Archiving keeps the row: a label view shows archived mail too.
        ui.perform(.move(.archive), on: [first], model: model)
        XCTAssertEqual(ui.selection, [first.id])

        ui.removeLabel(work, from: [first], model: model)
        XCTAssertEqual(ui.selection, [second.id])
        await wait("the row to leave") { model.threads.map(\.id) == [second.id] }
        await wait("the server call") { log.applied.contains { $0.action == .removeLabel("a:w") } }
    }
}

private struct LabelTestEngine: AIEngine {
    func status() async -> AIStatus { .unavailable("test") }
    func triage(_ inputs: [TriageInput]) async throws -> [MessageRef: Triage] { [:] }
    func draftReply(thread: [ThreadMessageText], sender: EmailAddress, instruction: String?) async throws -> String { "" }
}

private struct LabelTestProvider: MailProvider {
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(action: MessageAction, ids: [String])] = []

        var applied: [(action: MessageAction, ids: [String])] {
            lock.lock(); defer { lock.unlock() }
            return entries
        }

        func record(_ action: MessageAction, _ ids: [String]) {
            lock.lock(); defer { lock.unlock() }
            entries.append((action, ids))
        }
    }

    let account: Account
    let known: [MailLabel]
    let log: Log

    func sync(cursor: String?) async throws -> SyncDelta { SyncDelta() }
    func search(_ query: String, limit: Int) async throws -> [MessageSummary] { [] }
    func body(for messageID: String) async throws -> MessageBody { throw MailError.unsupported("test") }
    func attachmentData(messageID: String, attachment: AttachmentInfo) async throws -> Data { Data() }
    func apply(_ action: MessageAction, to messageIDs: [String]) async throws { log.record(action, messageIDs) }
    func send(_ message: OutgoingMessage) async throws {}
    func sendAddresses() async throws -> [EmailAddress] { [] }
    func labels() async throws -> [MailLabel] { known.filter { $0.accountID == account.id } }
    /// Fails, so the model leaves the cached label mail as the test seeded it.
    func messages(labelID: String, limit: Int) async throws -> [MessageSummary] { throw MailError.unsupported("test") }
    func createLabel(name: String) async throws -> MailLabel { throw MailError.unsupported("test") }
}
