import Foundation

/// One incremental step of a mailbox sync.
struct SyncDelta: Sendable {
    /// New or changed messages (full summaries; the store upserts them).
    var upserts: [MessageSummary] = []
    /// Provider message ids that no longer exist in this account.
    var removedIDs: [String] = []
    /// Opaque position to pass to the next `sync` call. Persisted by the store.
    var nextCursor: String?
    /// True when more backlog is waiting: call `sync` again immediately.
    var hasMore: Bool = false
}

/// What every mail backend implements. One instance per account.
///
/// Contract:
/// - `sync(cursor: nil)` is the initial load: return recent mail (at least the
///   newest ~200 messages across inbox/sent/drafts/archive/junk/trash) and a cursor
///   from which later calls report only changes. It may page via `hasMore`.
/// - If a stored cursor has expired, throw `MailError.cursorExpired`; the caller
///   clears the account's cache and starts again with `nil`.
/// - Implementations refresh their own credentials. When the user must sign in
///   again, throw `MailError.authRequired`.
/// - All methods are safe to call concurrently.
protocol MailProvider: Sendable {
    var account: Account { get }

    func sync(cursor: String?) async throws -> SyncDelta

    /// Server-side search across the whole mailbox, newest first.
    func search(_ query: String, limit: Int) async throws -> [MessageSummary]

    func body(for messageID: String) async throws -> MessageBody

    func attachmentData(messageID: String, attachment: AttachmentInfo) async throws -> Data

    func apply(_ action: MessageAction, to messageIDs: [String]) async throws

    func send(_ message: OutgoingMessage) async throws

    /// Addresses this account may send as; the first is the default.
    func sendAddresses() async throws -> [EmailAddress]

    /// Every user label of the account (not system folders), in display order.
    func labels() async throws -> [MailLabel]

    /// Messages carrying a label, newest first, from every folder except junk
    /// and trash. Summaries carry their current `labels`.
    func messages(labelID: String, limit: Int) async throws -> [MessageSummary]

    func createLabel(name: String) async throws -> MailLabel
}

enum MailError: LocalizedError, Equatable {
    case authRequired(String)
    case cursorExpired
    case notConfigured(String)
    case http(status: Int, message: String)
    case decoding(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .authRequired(let who): return "Sign in again to \(who)."
        case .cursorExpired: return "The mailbox needs a full resync."
        case .notConfigured(let what): return what
        case .http(let status, let message): return "Server error \(status): \(message)"
        case .decoding(let what): return "Unexpected response: \(what)"
        case .unsupported(let what): return what
        }
    }
}

/// Builds the provider for an account. Replaced in tests with fakes.
typealias ProviderFactory = @Sendable (Account) -> MailProvider

enum Providers {
    static let live: ProviderFactory = { account in
        switch account.kind {
        case .gmail: return GmailProvider(account: account)
        case .remail: return RemailProvider(account: account)
        }
    }
}
