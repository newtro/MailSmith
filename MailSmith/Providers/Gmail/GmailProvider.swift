import Foundation

/// Gmail over the REST API (scope `gmail.modify`). Sign-in is `GmailAuth`.
struct GmailProvider: MailProvider {
    let account: Account
    private let client: GmailClient
    private let labelCache = GmailLabelCache()

    /// How many messages the initial load brings in, and the page size it uses.
    static let initialLoadTarget = 300
    static let initialPageSize = 100
    static let fetchWidth = 8

    init(account: Account) {
        let store = GmailKeychainTokenStore(accountID: account.id)
        self.init(account: account, transport: GmailHTTP.liveTransport, tokenStore: store,
                  oauthClient: { GmailOAuthClient.resolve(store: store) })
    }

    /// For tests: everything that touches the outside world is passed in.
    init(account: Account,
         transport: @escaping GmailTransport,
         tokenStore: GmailTokenStore,
         oauthClient: @escaping @Sendable () -> GmailOAuthClient,
         now: @escaping @Sendable () -> Date = { Date() },
         sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil) {
        self.account = account
        let tokens = GmailTokenManager(email: account.email, store: tokenStore, transport: transport,
                                       client: oauthClient, now: now)
        var client = GmailClient(tokens: tokens, transport: transport)
        if let sleep { client.sleep = sleep }
        self.client = client
    }

    // MARK: Sync

    func sync(cursor: String?) async throws -> SyncDelta {
        guard let cursor else {
            // History id first: anything that changes while the pages load is
            // then reported by the first incremental sync.
            let profile: GmailProfile = try await client.get("profile")
            guard let historyID = profile.historyId, !historyID.isEmpty else {
                throw MailError.decoding("profile without historyId")
            }
            return try await loadPage(historyID: historyID, loaded: 0, pageToken: nil)
        }
        switch GmailCursor(cursor) {
        case .history(let id): return try await syncHistory(from: id)
        case .paging(let historyID, let loaded, let pageToken):
            return try await loadPage(historyID: historyID, loaded: loaded, pageToken: pageToken)
        case nil: throw MailError.cursorExpired
        }
    }

    private func loadPage(historyID: String, loaded: Int, pageToken: String?) async throws -> SyncDelta {
        let pageSize = max(1, min(Self.initialPageSize, Self.initialLoadTarget - loaded))
        var query = [("includeSpamTrash", "true"), ("maxResults", String(pageSize))]
        if let pageToken { query.append(("pageToken", pageToken)) }
        let list: GmailMessageList
        do {
            list = try await client.get("messages", query: query)
        } catch MailError.http(status: 400, _) where pageToken != nil {
            // A page token saved by an interrupted initial load no longer works.
            throw MailError.cursorExpired
        }
        let ids = (list.messages ?? []).map(\.id)
        let fetched = try await fetchSummaries(ids)
        let total = loaded + ids.count
        var delta = SyncDelta(upserts: fetched.found)
        if let next = list.nextPageToken, !next.isEmpty, !ids.isEmpty, total < Self.initialLoadTarget {
            delta.nextCursor = GmailCursor.paging(historyID: historyID, loaded: total, pageToken: next).encoded
            delta.hasMore = true
        } else {
            delta.nextCursor = GmailCursor.history(historyID).encoded
        }
        return delta
    }

    private func syncHistory(from startHistoryID: String) async throws -> SyncDelta {
        var changed: [String] = []
        var changedSet = Set<String>()
        var deleted = Set<String>()
        var latestHistoryID = startHistoryID
        var pageToken: String?
        repeat {
            var query = [("startHistoryId", startHistoryID), ("maxResults", "500")]
            if let pageToken { query.append(("pageToken", pageToken)) }
            let page: GmailHistoryList
            do {
                page = try await client.get("history", query: query)
            } catch MailError.http(status: 404, _) {
                throw MailError.cursorExpired
            }
            for record in page.history ?? [] {
                let touched = (record.messagesAdded ?? []) + (record.labelsAdded ?? []) + (record.labelsRemoved ?? [])
                for change in touched where changedSet.insert(change.message.id).inserted {
                    changed.append(change.message.id)
                }
                for change in record.messagesDeleted ?? [] { deleted.insert(change.message.id) }
            }
            if let id = page.historyId, !id.isEmpty { latestHistoryID = id }
            pageToken = page.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
        } while pageToken != nil

        let fetched = try await fetchSummaries(changed.filter { !deleted.contains($0) })
        labelCache.remove(Array(deleted))
        return SyncDelta(upserts: fetched.found,
                         removedIDs: deleted.sorted() + fetched.missing,
                         nextCursor: GmailCursor.history(latestHistoryID).encoded,
                         hasMore: false)
    }

    private static let metadataQuery: [(String, String)] = [("format", "metadata")]
        + ["From", "To", "Subject", "Date", "Content-Type"].map { ("metadataHeaders", $0) }

    /// Fetches one summary; `nil` when the message no longer exists.
    private func fetchSummary(_ id: String) async throws -> MessageSummary? {
        do {
            let message: GmailMessage = try await client.get("messages/\(id)", query: Self.metadataQuery)
            labelCache.set(message.labelIds ?? [], for: message.id)
            return GmailMapping.summary(from: message, account: account)
        } catch MailError.http(status: 404, _) {
            labelCache.remove([id])
            return nil
        }
    }

    private func fetchSummaries(_ ids: [String]) async throws -> (found: [MessageSummary], missing: [String]) {
        let results = try await GmailConcurrency.map(ids, width: Self.fetchWidth) { id in
            (id, try await self.fetchSummary(id))
        }
        return (results.compactMap(\.1), results.filter { $0.1 == nil }.map(\.0))
    }

    // MARK: Search

    func search(_ query: String, limit: Int) async throws -> [MessageSummary] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        let list: GmailMessageList = try await client.get("messages", query: [("q", trimmed), ("maxResults", String(min(limit, 500)))])
        let ids = (list.messages ?? []).prefix(limit).map(\.id)
        return try await fetchSummaries(Array(ids)).found
    }

    // MARK: Bodies and attachments

    func body(for messageID: String) async throws -> MessageBody {
        let message: GmailMessage = try await client.get("messages/\(messageID)", query: [("format", "full")])
        labelCache.set(message.labelIds ?? [], for: message.id)
        guard let payload = message.payload else { throw MailError.decoding("message without payload") }
        let parsed = GmailMIME.parseBody(payload)
        func addresses(_ header: String) -> [EmailAddress] {
            EmailAddress.parseList(payload.header(header).map(GmailMIME.decodeHeader) ?? "")
        }
        return MessageBody(ref: MessageRef(accountID: account.id, id: messageID),
                           html: parsed.html, text: parsed.text,
                           to: payload.header("To") == nil ? nil : addresses("To"),
                           cc: addresses("Cc"), bcc: addresses("Bcc"), replyTo: addresses("Reply-To"),
                           messageIDHeader: payload.header("Message-ID"),
                           references: payload.header("References"),
                           attachments: parsed.attachments)
    }

    func attachmentData(messageID: String, attachment: AttachmentInfo) async throws -> Data {
        if attachment.id.hasPrefix(GmailMIME.inlinePartPrefix) {
            // The bytes came inline with the message rather than behind an attachment id.
            let partID = String(attachment.id.dropFirst(GmailMIME.inlinePartPrefix.count))
            let message: GmailMessage = try await client.get("messages/\(messageID)", query: [("format", "full")])
            guard let payload = message.payload, let part = GmailMIME.part(withID: partID, in: payload),
                  let encoded = part.body?.data, let data = GmailMIME.base64URLDecode(encoded) else {
                throw MailError.decoding("attachment part \(partID)")
            }
            return data
        }
        do {
            return try await fetchAttachment(messageID: messageID, attachmentID: attachment.id)
        } catch MailError.http(let status, _) where status == 400 || status == 404 {
            // Attachment ids are not stable for ever; a cached body may hold an
            // old one. Look the part up again and retry with its current id.
            let fresh = try await body(for: messageID).attachments.first {
                $0.id != attachment.id && $0.filename == attachment.filename && $0.size == attachment.size
                    && !$0.id.hasPrefix(GmailMIME.inlinePartPrefix)
            }
            guard let fresh else { throw MailError.http(status: status, message: "The attachment is no longer available.") }
            return try await fetchAttachment(messageID: messageID, attachmentID: fresh.id)
        }
    }

    private func fetchAttachment(messageID: String, attachmentID: String) async throws -> Data {
        let body: GmailAttachmentBody = try await client.get("messages/\(messageID)/attachments/\(attachmentID)")
        guard let encoded = body.data, let data = GmailMIME.base64URLDecode(encoded) else {
            throw MailError.decoding("attachment data")
        }
        return data
    }

    // MARK: Actions

    func apply(_ action: MessageAction, to messageIDs: [String]) async throws {
        guard !messageIDs.isEmpty else { return }
        switch action {
        case .markRead(let read):
            try await batchModify(messageIDs, add: read ? [] : ["UNREAD"], remove: read ? ["UNREAD"] : [])
        case .star(let starred):
            try await batchModify(messageIDs, add: starred ? ["STARRED"] : [], remove: starred ? [] : ["STARRED"])
        case .move(let folder):
            try await move(messageIDs, to: folder)
        case .deleteForever:
            throw MailError.unsupported("Gmail empties Trash itself after 30 days.")
        case .addLabel(let label):
            try await batchModify(messageIDs, add: [label], remove: [])
        case .removeLabel(let label):
            try await batchModify(messageIDs, add: [], remove: [label])
        }
    }

    // MARK: Labels

    /// The user's own labels, by name the way Gmail's sidebar sorts them
    /// (so "Parent" comes right before "Parent/Child").
    func labels() async throws -> [MailLabel] {
        let list: GmailLabelList = try await client.get("labels")
        return (list.labels ?? [])
            .compactMap { GmailMapping.label(from: $0, account: account) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// `messages.list` leaves Spam and Trash out unless asked, which is what a label view wants.
    func messages(labelID: String, limit: Int) async throws -> [MessageSummary] {
        guard limit > 0 else { return [] }
        var ids: [String] = []
        var pageToken: String?
        repeat {
            var query = [("labelIds", labelID), ("maxResults", String(min(limit - ids.count, 500)))]
            if let pageToken { query.append(("pageToken", pageToken)) }
            let list: GmailMessageList = try await client.get("messages", query: query)
            let page = (list.messages ?? []).map(\.id)
            ids.append(contentsOf: page)
            pageToken = page.isEmpty ? nil : list.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
        } while pageToken != nil && ids.count < limit
        return try await fetchSummaries(Array(ids.prefix(limit))).found
    }

    func createLabel(name: String) async throws -> MailLabel {
        let created: GmailLabel = try await client.post("labels", json: [
            "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
            "labelListVisibility": "labelShow",
            "messageListVisibility": "show",
        ])
        return MailLabel(accountID: account.id, labelID: created.id, name: created.name ?? name,
                         colorHex: GmailMapping.hexColor(created.color?.backgroundColor))
    }

    /// TRASH is only entered and left through `messages.trash` / `messages.untrash`;
    /// SPAM is changed with a per-message `messages.modify`. Everything else goes
    /// through one `messages.batchModify`.
    private func move(_ ids: [String], to folder: FolderRole) async throws {
        switch folder {
        case .trash:
            _ = try await GmailConcurrency.map(ids, width: Self.fetchWidth) { id in
                try await self.client.postIgnoringBody("messages/\(id)/trash")
                self.labelCache.update(id) { $0.insert("TRASH") }
            }
        case .inbox, .archive, .junk:
            let labels = try await currentLabels(ids)
            let present = ids.filter { labels[$0] != nil }
            // 1. Out of Trash first.
            let trashed = present.filter { labels[$0]?.contains("TRASH") == true }
            _ = try await GmailConcurrency.map(trashed, width: Self.fetchWidth) { id in
                try await self.client.postIgnoringBody("messages/\(id)/untrash")
                self.labelCache.update(id) { $0.remove("TRASH") }
            }
            // 2. Label changes.
            let add: [String] = folder == .inbox ? ["INBOX"] : (folder == .junk ? ["SPAM"] : [])
            let remove: [String] = folder == .inbox ? ["SPAM"] : (folder == .junk ? ["INBOX"] : ["INBOX", "SPAM"])
            let touchesSpam: (String) -> Bool = { id in folder == .junk || labels[id]?.contains("SPAM") == true }
            let single = present.filter(touchesSpam)
            let batch = present.filter { !touchesSpam($0) }
            _ = try await GmailConcurrency.map(single, width: Self.fetchWidth) { id in
                try await self.client.postIgnoringBody("messages/\(id)/modify",
                                                       json: ["addLabelIds": add, "removeLabelIds": remove])
                self.labelCache.update(id) { $0.formUnion(add); $0.subtract(remove) }
            }
            let batchRemove = remove.filter { $0 != "SPAM" }
            if !add.isEmpty || !batchRemove.isEmpty {
                try await batchModify(batch, add: add, remove: batchRemove)
            }
        case .sent, .drafts:
            throw MailError.unsupported("Gmail does not allow moving messages to \(folder.title).")
        }
    }

    private func batchModify(_ ids: [String], add: [String], remove: [String]) async throws {
        guard !ids.isEmpty else { return }
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start..<min(start + 1000, ids.count)])
            start += chunk.count
            var json: [String: Any] = ["ids": chunk]
            if !add.isEmpty { json["addLabelIds"] = add }
            if !remove.isEmpty { json["removeLabelIds"] = remove }
            try await client.postIgnoringBody("messages/batchModify", json: json)
            for id in chunk {
                labelCache.update(id) { $0.formUnion(add); $0.subtract(remove) }
            }
        }
    }

    /// Label ids per message, from the cache filled by sync, else fetched.
    /// Messages that no longer exist are left out.
    private func currentLabels(_ ids: [String]) async throws -> [String: Set<String>] {
        var known: [String: Set<String>] = [:]
        var unknown: [String] = []
        for id in ids {
            if let labels = labelCache.get(id) { known[id] = labels } else { unknown.append(id) }
        }
        let fetched = try await GmailConcurrency.map(unknown, width: Self.fetchWidth) { id -> (String, Set<String>?) in
            do {
                let message: GmailMessage = try await self.client.get("messages/\(id)", query: [("format", "minimal")])
                let labels = Set(message.labelIds ?? [])
                self.labelCache.set(Array(labels), for: id)
                return (id, labels)
            } catch MailError.http(status: 404, _) {
                return (id, nil)
            }
        }
        for (id, labels) in fetched { known[id] = labels }
        return known
    }

    // MARK: Sending

    func send(_ message: OutgoingMessage) async throws {
        let raw = GmailMIME.build(message)
        var json: [String: Any] = ["raw": GmailMIME.base64URLEncode(raw)]
        if let threadID = message.threadID, !threadID.isEmpty { json["threadId"] = threadID }
        // Not retried on a 5xx: Gmail has no idempotency key for a send, and
        // a message that went out before the error would go out again.
        try await client.postIgnoringBody("messages/send", json: json, retryServerErrors: false)
    }

    func sendAddresses() async throws -> [EmailAddress] {
        let fallback = [EmailAddress(name: account.displayName, email: account.email)]
        let list: GmailSendAsList
        do {
            list = try await client.get("settings/sendAs")
        } catch MailError.http(status: 403, _) {
            return fallback
        }
        let usable = (list.sendAs ?? []).filter { alias in
            alias.isPrimary == true || alias.verificationStatus == nil || alias.verificationStatus == "accepted"
        }
        func rank(_ alias: GmailSendAsList.Alias) -> Int {
            alias.isDefault == true ? 0 : (alias.isPrimary == true ? 1 : 2)
        }
        let ordered = usable.enumerated().sorted { a, b in
            (rank(a.element), a.offset) < (rank(b.element), b.offset)
        }.map(\.element)
        let addresses = ordered.map { alias -> EmailAddress in
            let name = alias.displayName.flatMap { $0.isEmpty ? nil : $0 }
            return EmailAddress(name: name ?? (alias.isPrimary == true ? account.displayName : nil), email: alias.sendAsEmail)
        }
        return addresses.isEmpty ? fallback : addresses
    }
}

/// The last label ids seen for each message, so a move knows whether a message
/// is in Trash or Spam without asking again.
final class GmailLabelCache: @unchecked Sendable {
    private let lock = NSLock()
    private var labels: [String: Set<String>] = [:]

    func get(_ id: String) -> Set<String>? {
        lock.lock(); defer { lock.unlock() }
        return labels[id]
    }

    func set(_ ids: [String], for id: String) {
        lock.lock(); defer { lock.unlock() }
        labels[id] = Set(ids)
    }

    /// Changes the cached labels of a message that is already known.
    func update(_ id: String, _ change: (inout Set<String>) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard var current = labels[id] else { return }
        change(&current)
        labels[id] = current
    }

    func remove(_ ids: [String]) {
        lock.lock(); defer { lock.unlock() }
        for id in ids { labels[id] = nil }
    }
}
