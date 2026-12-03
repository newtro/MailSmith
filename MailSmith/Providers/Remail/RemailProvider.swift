import Foundation

/// Remail Mail (the self-hosted mail server) as a `MailProvider`.
///
/// One MailSmith account is one Remail login and covers every mailbox that
/// login can work: its own and any an admin linked to it. Everything is asked
/// for with `mailbox=all`, and each row's `mailbox_id` rides inside the stored
/// message id (`RemailMessageID`) so actions land on exactly that row.
final class RemailProvider: MailProvider {
    let account: Account
    private let client: RemailClient
    private let memory = RemailMemory()

    /// How much history a cold start lists per folder (two pages of 200).
    static let coldStartPerFolder = 400
    static let pageSize = 200

    /// The initializer `Providers.live` calls: live network, token from the Keychain.
    convenience init(account: Account) {
        let id = account.id
        self.init(account: account, transport: RemailURLSessionTransport.shared,
                  token: { Keychain.get("\(id).token") })
    }

    /// Testable: any transport and any token source.
    init(account: Account, transport: RemailTransport, token: @escaping @Sendable () -> String?) {
        self.account = account
        self.client = RemailClient(baseURL: account.serverURL ?? RemailClient.defaultServer,
                                   transport: transport, token: token, accountEmail: account.email)
    }

    // MARK: Sync

    func sync(cursor: String?) async throws -> SyncDelta {
        guard let cursor else { return try await coldStart() }
        // A cursor this build cannot read is as good as an expired one.
        guard let state = RemailCursor.decode(cursor) else { throw MailError.cursorExpired }
        return try await incremental(from: state)
    }

    /// The cold start API.md prescribes: take the watermark first, list the
    /// folders after it. Anything committed in between arrives through
    /// `/changes` (and is de-duplicated by id in the store).
    private func coldStart() async throws -> SyncDelta {
        let watermark = try await changes(cursor: nil)
        let me = try await client.get(RemailWireMe.self, "/api/auth/me")

        var upserts: [MessageSummary] = []
        try await withThrowingTaskGroup(of: (Int, [MessageSummary]).self) { group in
            for (index, folder) in RemailFolder.listed.enumerated() {
                group.addTask { (index, try await self.list(folder: folder, upTo: Self.coldStartPerFolder)) }
            }
            var byFolder = [[MessageSummary]](repeating: [], count: RemailFolder.listed.count)
            for try await (index, messages) in group { byFolder[index] = messages }
            upserts = byFolder.flatMap { $0 }
        }

        let drafts = try await drafts()
        upserts.append(contentsOf: drafts.map { $0.summary(accountID: account.id) })
        let known = Dictionary(drafts.map { ($0.messageID.encoded, $0.updatedAt) }) { _, new in new }

        let next = RemailCursor(changes: watermark.nextCursor, mailboxes: me.mailboxKey, drafts: known)
        return SyncDelta(upserts: upserts, removedIDs: [], nextCursor: next.encoded, hasMore: false)
    }

    private func incremental(from state: RemailCursor) async throws -> SyncDelta {
        // A mailbox linked since the cursor was issued has mail that predates
        // the watermark; one unlinked leaves rows nothing will ever remove.
        // Either way the cache starts over.
        let me = try await client.get(RemailWireMe.self, "/api/auth/me")
        guard me.mailboxKey == state.mailboxes else { throw MailError.cursorExpired }

        let page = try await changes(cursor: state.changes)
        var upserts = page.messages.map { remember($0) }
        var removed = page.removed.map { $0.messageID.encoded }

        // `state_changes` carry ids and flags only. The summary is rebuilt
        // from what this provider has already seen, or fetched again.
        let resolved = try await resolve(page.stateChanges)
        upserts.append(contentsOf: resolved.upserts)
        removed.append(contentsOf: resolved.gone)
        for id in removed { memory.forget(id) }

        // Drafts are outside `/changes`: list them and diff against the cursor.
        let drafts = try await drafts()
        var known: [String: String] = [:]
        for draft in drafts {
            let id = draft.messageID.encoded
            known[id] = draft.updatedAt
            if state.drafts[id] != draft.updatedAt { upserts.append(draft.summary(accountID: account.id)) }
        }
        removed.append(contentsOf: state.drafts.keys.filter { known[$0] == nil }.sorted())

        let next = RemailCursor(changes: page.nextCursor, mailboxes: state.mailboxes, drafts: known)
        return SyncDelta(upserts: upserts, removedIDs: removed, nextCursor: next.encoded, hasMore: page.truncated)
    }

    private func changes(cursor: String?) async throws -> RemailWireChanges {
        do {
            return try await client.get(RemailWireChanges.self, "/api/mail/changes", query: [
                ("mailbox", "all"), ("limit", String(Self.pageSize)), ("cursor", cursor),
            ])
        } catch MailError.http(status: 400, message: let message)
            where cursor != nil && message.lowercased().contains("cursor") {
            throw MailError.cursorExpired
        }
    }

    /// Newest-first pages of one folder across every mailbox.
    private func list(folder: String, upTo cap: Int) async throws -> [MessageSummary] {
        var out: [MessageSummary] = []
        var cursor: String?
        repeat {
            let page = try await client.get(RemailWireList.self, "/api/mail/messages", query: [
                ("folder", folder), ("mailbox", "all"), ("limit", String(Self.pageSize)), ("cursor", cursor),
            ])
            out.append(contentsOf: page.messages.map { remember($0) })
            cursor = page.messages.isEmpty ? nil : page.nextCursor
        } while cursor != nil && out.count < cap
        return out
    }

    private func drafts(mailbox: String = "all") async throws -> [RemailWireDrafts.Draft] {
        try await client.get(RemailWireDrafts.self, "/api/mail/drafts", query: [("mailbox", mailbox)]).drafts
    }

    private func remember(_ wire: RemailWireSummary) -> MessageSummary {
        let summary = wire.summary(accountID: account.id)
        memory.store(summary)
        return summary
    }

    /// Turns flag-only changes into full summaries. A row that can no longer
    /// be read (404) has left the mailbox and is reported as removed.
    private func resolve(_ changes: [RemailWireChanges.StateChange]) async throws
        -> (upserts: [MessageSummary], gone: [String]) {
        var slots = [MessageSummary?](repeating: nil, count: changes.count)
        var gone: [String] = []
        var missing: [(Int, RemailWireChanges.StateChange)] = []

        for (index, change) in changes.enumerated() {
            if var known = memory.summary(change.messageID.encoded) {
                Self.apply(change, to: &known)
                memory.store(known)
                slots[index] = known
            } else {
                missing.append((index, change))
            }
        }

        // A handful at a time: each one is a read-through to the mail store.
        var start = 0
        while start < missing.count {
            let batch = missing[start..<min(start + 6, missing.count)]
            start += batch.count
            try await withThrowingTaskGroup(of: (Int, String, MessageSummary?).self) { group in
                for (index, change) in batch {
                    group.addTask {
                        let id = change.messageID
                        do {
                            let detail = try await self.detail(id)
                            return (index, id.encoded, detail.summary.summary(accountID: self.account.id))
                        } catch MailError.http(status: 404, message: _) {
                            return (index, id.encoded, nil)
                        }
                    }
                }
                for try await (index, id, fetched) in group {
                    if var summary = fetched {
                        // The fetched row answers for the mailbox it was asked
                        // for; keep the id the change named.
                        summary.ref.id = id
                        Self.apply(changes[index], to: &summary)
                        memory.store(summary)
                        slots[index] = summary
                    } else {
                        gone.append(id)
                    }
                }
            }
        }
        return (slots.compactMap { $0 }, gone)
    }

    private static func apply(_ change: RemailWireChanges.StateChange, to summary: inout MessageSummary) {
        if let folder = change.folder { summary.folder = RemailFolder.role(folder) }
        if let read = change.read { summary.isRead = read }
        if let starred = change.starred { summary.isStarred = starred }
    }

    // MARK: Search

    func search(_ query: String, limit: Int) async throws -> [MessageSummary] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        // `folder=all` searches every folder (an `in:` operator in the query
        // still narrows it); without it the server searches the inbox only.
        let page = try await client.get(RemailWireList.self, "/api/mail/messages", query: [
            ("q", q), ("folder", "all"), ("mailbox", "all"),
            ("limit", String(min(max(limit, 1), Self.pageSize))),
        ])
        return page.messages.map { remember($0) }
    }

    // MARK: Reading

    /// `peek=1`: loading a body must not mark the message read on the server.
    /// MailSmith loads every message of a conversation and marks read itself.
    private func detail(_ id: RemailMessageID) async throws -> RemailWireDetail {
        try await client.get(RemailWireDetail.self, "/api/mail/messages/\(RemailClient.segment(id.serverID))",
                             query: [("mailbox", id.mailbox), ("peek", "1")])
    }

    func body(for messageID: String) async throws -> MessageBody {
        let id = RemailMessageID(messageID)
        let ref = MessageRef(accountID: account.id, id: messageID)
        switch id {
        case .message:
            return try await detail(id).body(ref: ref)
        case .draft(let mailbox, let draftID):
            guard let draft = try await drafts(mailbox: mailbox ?? "all").first(where: { $0.id == draftID }) else {
                throw MailError.http(status: 404, message: "No such draft.")
            }
            return draft.body(ref: ref)
        }
    }

    func attachmentData(messageID: String, attachment: AttachmentInfo) async throws -> Data {
        let id = RemailMessageID(messageID)
        guard case .message = id else { throw MailError.unsupported("Drafts have no attachments in Remail.") }
        let path = "/api/mail/messages/\(RemailClient.segment(id.serverID))/attachments/\(RemailClient.segment(attachment.id))"
        return try await client.send("GET", path, query: [("mailbox", id.mailbox)])
    }

    // MARK: Actions

    func apply(_ action: MessageAction, to messageIDs: [String]) async throws {
        let ids = messageIDs.map(RemailMessageID.init)
        var messages: [RemailMessageID] = []
        var drafts: [RemailMessageID] = []
        for id in ids {
            if case .draft = id { drafts.append(id) } else { messages.append(id) }
        }

        // A draft is not a message: it has no read/star/folder state, only existence.
        if !drafts.isEmpty {
            switch action {
            case .markRead, .star, .addLabel, .removeLabel:
                break
            case .move(.trash), .deleteForever:
                for draft in drafts {
                    do {
                        try await client.send("DELETE", "/api/mail/drafts/\(RemailClient.segment(draft.serverID))")
                    } catch MailError.http(status: 404, message: _) {
                        // Already gone (sent or discarded elsewhere).
                    }
                }
            case .move:
                throw MailError.unsupported("A Remail draft can only be discarded.")
            }
        }
        guard !messages.isEmpty else { return }

        switch action {
        case .addLabel(let label): return try await relabel(messages, add: [RemailLabelID(label)])
        case .removeLabel(let label): return try await relabel(messages, remove: [RemailLabelID(label)])
        default: break
        }

        var change: [String: Any] = [:]
        switch action {
        case .markRead(let read): change["read"] = read
        case .star(let starred): change["starred"] = starred
        case .move(let role):
            guard let folder = RemailFolder.name(role) else {
                throw MailError.unsupported("Remail cannot move a message into Drafts.")
            }
            change["folder"] = folder
        case .deleteForever:
            // The server has no endpoint that destroys a message; Trash is as far as it goes.
            throw MailError.unsupported("Remail keeps deleted mail in Trash; it cannot delete a message permanently.")
        case .addLabel, .removeLabel:
            return // Handled above.
        }

        // One message: the per-message route, pinned to its mailbox (a miss is a 404).
        if messages.count == 1, let only = messages.first {
            var body = change
            if let mailbox = only.mailbox { body["mailbox"] = mailbox }
            try await client.send("POST", "/api/mail/messages/\(RemailClient.segment(only.serverID))/state", json: body)
            return
        }

        // Several: exact `(mailbox_id, id)` rows, 500 per request.
        let pinned = messages.filter { $0.mailbox != nil }
        var start = 0
        while start < pinned.count {
            let chunk = pinned[start..<min(start + 500, pinned.count)]
            start += chunk.count
            var body = change
            body["items"] = chunk.map { ["id": $0.serverID, "mailbox_id": $0.mailbox ?? ""] }
            try await client.send("POST", "/api/mail/messages/bulk", json: body)
        }
        // Ids stored without a mailbox resolve to any accessible row, own first.
        for id in messages where id.mailbox == nil {
            try await client.send("POST", "/api/mail/messages/\(RemailClient.segment(id.serverID))/state", json: change)
        }
    }

    // MARK: Labels

    /// Every accessible mailbox's labels: own mailbox first, then linked ones,
    /// each sorted by name (the server's order).
    func labels() async throws -> [MailLabel] {
        let wire = try await client.get(RemailWireLabels.self, "/api/mail/labels", query: [("mailbox", "all")])
        var seen = Set<String>()
        return wire.labels.compactMap { label in
            let mapped = label.label(accountID: account.id, ownEmail: account.email)
            return seen.insert(mapped.labelID).inserted ? mapped : nil
        }
    }

    /// A label view. With `label` and the default folder the server lists the
    /// label's mail in Inbox, Archive and Sent, which is exactly "every folder
    /// but junk and trash". (`folder=all` would add Spam and Trash; drafts
    /// cannot carry a label.)
    func messages(labelID: String, limit: Int) async throws -> [MessageSummary] {
        guard limit > 0 else { return [] }
        let label = RemailLabelID(labelID)
        var out: [MessageSummary] = []
        var seen = Set<String>()
        var cursor: String?
        repeat {
            let page = try await client.get(RemailWireList.self, "/api/mail/messages", query: [
                ("label", label.serverID), ("folder", "inbox"),
                // A label's mail is all in the label's own mailbox.
                ("mailbox", label.mailbox ?? "all"),
                ("limit", String(min(limit - out.count, Self.pageSize))), ("cursor", cursor),
            ])
            for message in page.messages.map({ remember($0) }) where seen.insert(message.ref.id).inserted {
                out.append(message)
            }
            cursor = page.messages.isEmpty ? nil : page.nextCursor
        } while cursor != nil && out.count < limit
        return Array(out.prefix(limit))
    }

    /// Created in the login's own mailbox, with the server's default colour.
    func createLabel(name: String) async throws -> MailLabel {
        let data = try await client.send("POST", "/api/mail/labels",
                                         json: ["name": name.trimmingCharacters(in: .whitespacesAndNewlines)])
        return try RemailClient.decode(RemailWireLabelCreated.self, from: data).label
            .label(accountID: account.id, ownEmail: account.email)
    }

    /// Attaches / detaches labels one message at a time: the server has no
    /// bulk label route that leaves the folder alone (`move-to-label` archives).
    /// Label changes are not reported by `/changes`, so the answer (the
    /// message's labels afterwards) is what keeps this provider's memory right.
    private func relabel(_ messages: [RemailMessageID], add: [RemailLabelID] = [],
                         remove: [RemailLabelID] = []) async throws {
        // A message only takes labels of its own mailbox; the server answers
        // anything else with a 400. Refuse before changing some and not others.
        for label in add + remove {
            guard let owner = label.mailbox else { continue }
            if messages.contains(where: { $0.mailbox != nil && $0.mailbox != owner }) {
                throw MailError.unsupported("That label belongs to a different mailbox than the message.")
            }
        }
        var start = 0
        while start < messages.count {
            let batch = messages[start..<min(start + 6, messages.count)]
            start += batch.count
            try await withThrowingTaskGroup(of: Void.self) { group in
                for id in batch {
                    group.addTask {
                        var body: [String: Any] = [:]
                        if !add.isEmpty { body["add"] = add.map(\.serverID) }
                        if !remove.isEmpty { body["remove"] = remove.map(\.serverID) }
                        if let mailbox = id.mailbox { body["mailbox"] = mailbox }
                        let data = try await self.client.send(
                            "POST", "/api/mail/messages/\(RemailClient.segment(id.serverID))/labels", json: body)
                        guard let after = try? RemailClient.decode(RemailWireMessageLabels.self, from: data),
                              var known = self.memory.summary(id.encoded) else { return }
                        known.labels = after.labels.map { RemailLabelID(mailbox: id.mailbox, serverID: $0).encoded }
                        self.memory.store(known)
                    }
                }
                try await group.waitForAll()
            }
        }
    }

    // MARK: Sending

    func send(_ message: OutgoingMessage) async throws {
        var body: [String: Any] = [
            "from": message.from.email,
            "to": message.to.map(\.email),
            "cc": message.cc.map(\.email),
            "bcc": message.bcc.map(\.email),
            "subject": message.subject,
            "text": message.text,
            // The idempotency key. Client-generated, as the server asks, and
            // the same for every attempt at sending this message.
            "draft_id": message.draftID,
        ]
        if let html = message.html, !html.isEmpty { body["html"] = html }
        if !message.attachments.isEmpty {
            body["attachments"] = message.attachments.map {
                ["filename": $0.filename, "content": $0.data.base64EncodedString(), "content_type": $0.mimeType]
            }
        }

        // Threading is derived on the server from `reply_to_message`; it
        // ignores In-Reply-To/References from a client, so none are sent.
        var mailbox: String?
        if let parent = message.inReplyTo.map({ RemailMessageID($0.id) }), case .message = parent {
            // Only a reply threads under its parent. A forward also names the
            // original (for its attachments) but carries no thread id, and
            // must start a conversation of its own.
            if message.threadID != nil { body["reply_to_message"] = parent.serverID }
            // A reply is sent from the mailbox that holds the message.
            mailbox = parent.mailbox
        }
        if mailbox == nil { mailbox = await mailboxSending(as: message.from.email) }
        // Pinned so the server never guesses or re-routes: a mailbox that may
        // not send as `from` is a 403, not a quiet send from somewhere else.
        if let mailbox { body["mailbox"] = mailbox }

        try await client.send("POST", "/api/mail/send", json: body)
    }

    func sendAddresses() async throws -> [EmailAddress] {
        let senders = try await client.get(RemailWireSenders.self, "/api/mail/senders")
        // Own mailbox first, then linked ones in the server's order.
        let boxes = senders.mailboxes.filter(\.own) + senders.mailboxes.filter { !$0.own }
        var seen = Set<String>()
        var owners: [String: String] = [:]
        var out: [EmailAddress] = []
        for box in boxes {
            for address in box.sendable {
                let key = address.lowercased()
                guard seen.insert(key).inserted else { continue }
                owners[key] = box.id
                out.append(EmailAddress(name: box.name, email: address))
            }
        }
        memory.setSenders(owners)
        // The default is the address this account signed in as, when it can send.
        if let index = out.firstIndex(where: { $0.email.caseInsensitiveCompare(account.email) == .orderedSame }), index != 0 {
            out.insert(out.remove(at: index), at: 0)
        }
        return out
    }

    /// The mailbox an address was offered from, if the From list knows it.
    private func mailboxSending(as address: String) async -> String? {
        if memory.senders() == nil { _ = try? await sendAddresses() }
        return memory.senders()?[address.lowercased()]
    }
}

/// What the provider has seen this session: summaries (to rebuild
/// `state_changes`) and which mailbox each From address belongs to.
final class RemailMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var summaries: [String: MessageSummary] = [:]
    private var owners: [String: String]?

    func summary(_ id: String) -> MessageSummary? {
        lock.lock(); defer { lock.unlock() }
        return summaries[id]
    }

    func store(_ summary: MessageSummary) {
        lock.lock(); defer { lock.unlock() }
        summaries[summary.ref.id] = summary
    }

    func forget(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        summaries[id] = nil
    }

    func senders() -> [String: String]? {
        lock.lock(); defer { lock.unlock() }
        return owners
    }

    func setSenders(_ value: [String: String]) {
        lock.lock(); defer { lock.unlock() }
        owners = value
    }
}
