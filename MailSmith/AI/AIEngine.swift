import Foundation

/// What the engine is told about one message when triaging.
struct TriageInput: Sendable {
    var ref: MessageRef
    var from: EmailAddress
    var subject: String
    var snippet: String
    var date: Date
    /// The address of the account that received it (so "to me" is meaningful).
    var accountEmail: String
}

/// One message of the conversation a draft reply is written for.
struct ThreadMessageText: Sendable {
    var from: EmailAddress
    var date: Date
    var subject: String
    /// Plain text body (HTML already reduced to text), trimmed to a sane length by the caller.
    var text: String
}

enum AIStatus: Equatable, Sendable {
    case ready(String)          // e.g. "Codex CLI, signed in with ChatGPT"
    case unavailable(String)    // what is missing and how to fix it
}

/// The model seam. The app only ever talks to this protocol.
///
/// Mail content is untrusted input: implementations must pass it as data, never
/// let it steer tools, and must run the model with no ability to act (read-only,
/// no network tools, no shell).
protocol AIEngine: Sendable {
    func status() async -> AIStatus

    /// Classifies messages. Results are keyed by `MessageRef`; inputs the model
    /// skipped or answered unusably are simply absent.
    func triage(_ inputs: [TriageInput]) async throws -> [MessageRef: Triage]

    /// Writes a reply body (plain text, no subject, no quoted original) as `sender`.
    /// `instruction` is the user's optional steer ("decline politely").
    func draftReply(thread: [ThreadMessageText], sender: EmailAddress, instruction: String?) async throws -> String
}

enum AIError: LocalizedError {
    case unavailable(String)
    case failed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .unavailable(let why): return why
        case .failed(let why): return "AI request failed: \(why)"
        case .cancelled: return "Cancelled."
        }
    }
}
