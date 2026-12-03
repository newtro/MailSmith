import SwiftUI

/// The middle column: the conversations of the current scope and folder, or
/// the search results.
struct ThreadListView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var ui = UIState.shared
    @Environment(\.openWindow) private var openWindow
    @FocusState private var searchFocused: Bool

    private var query: String { model.searchText.trimmingCharacters(in: .whitespaces) }
    private var isSearching: Bool { !query.isEmpty }
    private var isUnified: Bool { model.scope == .all && model.accounts.count > 1 }
    /// The label whose mail the list shows instead of a folder.
    private var viewedLabel: MailLabel? { isSearching ? nil : model.labelFilter }

    private var aiReady: Bool {
        if case .ready = model.aiStatus { return true }
        return false
    }

    private var title: String {
        if isSearching { return "Search Results" }
        if let label = viewedLabel { return label.name }
        if model.starredOnly { return "Starred — \(model.folder.title)" }
        if model.folder == .inbox, let category = model.categoryFilter { return category.title }
        return model.folder.title
    }

    private var subtitle: String {
        let scopeName: String
        switch model.scope {
        case .all: scopeName = model.accounts.count == 1 ? (model.accounts.first?.email ?? "") : "All Accounts"
        case .account(let id): scopeName = model.account(id)?.email ?? ""
        }
        let count = model.threads.count
        return count == 0 ? scopeName : "\(scopeName) — \(count) conversation\(count == 1 ? "" : "s")"
    }

    var body: some View {
        Group {
            if model.accounts.isEmpty {
                noAccounts
            } else {
                list
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Search")
        .searchFocused($searchFocused)
        .onSubmit(of: .search) { searchServers() }
        .onChange(of: ui.searchFocusRequest) { searchFocused = true }
        .onChange(of: searchFocused) { ui.isSearchFocused = searchFocused }
        .onChange(of: model.threads) { ui.pruneSelection(in: model) }
        .toolbar { toolbar }
    }

    // MARK: List

    /// Sent and Drafts list who the mail is to. A label view mixes folders,
    /// so there it goes by where the row's newest message is.
    private func showsRecipients(_ row: ThreadRow) -> Bool {
        if isSearching { return false }
        let folder = viewedLabel == nil ? model.folder : row.latest.folder
        return folder == .sent || folder == .drafts
    }

    private var list: some View {
        let viewedLabel = viewedLabel
        let labelsByAccount = Dictionary(grouping: model.labels, by: \.accountID)
        return List(selection: $ui.selection) {
            ForEach(model.threads) { row in
                ThreadRowView(
                    row: row,
                    account: model.account(row.accountID),
                    showAccount: isUnified,
                    showRecipients: showsRecipients(row),
                    labels: LabelDisplay.chips(on: row.messages, known: labelsByAccount[row.accountID] ?? [],
                                               excluding: viewedLabel?.labelID),
                    folderBadge: LabelDisplay.folderBadge(for: row.latest.folder, inLabelView: viewedLabel != nil))
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        Button {
                            ui.toggleRead([row], model: model)
                        } label: {
                            Label(row.isUnread ? "Read" : "Unread",
                                  systemImage: row.isUnread ? "envelope.open" : "envelope.badge")
                        }
                        .tint(.blue)
                        Button {
                            ui.toggleStar([row], model: model)
                        } label: {
                            Label(row.isStarred ? "Unstar" : "Star", systemImage: row.isStarred ? "star.slash" : "star")
                        }
                        .tint(.yellow)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if row.messages.contains(where: { $0.folder != .trash }) {
                            Button(role: .destructive) {
                                ui.delete([row], model: model)
                            } label: {
                                Label("Trash", systemImage: "trash")
                            }
                        }
                        if ui.canArchive([row]) {
                            Button {
                                ui.perform(.move(.archive), on: [row], model: model)
                            } label: {
                                Label("Archive", systemImage: "archivebox")
                            }
                            .tint(.purple)
                        }
                    }
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: String.self) { ids in
            let rows = model.threads.filter { ids.contains($0.id) }
            if !rows.isEmpty {
                RowActionsMenu(rows: rows)
            }
        }
        .overlay {
            if model.threads.isEmpty { emptyState }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSearching && !model.threads.isEmpty { serverSearchBar }
        }
    }

    private var serverSearchBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if model.isSearchingServer {
                    ProgressView().controlSize(.small)
                    Text("Searching the server…").foregroundStyle(.secondary)
                } else {
                    Text("Showing mail on this Mac.").foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Search All Mail on Server", action: searchServers)
                        .buttonStyle(.link)
                }
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.bar)
    }

    private func searchServers() {
        guard isSearching, !model.isSearchingServer else { return }
        Task { await model.searchServers() }
    }

    // MARK: Empty states

    @ViewBuilder
    private var emptyState: some View {
        if isSearching {
            ContentUnavailableView {
                Label("No Results", systemImage: "magnifyingglass")
            } description: {
                Text("Nothing on this Mac matches “\(query)”.")
            } actions: {
                if model.isSearchingServer {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Search All Mail on Server", action: searchServers)
                }
            }
        } else if model.isSyncing {
            ContentUnavailableView {
                ProgressView()
            } description: {
                Text("Checking for mail…")
            }
        } else if let label = viewedLabel {
            ContentUnavailableView("No Mail Labelled “\(label.name)”", systemImage: "tag",
                                   description: Text("Mail you give this label appears here, whichever mailbox it is in."))
        } else if model.folder == .inbox, let category = model.categoryFilter {
            ContentUnavailableView(
                "Nothing in \(category.title)", systemImage: category.systemImage,
                description: Text(aiReady
                    ? "No triaged inbox mail is in this category. Run Triage Inbox to classify new mail."
                    : "Triage needs the AI engine. Set it up in Settings."))
        } else if model.starredOnly {
            ContentUnavailableView("No Starred Mail", systemImage: "star",
                                   description: Text("Starred mail in \(model.folder.title) appears here."))
        } else {
            ContentUnavailableView("\(model.folder.title) Is Empty", systemImage: model.folder.systemImage)
        }
    }

    private var noAccounts: some View {
        ContentUnavailableView {
            Label("Welcome to MailSmith", systemImage: "envelope")
        } description: {
            Text("Add a Gmail or Remail account to see all your mail in one place.")
        } actions: {
            Button("Add Account…") { ui.accountSheet = .add }
                .buttonStyle(.borderedProminent)
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem {
            Button {
                ui.newMessage(model: model, openWindow: openWindow)
            } label: {
                Label("New Message", systemImage: "square.and.pencil")
            }
            .help("Compose a new message (⌘N)")
            .disabled(model.accounts.isEmpty)
        }
        ToolbarItem {
            Button {
                model.refresh()
            } label: {
                Label("Get New Mail", systemImage: "arrow.clockwise")
            }
            .help("Check all accounts for new mail (⇧⌘N)")
            .disabled(model.accounts.isEmpty || model.isSyncing)
        }
        ToolbarItem {
            Button {
                model.runTriage()
            } label: {
                if model.isTriaging {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Triaging inbox")
                } else {
                    Label("Triage Inbox", systemImage: "sparkles")
                }
            }
            .help(triageHelp)
            .disabled(!aiReady || model.isTriaging || model.accounts.isEmpty)
        }
    }

    private var triageHelp: String {
        if model.isTriaging { return "Triaging the inbox…" }
        if case .unavailable(let why) = model.aiStatus { return "Triage is unavailable: \(why)" }
        return "Classify inbox mail with AI"
    }
}
