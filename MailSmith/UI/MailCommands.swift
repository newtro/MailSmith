import SwiftUI

/// The menu bar: Mail's own shortcuts, routed to the current selection
/// through `UIState`.
struct MailCommands: Commands {
    @ObservedObject var model: AppModel
    @ObservedObject private var ui = UIState.shared
    @Environment(\.openWindow) private var openWindow

    init(model: AppModel) {
        self.model = model
    }

    private var rows: [ThreadRow] { ui.selectedRows(in: model) }
    /// Message commands stand down while a compose window or the search
    /// field has the keyboard — ⌘⌫ there means "delete to start of line".
    private var blocked: Bool { ui.composeWindowIsKey || ui.isSearchFocused }

    private var aiReady: Bool {
        if case .ready = model.aiStatus { return true }
        return false
    }

    var body: some Commands {
        #if !DEBUG
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                MailSmithAppDelegate.current?.checkForUpdates()
            }
        }
        #endif

        CommandGroup(replacing: .newItem) {
            Button("New Message") { ui.newMessage(model: model, openWindow: openWindow) }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(model.accounts.isEmpty)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Find") { ui.searchFocusRequest += 1 }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(ui.composeWindowIsKey)
        }

        CommandMenu("Mailbox") {
            Button("Get New Mail") { model.refresh() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model.accounts.isEmpty || model.isSyncing)
            Button(model.isTriaging ? "Triaging Inbox…" : "Triage Inbox") { model.runTriage() }
                .disabled(!aiReady || model.isTriaging || model.accounts.isEmpty)
            Divider()
            Button("Add Account…") { ui.accountSheet = .add }
        }

        CommandMenu("Message") {
            let rows = rows
            let none = rows.isEmpty || blocked
            let single = rows.count == 1 && !ui.composeWindowIsKey

            Button("Reply") { ui.composeForSelection(.reply, model: model, openWindow: openWindow) }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!single)
            Button("Reply All") { ui.composeForSelection(.replyAll, model: model, openWindow: openWindow) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!single)
            Button("Forward") { ui.composeForSelection(.forward, model: model, openWindow: openWindow) }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!single)

            Divider()

            Button("Archive") { ui.perform(.move(.archive), on: rows, model: model) }
                .keyboardShortcut("a", modifiers: [.command, .control])
                .disabled(none || !ui.canArchive(rows))
            Button("Delete") { ui.delete(rows, model: model) }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(none || !ui.canDelete(rows, model: model))

            Divider()

            Button(rows.contains { $0.isUnread } || rows.isEmpty ? "Mark as Read" : "Mark as Unread") {
                ui.toggleRead(rows, model: model)
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(none)
            Button(!rows.isEmpty && rows.allSatisfy(\.isStarred) ? "Remove Star" : "Star") {
                ui.toggleStar(rows, model: model)
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(none)

            Divider()

            LabelMenu(rows: rows, model: model, isBlocked: none)
        }
    }
}
