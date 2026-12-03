import SwiftUI

/// The actions a set of conversations offers — shared by the context menu,
/// and mirrored by the toolbar and the Message menu.
struct RowActionsMenu: View {
    let rows: [ThreadRow]
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var ui = UIState.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if rows.count == 1 {
            Button("Reply") { composeFor(.reply) }
            Button("Reply All") { composeFor(.replyAll) }
            Button("Forward") { composeFor(.forward) }
            Divider()
        }
        Button(rows.contains { $0.isUnread } ? "Mark as Read" : "Mark as Unread") {
            ui.toggleRead(rows, model: model)
        }
        Button(rows.allSatisfy(\.isStarred) ? "Remove Star" : "Star") {
            ui.toggleStar(rows, model: model)
        }
        Divider()
        if canArchive {
            Button("Archive") { ui.perform(.move(.archive), on: rows, model: model) }
        }
        let drafts = ui.deletableDrafts(rows, model: model)
        if canTrash && drafts.isEmpty {
            Button("Move to Trash") { ui.perform(.move(.trash), on: rows, model: model) }
        }
        MoveMenu(rows: rows)
        LabelMenu(rows: rows, model: model)
        if !drafts.isEmpty {
            Divider()
            Button(drafts.count == 1 ? "Delete Draft…" : "Delete Drafts…", role: .destructive) {
                ui.pendingDeleteDrafts = drafts
            }
        }
    }

    private var canArchive: Bool { ui.canArchive(rows) }
    private var canTrash: Bool { rows.contains { row in row.messages.contains { $0.folder != .trash } } }

    private func composeFor(_ mode: ComposeMode) {
        guard let row = rows.first else { return }
        ui.selection = [row.id]
        ui.composeForSelection(mode, model: model, openWindow: openWindow)
    }
}

/// "Move to" a folder. The destinations are a known set, so it is a menu.
struct MoveMenu: View {
    let rows: [ThreadRow]
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var ui = UIState.shared

    /// Folders mail can be filed into by hand. Sent and Drafts are not
    /// among them: no provider can move a message there.
    static let destinations: [FolderRole] = [.inbox, .archive, .junk, .trash]

    var body: some View {
        Menu {
            ForEach(Self.destinations) { folder in
                Button {
                    ui.perform(.move(folder), on: rows, model: model)
                } label: {
                    Label(folder.title, systemImage: folder.systemImage)
                }
                .disabled(rows.allSatisfy { row in row.messages.allSatisfy { $0.folder == folder } }
                          || (folder == .archive && !ui.canArchive(rows)))
            }
        } label: {
            Label("Move to", systemImage: "folder")
        }
    }
}
