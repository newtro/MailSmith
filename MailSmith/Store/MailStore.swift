import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// The local cache: accounts, message summaries, bodies, sync cursors and AI triage.
/// SQLite through the C API, no dependencies. All access is serialized by the actor.
actor MailStore {
    private var db: OpaquePointer?

    /// `path == nil` opens an in-memory database (tests).
    init(path: String? = nil) throws {
        var handle: OpaquePointer?
        let target = path ?? ":memory:"
        guard sqlite3_open_v2(target, &handle,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            throw StoreError.sqlite(message)
        }
        db = handle
        try Self.migrate(handle!)
    }

    deinit { sqlite3_close(db) }

    static func defaultPath() throws -> String {
        let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true)
            .appendingPathComponent(AppIdentity.dataFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("mail.sqlite").path
    }

    enum StoreError: LocalizedError {
        case sqlite(String)
        var errorDescription: String? {
            if case .sqlite(let m) = self { return "Local database error: \(m)" }
            return nil
        }
    }

    // MARK: Schema

    private static func migrate(_ db: OpaquePointer) throws {
        let sql = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS accounts (id TEXT PRIMARY KEY, position INTEGER NOT NULL, json BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS messages (
            account_id TEXT NOT NULL, id TEXT NOT NULL, thread_id TEXT NOT NULL, folder TEXT NOT NULL,
            from_name TEXT, from_email TEXT NOT NULL, subject TEXT NOT NULL, snippet TEXT NOT NULL,
            date REAL NOT NULL, is_read INTEGER NOT NULL, is_starred INTEGER NOT NULL,
            has_attachments INTEGER NOT NULL, json BLOB NOT NULL,
            PRIMARY KEY (account_id, id));
        CREATE INDEX IF NOT EXISTS messages_folder ON messages (folder, date DESC);
        CREATE INDEX IF NOT EXISTS messages_thread ON messages (account_id, thread_id);
        CREATE TABLE IF NOT EXISTS bodies (account_id TEXT NOT NULL, id TEXT NOT NULL, json BLOB NOT NULL,
            PRIMARY KEY (account_id, id));
        CREATE TABLE IF NOT EXISTS triage (account_id TEXT NOT NULL, id TEXT NOT NULL, category TEXT NOT NULL,
            summary TEXT NOT NULL, PRIMARY KEY (account_id, id));
        CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS labels (account_id TEXT NOT NULL, id TEXT NOT NULL, position INTEGER NOT NULL,
            json BLOB NOT NULL, PRIMARY KEY (account_id, id));
        CREATE TABLE IF NOT EXISTS message_labels (account_id TEXT NOT NULL, message_id TEXT NOT NULL,
            label_id TEXT NOT NULL, PRIMARY KEY (account_id, message_id, label_id));
        CREATE INDEX IF NOT EXISTS message_labels_label ON message_labels (account_id, label_id);
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: Accounts

    func accounts() throws -> [Account] {
        try query("SELECT json FROM accounts ORDER BY position, id") { stmt in
            try Self.decode(Account.self, stmt, 0)
        }
    }

    func saveAccount(_ account: Account) throws {
        let position = try query("SELECT COALESCE((SELECT position FROM accounts WHERE id = ?1), (SELECT COALESCE(MAX(position), 0) + 1 FROM accounts))",
                                 [.text(account.id)]) { Int(sqlite3_column_int64($0, 0)) }.first ?? 1
        try run("INSERT INTO accounts (id, position, json) VALUES (?1, ?2, ?3) ON CONFLICT(id) DO UPDATE SET json = excluded.json",
                [.text(account.id), .int(position), .blob(try JSONEncoder().encode(account))])
    }

    /// Removes the account and everything cached for it.
    func deleteAccount(id: String) throws {
        try transaction {
            try run("DELETE FROM accounts WHERE id = ?1", [.text(id)])
            try clearMailLocked(accountID: id)
        }
    }

    /// Drops cached mail and the sync cursor for an account (used on `cursorExpired`).
    func clearMail(accountID: String) throws {
        try transaction { try clearMailLocked(accountID: accountID) }
    }

    private func clearMailLocked(accountID: String) throws {
        try run("DELETE FROM messages WHERE account_id = ?1", [.text(accountID)])
        try run("DELETE FROM bodies WHERE account_id = ?1", [.text(accountID)])
        try run("DELETE FROM triage WHERE account_id = ?1", [.text(accountID)])
        try run("DELETE FROM labels WHERE account_id = ?1", [.text(accountID)])
        try run("DELETE FROM message_labels WHERE account_id = ?1", [.text(accountID)])
        try run("DELETE FROM kv WHERE key = ?1", [.text("cursor." + accountID)])
    }

    // MARK: Sync

    func cursor(accountID: String) throws -> String? {
        try query("SELECT value FROM kv WHERE key = ?1", [.text("cursor." + accountID)]) {
            String(cString: sqlite3_column_text($0, 0))
        }.first
    }

    /// Applies one sync step and advances the cursor atomically.
    func apply(_ delta: SyncDelta, accountID: String) throws {
        try transaction {
            for message in delta.upserts { try upsertLocked(message) }
            for id in delta.removedIDs { try removeLocked(MessageRef(accountID: accountID, id: id)) }
            if let cursor = delta.nextCursor {
                try run("INSERT INTO kv (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                        [.text("cursor." + accountID), .text(cursor)])
            }
        }
    }

    func upsert(_ messages: [MessageSummary]) throws {
        try transaction { for message in messages { try upsertLocked(message) } }
    }

    private func upsertLocked(_ m: MessageSummary) throws {
        try run("""
            INSERT INTO messages (account_id, id, thread_id, folder, from_name, from_email, subject, snippet, date,
                                  is_read, is_starred, has_attachments, json)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
            ON CONFLICT(account_id, id) DO UPDATE SET thread_id = excluded.thread_id, folder = excluded.folder,
                from_name = excluded.from_name, from_email = excluded.from_email, subject = excluded.subject,
                snippet = excluded.snippet, date = excluded.date, is_read = excluded.is_read,
                is_starred = excluded.is_starred, has_attachments = excluded.has_attachments, json = excluded.json
            """, [.text(m.ref.accountID), .text(m.ref.id), .text(m.threadID), .text(m.folder.rawValue),
                  m.from.name.map(Bind.text) ?? .null, .text(m.from.email), .text(m.subject), .text(m.snippet),
                  .double(m.date.timeIntervalSince1970), .int(m.isRead ? 1 : 0), .int(m.isStarred ? 1 : 0),
                  .int(m.hasAttachments ? 1 : 0), .blob(try JSONEncoder().encode(m))])
        try run("DELETE FROM message_labels WHERE account_id = ?1 AND message_id = ?2",
                [.text(m.ref.accountID), .text(m.ref.id)])
        for label in Set(m.labels) {
            try run("INSERT INTO message_labels (account_id, message_id, label_id) VALUES (?1, ?2, ?3)",
                    [.text(m.ref.accountID), .text(m.ref.id), .text(label)])
        }
    }

    func remove(_ refs: [MessageRef]) throws {
        try transaction { for ref in refs { try removeLocked(ref) } }
    }

    private func removeLocked(_ ref: MessageRef) throws {
        for table in ["messages", "bodies", "triage"] {
            try run("DELETE FROM \(table) WHERE account_id = ?1 AND id = ?2", [.text(ref.accountID), .text(ref.id)])
        }
        try run("DELETE FROM message_labels WHERE account_id = ?1 AND message_id = ?2", [.text(ref.accountID), .text(ref.id)])
    }

    // MARK: Reading

    /// Messages in a folder, newest first. `accountID == nil` is the unified view.
    func messages(folder: FolderRole, accountID: String?, starredOnly: Bool = false, limit: Int = 2000) throws -> [MessageSummary] {
        var sql = "SELECT json FROM messages WHERE folder = ?1"
        var binds: [Bind] = [.text(folder.rawValue)]
        if let accountID { sql += " AND account_id = ?2"; binds.append(.text(accountID)) }
        if starredOnly { sql += " AND is_starred = 1" }
        sql += " ORDER BY date DESC LIMIT \(limit)"
        return try query(sql, binds) { try Self.decode(MessageSummary.self, $0, 0) }
    }

    /// Cached messages carrying a label, newest first, from every folder except junk and trash.
    func messages(label: MailLabel, limit: Int = 2000) throws -> [MessageSummary] {
        try query("""
            SELECT m.json FROM messages m JOIN message_labels l
                ON l.account_id = m.account_id AND l.message_id = m.id
            WHERE l.account_id = ?1 AND l.label_id = ?2 AND m.folder NOT IN ('junk', 'trash')
            ORDER BY m.date DESC LIMIT \(limit)
            """, [.text(label.accountID), .text(label.labelID)]) { try Self.decode(MessageSummary.self, $0, 0) }
    }

    // MARK: Labels

    /// Every account's labels, in each provider's order.
    func labels() throws -> [MailLabel] {
        try query("SELECT json FROM labels ORDER BY account_id, position") { try Self.decode(MailLabel.self, $0, 0) }
    }

    /// Replaces an account's label list with what the provider has now.
    func replaceLabels(accountID: String, with labels: [MailLabel]) throws {
        try transaction {
            try run("DELETE FROM labels WHERE account_id = ?1", [.text(accountID)])
            for (position, label) in labels.enumerated() {
                try run("INSERT OR REPLACE INTO labels (account_id, id, position, json) VALUES (?1, ?2, ?3, ?4)",
                        [.text(accountID), .text(label.labelID), .int(position), .blob(try JSONEncoder().encode(label))])
            }
        }
    }

    /// Every cached message of one conversation, oldest first, across folders.
    func thread(accountID: String, threadID: String) throws -> [MessageSummary] {
        try query("SELECT json FROM messages WHERE account_id = ?1 AND thread_id = ?2 ORDER BY date ASC",
                  [.text(accountID), .text(threadID)]) { try Self.decode(MessageSummary.self, $0, 0) }
    }

    func message(_ ref: MessageRef) throws -> MessageSummary? {
        try query("SELECT json FROM messages WHERE account_id = ?1 AND id = ?2",
                  [.text(ref.accountID), .text(ref.id)]) { try Self.decode(MessageSummary.self, $0, 0) }.first
    }

    /// Local substring search over sender, subject and snippet.
    func searchLocal(_ text: String, accountID: String?, limit: Int = 200) throws -> [MessageSummary] {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        var sql = """
            SELECT json FROM messages WHERE (subject LIKE ?1 ESCAPE '\\' OR snippet LIKE ?1 ESCAPE '\\'
                OR from_email LIKE ?1 ESCAPE '\\' OR from_name LIKE ?1 ESCAPE '\\')
            """
        var binds: [Bind] = [.text("%" + escaped + "%")]
        if let accountID { sql += " AND account_id = ?2"; binds.append(.text(accountID)) }
        sql += " ORDER BY date DESC LIMIT \(limit)"
        return try query(sql, binds) { try Self.decode(MessageSummary.self, $0, 0) }
    }

    /// Unread inbox counts keyed by account id.
    func unreadInboxCounts() throws -> [String: Int] {
        var out: [String: Int] = [:]
        _ = try query("SELECT account_id, COUNT(*) FROM messages WHERE folder = 'inbox' AND is_read = 0 GROUP BY account_id") { stmt in
            out[String(cString: sqlite3_column_text(stmt, 0))] = Int(sqlite3_column_int64(stmt, 1))
        }
        return out
    }

    // MARK: Bodies

    func body(_ ref: MessageRef) throws -> MessageBody? {
        try query("SELECT json FROM bodies WHERE account_id = ?1 AND id = ?2",
                  [.text(ref.accountID), .text(ref.id)]) { try Self.decode(MessageBody.self, $0, 0) }.first
    }

    func saveBody(_ body: MessageBody) throws {
        try run("INSERT INTO bodies (account_id, id, json) VALUES (?1, ?2, ?3) ON CONFLICT(account_id, id) DO UPDATE SET json = excluded.json",
                [.text(body.ref.accountID), .text(body.ref.id), .blob(try JSONEncoder().encode(body))])
    }

    // MARK: Triage

    func triage() throws -> [MessageRef: Triage] {
        var out: [MessageRef: Triage] = [:]
        _ = try query("SELECT account_id, id, category, summary FROM triage") { stmt in
            let ref = MessageRef(accountID: String(cString: sqlite3_column_text(stmt, 0)),
                                 id: String(cString: sqlite3_column_text(stmt, 1)))
            if let category = TriageCategory(rawValue: String(cString: sqlite3_column_text(stmt, 2))) {
                out[ref] = Triage(category: category, summary: String(cString: sqlite3_column_text(stmt, 3)))
            }
        }
        return out
    }

    func saveTriage(_ results: [MessageRef: Triage]) throws {
        try transaction {
            for (ref, triage) in results {
                try run("INSERT INTO triage (account_id, id, category, summary) VALUES (?1, ?2, ?3, ?4) ON CONFLICT(account_id, id) DO UPDATE SET category = excluded.category, summary = excluded.summary",
                        [.text(ref.accountID), .text(ref.id), .text(triage.category.rawValue), .text(triage.summary)])
            }
        }
    }

    // MARK: SQLite plumbing

    private enum Bind {
        case text(String), int(Int), double(Double), blob(Data), null
    }

    private func prepare(_ sql: String, _ binds: [Bind]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        for (i, bind) in binds.enumerated() {
            let index = Int32(i + 1)
            switch bind {
            case .text(let s): sqlite3_bind_text(stmt, index, s, -1, SQLITE_TRANSIENT)
            case .int(let n): sqlite3_bind_int64(stmt, index, Int64(n))
            case .double(let d): sqlite3_bind_double(stmt, index, d)
            case .blob(let data):
                _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32(data.count), SQLITE_TRANSIENT) }
            case .null: sqlite3_bind_null(stmt, index)
            }
        }
        return stmt
    }

    private func run(_ sql: String, _ binds: [Bind] = []) throws {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func query<T>(_ sql: String, _ binds: [Bind] = [], _ row: (OpaquePointer) throws -> T) throws -> [T] {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_ROW { out.append(try row(stmt)) }
            else if code == SQLITE_DONE { break }
            else { throw StoreError.sqlite(String(cString: sqlite3_errmsg(db))) }
        }
        return out
    }

    private func transaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ stmt: OpaquePointer, _ column: Int32) throws -> T {
        guard let bytes = sqlite3_column_blob(stmt, column) else { throw StoreError.sqlite("missing row data") }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column)))
        return try JSONDecoder().decode(type, from: data)
    }
}
