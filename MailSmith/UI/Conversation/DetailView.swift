import SwiftUI

/// The detail column: the selected conversation, or what to say when there
/// is none or several. Its toolbar acts on whatever is selected.
struct DetailView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var ui = UIState.shared
    @Environment(\.openWindow) private var openWindow

    private var rows: [ThreadRow] { ui.selectedRows(in: model) }

    var body: some View {
        let rows = rows
        Group {
            if rows.count == 1, let row = rows.first {
                ConversationView(row: row)
                    .id(row.id)
            } else if rows.count > 1 {
                ContentUnavailableView("\(rows.count) Conversations Selected", systemImage: "tray.full")
            } else {
                ContentUnavailableView("No Conversation Selected", systemImage: "envelope.open")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationSplitViewColumnWidth(min: 380, ideal: 620)
        .toolbar { toolbar(rows) }
    }

    @ToolbarContentBuilder
    private func toolbar(_ rows: [ThreadRow]) -> some ToolbarContent {
        let none = rows.isEmpty
        let single = rows.count == 1
        ToolbarItemGroup {
            Button {
                ui.composeForSelection(.reply, model: model, openWindow: openWindow)
            } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
            .help("Reply (⌘R)")
            .disabled(!single)
            Button {
                ui.composeForSelection(.replyAll, model: model, openWindow: openWindow)
            } label: {
                Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
            }
            .help("Reply All (⇧⌘R)")
            .disabled(!single)
            Button {
                ui.composeForSelection(.forward, model: model, openWindow: openWindow)
            } label: {
                Label("Forward", systemImage: "arrowshape.turn.up.right")
            }
            .help("Forward (⇧⌘F)")
            .disabled(!single)
        }
        ToolbarItem { Spacer() }
        ToolbarItemGroup {
            Button {
                ui.perform(.move(.archive), on: rows, model: model)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
            .help("Archive (⌃⌘A)")
            .disabled(none || !ui.canArchive(rows))
            Button {
                ui.delete(rows, model: model)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .help("Move to Trash (⌘⌫)")
            .disabled(!ui.canDelete(rows, model: model))
            Menu {
                ForEach(MoveMenu.destinations) { folder in
                    Button {
                        ui.perform(.move(folder), on: rows, model: model)
                    } label: {
                        Label(folder.title, systemImage: folder.systemImage)
                    }
                    .disabled(rows.allSatisfy { row in row.messages.allSatisfy { $0.folder == folder } })
                }
            } label: {
                Label("Move to", systemImage: "folder")
            }
            .help("Move to another mailbox")
            .disabled(none)
            LabelMenu(rows: rows, model: model)
                .help(LabelMenu.help(for: rows, model: model))
        }
        ToolbarItemGroup {
            let anyUnread = rows.contains { $0.isUnread }
            Button {
                ui.toggleRead(rows, model: model)
            } label: {
                Label(anyUnread ? "Mark as Read" : "Mark as Unread",
                      systemImage: anyUnread ? "envelope.open" : "envelope.badge")
            }
            .help(anyUnread ? "Mark as Read (⇧⌘U)" : "Mark as Unread (⇧⌘U)")
            .disabled(none)
            let allStarred = !none && rows.allSatisfy(\.isStarred)
            Button {
                ui.toggleStar(rows, model: model)
            } label: {
                Label(allStarred ? "Remove Star" : "Star", systemImage: allStarred ? "star.fill" : "star")
            }
            .help(allStarred ? "Remove Star" : "Star")
            .disabled(none)
        }
    }
}
