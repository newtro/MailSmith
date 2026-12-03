import SwiftUI

/// Which account sheet the main window is showing.
enum AccountSheetRequest: Identifiable {
    case add
    /// Sign in again to an account whose credentials stopped working.
    case reauth(Account)

    var id: String {
        switch self {
        case .add: return "add"
        case .reauth(let account): return "reauth-" + account.id
        }
    }
}

/// UI-only state shared by the main window, the compose windows and the menu
/// commands: what is selected, what is open, and the requests menus make of
/// views. Data lives in `AppModel`; nothing here is persisted.
@MainActor
final class UIState: ObservableObject {
    static let shared = UIState()

    /// Selected rows of the thread list (`ThreadRow.id`).
    @Published var selection: Set<String> = []
    @Published var accountSheet: AccountSheetRequest?
    /// Bumped by Find (⌘F); the thread list focuses its search field.
    @Published var searchFocusRequest = 0
    @Published var isSearchFocused = false
    /// A compose window is key, so message commands (⌘⌫ above all) stand down.
    @Published var composeWindowIsKey = false
    /// Draft refs awaiting a "Delete Draft" confirmation.
    @Published var pendingDeleteDrafts: [MessageRef] = []
    /// True while a reply/forward is being prepared (addresses being fetched).
    @Published private(set) var isPreparingCompose = false

    /// The conversation open in the detail column, so Reply from the menu has
    /// the bodies (and their Message-ID headers) without loading them again.
    var openConversation: (rowID: String, messages: [ThreadMessage])?

    private var drafts: [UUID: ComposeDraft] = [:]
    private var ownAddressCache: [String: [EmailAddress]] = [:]

    static let composeWindowID = "compose"

    // MARK: Selection

    func selectedRows(in model: AppModel) -> [ThreadRow] {
        model.threads.filter { selection.contains($0.id) }
    }

    func selectedRefs(in model: AppModel) -> [MessageRef] {
        selectedRows(in: model).flatMap(\.refs)
    }

    /// Drops selected ids that are no longer in the list.
    func pruneSelection(in model: AppModel) {
        let present = Set(model.threads.map(\.id))
        let kept = selection.intersection(present)
        if kept != selection { selection = kept }
    }

    // MARK: Actions on rows

    /// Applies an action to rows. When the action takes them out of the list,
    /// the selection moves to the row that follows, the way Mail does.
    func perform(_ action: MessageAction, on rows: [ThreadRow], model: AppModel) {
        guard !rows.isEmpty else { return }
        if action == .move(.archive) {
            archive(rows, model: model)
            return
        }
        var refs = rows.flatMap(\.refs)
        if case .deleteForever = action {
            refs = deletableDrafts(rows, model: model)
            guard !refs.isEmpty else { return }
        }
        if removesFromList(action, model: model) {
            let removed = Set(rows.map(\.id))
            if !selection.isDisjoint(with: removed) {
                selection = nextSelection(afterRemoving: removed, in: model.threads)
            }
        }
        Task { await model.perform(action, on: refs) }
    }

    func performOnSelection(_ action: MessageAction, model: AppModel) {
        perform(action, on: selectedRows(in: model), model: model)
    }

    private func removesFromList(_ action: MessageAction, model: AppModel) -> Bool {
        switch action {
        case .move, .deleteForever: return true
        case .star(let on): return !on && model.starredOnly
        case .markRead: return false
        }
    }

    private func nextSelection(afterRemoving removed: Set<String>, in threads: [ThreadRow]) -> Set<String> {
        guard let lastIndex = threads.lastIndex(where: { removed.contains($0.id) }) else { return [] }
        if let next = threads[(lastIndex + 1)...].first(where: { !removed.contains($0.id) }) { return [next.id] }
        if let previous = threads[..<lastIndex].last(where: { !removed.contains($0.id) }) { return [previous.id] }
        return []
    }

    /// The only permanent deletion on offer: a Remail draft. Neither
    /// provider can hard-delete a message, and Gmail drafts go to Trash.
    func deletableDrafts(_ rows: [ThreadRow], model: AppModel) -> [MessageRef] {
        rows.flatMap { row -> [MessageRef] in
            guard let account = model.account(row.accountID), account.kind == .remail else { return [] }
            return row.messages.filter { $0.folder == .drafts }.map(\.ref)
        }
    }

    /// Toggles read state the way Mail does: anything unread → mark all read.
    func toggleRead(_ rows: [ThreadRow], model: AppModel) {
        perform(.markRead(rows.contains { $0.isUnread }), on: rows, model: model)
    }

    func toggleStar(_ rows: [ThreadRow], model: AppModel) {
        let star = !rows.allSatisfy(\.isStarred)
        guard !rows.isEmpty else { return }
        if star {
            // Starring a conversation stars its newest message, not all of them.
            Task { await model.perform(.star(true), on: rows.map { $0.latest.ref }) }
        } else {
            perform(.star(false), on: rows, model: model)
        }
    }

    /// Delete (⌘⌫): to Trash. Remail drafts cannot be trashed, so those ask
    /// about deleting the draft instead.
    func delete(_ rows: [ThreadRow], model: AppModel) {
        let drafts = deletableDrafts(rows, model: model)
        let draftSet = Set(drafts)
        let trashable = rows.filter { row in
            row.messages.contains { $0.folder != .trash && !draftSet.contains($0.ref) }
        }
        if !trashable.isEmpty {
            let refs = trashable.flatMap { $0.messages.filter { !draftSet.contains($0.ref) }.map(\.ref) }
            let removed = Set(trashable.map(\.id))
            if drafts.isEmpty, !selection.isDisjoint(with: removed) {
                selection = nextSelection(afterRemoving: removed, in: model.threads)
            }
            Task { await model.perform(.move(.trash), on: refs) }
        }
        if !drafts.isEmpty { pendingDeleteDrafts = drafts }
    }

    /// Folders Archive files mail out of. Not Sent or Drafts: on Gmail that
    /// is a server no-op that only hides the mail locally, and on Remail it
    /// really moves sent mail.
    nonisolated static let archivableFolders: Set<FolderRole> = [.inbox, .junk, .trash]

    nonisolated static func canArchive(_ rows: [ThreadRow]) -> Bool {
        rows.contains { row in row.messages.contains { archivableFolders.contains($0.folder) } }
    }

    /// The messages of `rows` Archive applies to; the rest stay where they are.
    nonisolated static func archivableRefs(_ rows: [ThreadRow]) -> [MessageRef] {
        rows.flatMap { row in row.messages.filter { archivableFolders.contains($0.folder) }.map(\.ref) }
    }

    func canArchive(_ rows: [ThreadRow]) -> Bool { Self.canArchive(rows) }

    /// Archive (⌃⌘A): only the messages in an archivable folder move.
    func archive(_ rows: [ThreadRow], model: AppModel) {
        let refs = Self.archivableRefs(rows)
        guard !refs.isEmpty else { return }
        // A row leaves the list only when every message in it moves.
        let removed = Set(rows.filter { row in
            row.messages.allSatisfy { Self.archivableFolders.contains($0.folder) }
        }.map(\.id))
        if !selection.isDisjoint(with: removed) {
            selection = nextSelection(afterRemoving: removed, in: model.threads)
        }
        Task { await model.perform(.move(.archive), on: refs) }
    }

    func canDelete(_ rows: [ThreadRow], model: AppModel) -> Bool {
        rows.contains { row in row.messages.contains { $0.folder != .trash } }
    }

    func confirmDeleteDrafts(model: AppModel) {
        let refs = Set(pendingDeleteDrafts)
        pendingDeleteDrafts = []
        let rows = model.threads.filter { row in row.refs.contains { refs.contains($0) } }
        perform(.deleteForever, on: rows, model: model)
    }

    // MARK: Compose

    func takeDraft(_ id: UUID) -> ComposeDraft? { drafts.removeValue(forKey: id) }

    func openCompose(_ draft: ComposeDraft, openWindow: OpenWindowAction) {
        drafts[draft.id] = draft
        openWindow(id: Self.composeWindowID, value: draft.id)
    }

    func newMessage(model: AppModel, openWindow: OpenWindowAction, to: [EmailAddress] = []) {
        var draft = ComposeDraft()
        draft.accountID = model.scope.accountID ?? selectedRows(in: model).first?.accountID
        draft.to = to
        openCompose(draft, openWindow: openWindow)
    }

    /// Every address an account sends as, plus its login address.
    func ownAddresses(accountID: String, model: AppModel) async -> [EmailAddress] {
        if let cached = ownAddressCache[accountID] { return cached }
        var addresses = await model.sendAddresses(accountID: accountID)
        if let account = model.account(accountID),
           !addresses.contains(where: { $0.email.lowercased() == account.email.lowercased() }) {
            addresses.append(EmailAddress(name: account.displayName, email: account.email))
        }
        if !addresses.isEmpty { ownAddressCache[accountID] = addresses }
        return addresses
    }

    func forgetAddresses(accountID: String) { ownAddressCache[accountID] = nil }

    /// Reply / reply all / forward to one message, in a new compose window.
    func compose(_ mode: ComposeMode, message: ThreadMessage, prependText: String? = nil,
                 model: AppModel, openWindow: OpenWindowAction) {
        isPreparingCompose = true
        Task {
            let own = await ownAddresses(accountID: message.summary.ref.accountID, model: model)
            isPreparingCompose = false
            openCompose(ReplyBuilder.draft(mode, message: message, ownAddresses: own, prependText: prependText),
                        openWindow: openWindow)
        }
    }

    /// The menu-command form: acts on the newest message of the selected conversation.
    func composeForSelection(_ mode: ComposeMode, model: AppModel, openWindow: OpenWindowAction) {
        guard let row = singleSelectedRow(in: model) else { return }
        if let open = openConversation, open.rowID == row.id, let newest = open.messages.last {
            compose(mode, message: newest, model: model, openWindow: openWindow)
            return
        }
        isPreparingCompose = true
        Task {
            let messages = await model.loadThread(accountID: row.accountID, threadID: row.threadID)
            isPreparingCompose = false
            guard let newest = messages.last else { return }
            compose(mode, message: newest, model: model, openWindow: openWindow)
        }
    }

    func singleSelectedRow(in model: AppModel) -> ThreadRow? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return model.threads.first { $0.id == id }
    }
}
