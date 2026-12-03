import AppKit

/// The compose windows that hold something unsent. Each window reports its
/// own state; quitting asks before throwing any of it away.
@MainActor
final class ComposeRegistry {
    static let shared = ComposeRegistry()

    private(set) var unsent: Set<UUID> = []

    var hasUnsentContent: Bool { !unsent.isEmpty }

    func set(_ id: UUID, hasUnsentContent: Bool) {
        if hasUnsentContent { unsent.insert(id) } else { unsent.remove(id) }
    }
}

/// App-level hooks SwiftUI has no scene API for. Adopted in `MailSmithApp`
/// with `@NSApplicationDelegateAdaptor`.
@MainActor
final class MailSmithAppDelegate: NSObject, NSApplicationDelegate {
    /// Asks the question; replaced in tests. Returns true to quit.
    var confirmDiscard: @MainActor (_ count: Int) -> Bool = MailSmithAppDelegate.runDiscardAlert

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Attachments previewed in an earlier run.
        _ = AttachmentFiles.purgeStaleOnce
    }

    /// Quit (⌘Q) does not go through `windowShouldClose`, so an open draft
    /// would vanish without a word.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let count = ComposeRegistry.shared.unsent.count
        guard count > 0 else { return .terminateNow }
        return confirmDiscard(count) ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        AttachmentFiles.purgeTemporary()
    }

    static func runDiscardAlert(count: Int) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = count == 1
            ? "You have a message that has not been sent."
            : "You have \(count) messages that have not been sent."
        alert.informativeText = "Quitting now will discard \(count == 1 ? "it" : "them")."
        let quit = alert.addButton(withTitle: "Quit and Discard")
        quit.hasDestructiveAction = true
        // Return keeps the draft; discarding takes a deliberate click.
        quit.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
