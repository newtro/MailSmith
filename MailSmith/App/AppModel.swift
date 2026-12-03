import Foundation
import SwiftUI

/// Which accounts the list shows.
enum AccountScope: Hashable {
    case all
    case account(String)

    var accountID: String? {
        if case .account(let id) = self { return id }
        return nil
    }
}

/// One conversation row in the list: the messages of a thread that sit in the
/// current folder (or match the current search), newest first.
struct ThreadRow: Identifiable, Hashable {
    var accountID: String
    var threadID: String
    var messages: [MessageSummary]
    var triage: Triage?

    var id: String { accountID + "|" + threadID }
    var latest: MessageSummary { messages[0] }
    var isUnread: Bool { messages.contains { !$0.isRead } }
    var isStarred: Bool { messages.contains { $0.isStarred } }
    var hasAttachments: Bool { messages.contains { $0.hasAttachments } }
    var refs: [MessageRef] { messages.map(\.ref) }
}

/// A message of the open conversation with its body once loaded.
struct ThreadMessage: Identifiable, Hashable {
    var summary: MessageSummary
    var body: MessageBody?
    var loadError: String?

    var id: MessageRef { summary.ref }
}

/// The app's single source of truth for the UI. Views read the published
/// state and call the methods; nothing in the UI talks to a provider or the
/// store directly.
@MainActor
final class AppModel: ObservableObject {
    // MARK: Published state

    @Published private(set) var accounts: [Account] = []
    @Published var scope: AccountScope = .all { didSet { if scope != oldValue { reloadSoon() } } }
    @Published var folder: FolderRole = .inbox { didSet { if folder != oldValue { reloadSoon() } } }
    /// Only starred mail in the current folder.
    @Published var starredOnly = false { didSet { if starredOnly != oldValue { reloadSoon() } } }
    /// Restricts the inbox to one triage category; `nil` shows everything.
    @Published var categoryFilter: TriageCategory? { didSet { if categoryFilter != oldValue { reloadSoon() } } }
    /// Shows the mail carrying one label (from every folder but junk and trash)
    /// instead of a folder. Setting it also asks the server for that label's mail.
    @Published var labelFilter: MailLabel? {
        didSet {
            guard labelFilter != oldValue else { return }
            reloadSoon()
            if let labelFilter { Task { await self.fetchMessages(for: labelFilter) } }
        }
    }
    /// Non-empty means the list shows search results instead of the folder.
    @Published var searchText = "" { didSet { if searchText != oldValue { reloadSoon(debounce: true) } } }

    @Published private(set) var threads: [ThreadRow] = []
    /// User labels of every account, in each provider's order.
    @Published private(set) var labels: [MailLabel] = []
    @Published private(set) var unreadCounts: [String: Int] = [:]
    @Published private(set) var isSyncing = false
    @Published private(set) var isSearchingServer = false
    @Published private(set) var isTriaging = false
    @Published private(set) var aiStatus: AIStatus = .unavailable("Checking…")
    /// Accounts whose provider said the user must sign in again.
    @Published private(set) var accountsNeedingSignIn: Set<String> = []
    /// The latest user-visible problem; the UI shows it and clears it.
    @Published var errorMessage: String?

    var totalUnread: Int { unreadCounts.values.reduce(0, +) }

    // MARK: Dependencies

    let store: MailStore
    let ai: AIEngine
    private let makeProvider: ProviderFactory
    private var providers: [String: MailProvider] = [:]
    private var reloadTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var timer: Timer?
    private var refreshAgain = false
    private var triage: [MessageRef: Triage] = [:]

    init(store: MailStore, ai: AIEngine, makeProvider: @escaping ProviderFactory = Providers.live) {
        self.store = store
        self.ai = ai
        self.makeProvider = makeProvider
    }

    /// Loads cached state, starts the first sync and the periodic refresh.
    func start() async {
        do {
            accounts = try await store.accounts()
            triage = try await store.triage()
            labels = try await store.labels()
        } catch {
            errorMessage = error.localizedDescription
        }
        await reload()
        aiStatus = await ai.status()
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func account(_ id: String) -> Account? { accounts.first { $0.id == id } }

    func provider(for accountID: String) -> MailProvider? {
        if let existing = providers[accountID] { return existing }
        guard let account = account(accountID) else { return nil }
        let provider = makeProvider(account)
        providers[accountID] = provider
        return provider
    }

    // MARK: Accounts

    /// Called by a sign-in flow once credentials are in the Keychain.
    func addAccount(_ account: Account) async {
        do {
            try await store.saveAccount(account)
            accounts = try await store.accounts()
            providers[account.id] = nil
            accountsNeedingSignIn.remove(account.id)
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeAccount(_ id: String) async {
        do {
            try await store.deleteAccount(id: id)
            Keychain.deleteAll(accountID: id)
            providers[id] = nil
            accounts = try await store.accounts()
            triage = try await store.triage()
            labels = try await store.labels()
            if labelFilter?.accountID == id { labelFilter = nil }
            if scope == .account(id) { scope = .all }
            await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Sync

    /// Syncs every account in the background. Coalesces with a sync already running.
    /// A refresh asked for while one is running is not dropped: another pass
    /// follows as soon as the current one ends.
    func refresh() {
        guard !accounts.isEmpty else { return }
        guard syncTask == nil else { refreshAgain = true; return }
        refreshAgain = false
        isSyncing = true
        syncTask = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                for account in self.accounts {
                    group.addTask { await self.sync(account) }
                }
            }
            self.syncTask = nil
            self.isSyncing = false
            await self.reload()
            if self.refreshAgain { self.refresh(); return }
            if UserDefaults.standard.bool(forKey: Settings.autoTriageKey) { self.runTriage() }
        }
    }

    private func sync(_ account: Account) async {
        guard let provider = provider(for: account.id) else { return }
        var restarted = false
        do {
            while !Task.isCancelled {
                let cursor = try await store.cursor(accountID: account.id)
                do {
                    let delta = try await provider.sync(cursor: cursor)
                    guard self.account(account.id) != nil else { return }
                    try await store.apply(delta, accountID: account.id)
                    if !delta.upserts.isEmpty || !delta.removedIDs.isEmpty { await reload() }
                    if !delta.hasMore { break }
                } catch MailError.cursorExpired where !restarted {
                    restarted = true
                    try await store.clearMail(accountID: account.id)
                }
            }
            accountsNeedingSignIn.remove(account.id)
            await syncLabels(account, provider)
        } catch MailError.authRequired {
            accountsNeedingSignIn.insert(account.id)
        } catch is CancellationError {
        } catch {
            errorMessage = "\(account.email): \(error.localizedDescription)"
        }
    }

    /// Refreshes an account's label list. A failure here never fails the mail sync.
    private func syncLabels(_ account: Account, _ provider: MailProvider) async {
        guard let fresh = try? await provider.labels(), self.account(account.id) != nil else { return }
        try? await store.replaceLabels(accountID: account.id, with: fresh)
        if let all = try? await store.labels(), all != labels {
            labels = all
            if let current = labelFilter, current.accountID == account.id {
                // Renamed or recoloured: follow it. Deleted: leave the label view.
                labelFilter = all.first { $0.id == current.id }
            }
        }
    }

    /// Asks the server which messages carry a label and brings the cache in
    /// line: label changes made elsewhere do not always arrive through sync.
    private func fetchMessages(for label: MailLabel) async {
        guard let provider = provider(for: label.accountID) else { return }
        let limit = 200
        do {
            let fresh = try await provider.messages(labelID: label.labelID, limit: limit)
            try await store.upsert(fresh)
            if fresh.count < limit {
                // The whole label came back, so anything else cached under it lost the label.
                let listed = Set(fresh.map(\.ref))
                var stale = try await store.messages(label: label).filter { !listed.contains($0.ref) }
                for index in stale.indices { stale[index].labels.removeAll { $0 == label.labelID } }
                try await store.upsert(stale)
            }
            await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func labels(for accountID: String) -> [MailLabel] { labels.filter { $0.accountID == accountID } }

    /// The labels that can be put on ALL of these messages: none when they span
    /// accounts. A Remail login covers several mailboxes, each with its own
    /// labels, and both ids carry the mailbox as a `<mailbox>:` prefix, so only
    /// labels of the messages' own mailbox qualify.
    func labels(applicableTo refs: [MessageRef]) -> [MailLabel] {
        let accountIDs = Set(refs.map(\.accountID))
        guard accountIDs.count == 1, let accountID = accountIDs.first, let account = account(accountID) else { return [] }
        let all = labels(for: accountID)
        guard account.kind == .remail else { return all }
        func mailbox(_ id: String) -> String? { id.firstIndex(of: ":").map { String(id[..<$0]) } }
        let mailboxes = Set(refs.map { mailbox($0.id) })
        guard mailboxes.count == 1, let only = mailboxes.first else { return [] }
        return all.filter { mailbox($0.labelID) == only }
    }

    func createLabel(accountID: String, name: String) async throws -> MailLabel {
        guard let provider = provider(for: accountID) else { throw MailError.notConfigured("Account removed.") }
        let label = try await provider.createLabel(name: name)
        // If the list cannot be refetched right now, the new label is still known.
        let fresh = (try? await provider.labels()) ?? (labels(for: accountID) + [label])
        try await store.replaceLabels(accountID: accountID, with: fresh)
        labels = try await store.labels()
        return label
    }

    // MARK: List

    private func reloadSoon(debounce: Bool = false) {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            if debounce { try? await Task.sleep(nanoseconds: 250_000_000) }
            guard !Task.isCancelled else { return }
            await self?.reload()
        }
    }

    /// Rebuilds `threads` from the local cache for the current selection.
    func reload() async {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let selection = ListSelection(scope: scope, folder: folder, starredOnly: starredOnly, label: labelFilter)
        do {
            let messages: [MessageSummary]
            if query.isEmpty, let label = labelFilter {
                messages = try await store.messages(label: label)
            } else if query.isEmpty {
                messages = try await store.messages(folder: folder, accountID: scope.accountID, starredOnly: starredOnly)
            } else {
                messages = try await store.searchLocal(query, accountID: scope.accountID)
            }
            // The selection moved on while the cache was being read: a newer reload owns the list.
            guard query == searchText.trimmingCharacters(in: .whitespaces),
                  selection == ListSelection(scope: scope, folder: folder, starredOnly: starredOnly, label: labelFilter) else { return }
            unreadCounts = try await store.unreadInboxCounts()
            threads = buildThreads(messages, applyCategory: query.isEmpty && labelFilter == nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private struct ListSelection: Equatable {
        var scope: AccountScope
        var folder: FolderRole
        var starredOnly: Bool
        var label: MailLabel?
    }

    private func buildThreads(_ messages: [MessageSummary], applyCategory: Bool) -> [ThreadRow] {
        var order: [String] = []
        var grouped: [String: ThreadRow] = [:]
        for message in messages {
            let key = message.ref.accountID + "|" + message.threadID
            if grouped[key] == nil {
                order.append(key)
                grouped[key] = ThreadRow(accountID: message.ref.accountID, threadID: message.threadID, messages: [])
            }
            grouped[key]!.messages.append(message)
        }
        var rows = order.compactMap { grouped[$0] }
        for index in rows.indices {
            rows[index].triage = rows[index].messages.lazy.compactMap { self.triage[$0.ref] }.first
        }
        if applyCategory, folder == .inbox, let categoryFilter {
            rows = rows.filter { $0.triage?.category == categoryFilter }
        }
        return rows
    }

    /// Asks every account in scope to search server-side and merges the hits into
    /// the cache, so the list (which reads the cache) then shows them.
    func searchServers() async {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        isSearchingServer = true
        defer { isSearchingServer = false }
        let targets = accounts.filter { scope.accountID == nil || scope.accountID == $0.id }
        await withTaskGroup(of: Void.self) { group in
            for account in targets {
                group.addTask {
                    guard let provider = await self.provider(for: account.id) else { return }
                    do {
                        let hits = try await provider.search(query, limit: 50)
                        try await self.store.upsert(hits)
                    } catch {
                        await MainActor.run { self.errorMessage = "\(account.email): \(error.localizedDescription)" }
                    }
                }
            }
        }
        await reload()
    }

    // MARK: Reading

    /// Every cached message of a conversation, oldest first, with bodies filled
    /// in from the cache or the provider. Per-message failures are reported on
    /// the message, not thrown.
    func loadThread(accountID: String, threadID: String) async -> [ThreadMessage] {
        let summaries = (try? await store.thread(accountID: accountID, threadID: threadID)) ?? []
        // Newest first, a few at a time: a long thread must not fire a hundred fetches at once.
        var pending = Array(summaries.enumerated().reversed())
        return await withTaskGroup(of: (Int, ThreadMessage).self) { group in
            var out = [ThreadMessage?](repeating: nil, count: summaries.count)
            var running = 0
            while !pending.isEmpty || running > 0 {
                while running < 6, let (index, summary) = pending.first {
                    pending.removeFirst()
                    running += 1
                    group.addTask { (index, await self.loadMessage(summary)) }
                }
                if let (index, message) = await group.next() {
                    out[index] = message
                    running -= 1
                }
            }
            return out.compactMap { $0 }
        }
    }

    private func loadMessage(_ summary: MessageSummary) async -> ThreadMessage {
        // Drafts change under the same id, so their bodies are never served from cache.
        if summary.folder != .drafts, let cached = try? await store.body(summary.ref) {
            return ThreadMessage(summary: summary, body: cached)
        }
        guard let provider = provider(for: summary.ref.accountID) else {
            return ThreadMessage(summary: summary, loadError: "Account removed.")
        }
        do {
            let body = try await provider.body(for: summary.ref.id)
            try? await store.saveBody(body)
            return ThreadMessage(summary: summary, body: body)
        } catch {
            return ThreadMessage(summary: summary, loadError: error.localizedDescription)
        }
    }

    func attachmentData(_ attachment: AttachmentInfo, in ref: MessageRef) async throws -> Data {
        guard let provider = provider(for: ref.accountID) else { throw MailError.notConfigured("Account removed.") }
        return try await provider.attachmentData(messageID: ref.id, attachment: attachment)
    }

    // MARK: Actions

    /// Applies an action locally at once, then on the server. If the server
    /// refuses (or is unreachable), the local change is undone, so the list never
    /// shows a state the server does not have.
    func perform(_ action: MessageAction, on refs: [MessageRef]) async {
        guard !refs.isEmpty else { return }
        if action == .deleteForever {
            await deleteForever(refs)
            return
        }
        var originals: [MessageRef: MessageSummary] = [:]
        do {
            var changed: [MessageSummary] = []
            for ref in refs {
                guard var message = try await store.message(ref) else { continue }
                originals[ref] = message
                switch action {
                case .markRead(let read): message.isRead = read
                case .star(let starred): message.isStarred = starred
                case .move(let folder): message.folder = folder
                case .addLabel(let label): if !message.labels.contains(label) { message.labels.append(label) }
                case .removeLabel(let label): message.labels.removeAll { $0 == label }
                case .deleteForever: continue
                }
                changed.append(message)
            }
            try await store.upsert(changed)
            await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
        for (accountID, group) in Dictionary(grouping: refs, by: \.accountID) {
            guard let provider = provider(for: accountID) else { continue }
            do {
                try await provider.apply(action, to: group.map(\.id))
            } catch {
                errorMessage = error.localizedDescription
                await undo(action, on: group, originals: originals)
                refresh()
            }
        }
    }

    /// Puts back only the field the failed action changed, on the row as it is
    /// now, so a sync that landed in between is not overwritten.
    private func undo(_ action: MessageAction, on refs: [MessageRef], originals: [MessageRef: MessageSummary]) async {
        var restored: [MessageSummary] = []
        for ref in refs {
            guard let original = originals[ref], var current = try? await store.message(ref) else { continue }
            switch action {
            case .markRead: current.isRead = original.isRead
            case .star: current.isStarred = original.isStarred
            case .move: current.folder = original.folder
            case .addLabel(let label): if !original.labels.contains(label) { current.labels.removeAll { $0 == label } }
            case .removeLabel(let label): if original.labels.contains(label), !current.labels.contains(label) { current.labels.append(label) }
            case .deleteForever: continue
            }
            restored.append(current)
        }
        try? await store.upsert(restored)
        await reload()
    }

    /// Permanent deletion is not optimistic: not every provider can do it, and a
    /// row removed locally would stay hidden while the message lives on.
    private func deleteForever(_ refs: [MessageRef]) async {
        for (accountID, group) in Dictionary(grouping: refs, by: \.accountID) {
            guard let provider = provider(for: accountID) else { continue }
            do {
                try await provider.apply(.deleteForever, to: group.map(\.id))
                try await store.remove(group)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        await reload()
    }

    func send(_ message: OutgoingMessage) async throws {
        guard let provider = provider(for: message.accountID) else { throw MailError.notConfigured("Account removed.") }
        try await provider.send(message)
        refresh()
    }

    func sendAddresses(accountID: String) async -> [EmailAddress] {
        guard let provider = provider(for: accountID), let account = account(accountID) else { return [] }
        let fallback = [EmailAddress(name: account.displayName, email: account.email)]
        let addresses = (try? await provider.sendAddresses()) ?? []
        return addresses.isEmpty ? fallback : addresses
    }

    // MARK: AI

    func refreshAIStatus() async { aiStatus = await ai.status() }

    /// Classifies inbox mail that has no triage yet (newest 100, in batches).
    func runTriage() {
        guard !isTriaging, case .ready = aiStatus else { return }
        isTriaging = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isTriaging = false }
            do {
                let inbox = try await self.store.messages(folder: .inbox, accountID: nil, limit: 400)
                let pending = inbox.filter { self.triage[$0.ref] == nil }.prefix(100)
                let emails = Dictionary(uniqueKeysWithValues: self.accounts.map { ($0.id, $0.email) })
                var start = pending.startIndex
                while start < pending.endIndex {
                    let end = pending.index(start, offsetBy: 25, limitedBy: pending.endIndex) ?? pending.endIndex
                    let inputs = pending[start..<end].map {
                        TriageInput(ref: $0.ref, from: $0.from, subject: $0.subject, snippet: $0.snippet,
                                    date: $0.date, accountEmail: emails[$0.ref.accountID] ?? "")
                    }
                    let known = Set(inputs.map(\.ref))
                    let results = try await self.ai.triage(inputs).filter { known.contains($0.key) }
                    try await self.store.saveTriage(results)
                    self.triage.merge(results) { _, new in new }
                    await self.reload()
                    start = end
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Drafts a reply to the newest message of a conversation.
    func draftReply(to messages: [ThreadMessage], sender: EmailAddress, instruction: String?) async throws -> String {
        let thread = messages.suffix(8).map { message -> ThreadMessageText in
            let text = message.body?.text ?? message.body?.html.map(HTMLText.plain) ?? message.summary.snippet
            return ThreadMessageText(from: message.summary.from, date: message.summary.date,
                                     subject: message.summary.subject, text: String(text.prefix(6000)))
        }
        return try await ai.draftReply(thread: thread, sender: sender, instruction: instruction)
    }
}

enum Settings {
    static let autoTriageKey = "autoTriage"
    static let gmailClientIDKey = "gmailClientID"
    static let gmailClientSecretKey = "gmailClientSecret"
    static let loadRemoteImagesKey = "loadRemoteImages"
}
