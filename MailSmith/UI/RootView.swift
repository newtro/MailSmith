import SwiftUI

/// The main window: accounts and mailboxes, conversations, the open
/// conversation.
struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var ui = UIState.shared

    var body: some View {
        NavigationSplitView {
            SidebarView()
        } content: {
            ThreadListView()
                .navigationSplitViewColumnWidth(min: 300, ideal: 380, max: 640)
        } detail: {
            DetailView()
        }
        .frame(minWidth: 940, minHeight: 540)
        .overlay(alignment: .top) {
            if let message = model.errorMessage {
                ErrorBanner(message: message) { model.errorMessage = nil }
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.errorMessage)
        .sheet(item: $ui.accountSheet) { request in
            AddAccountSheet(request: request)
        }
        .sheet(item: $ui.labelSheet) { request in
            NewLabelSheet(request: request)
        }
        .confirmationDialog(
            ui.pendingDeleteDrafts.count == 1 ? "Delete this draft?" : "Delete \(ui.pendingDeleteDrafts.count) drafts?",
            isPresented: Binding(get: { !ui.pendingDeleteDrafts.isEmpty },
                                 set: { if !$0 { ui.pendingDeleteDrafts = [] } })
        ) {
            Button("Delete", role: .destructive) { ui.confirmDeleteDrafts(model: model) }
            Button("Cancel", role: .cancel) { ui.pendingDeleteDrafts = [] }
        } message: {
            Text("This cannot be undone.")
        }
    }
}

/// `model.errorMessage`, shown until dismissed.
struct ErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .lineLimit(4)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.callout.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .keyboardShortcut(.cancelAction)
            .help("Dismiss")
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: 560)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Error: \(message)")
    }
}
