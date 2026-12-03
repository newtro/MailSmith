import SwiftUI

/// The open conversation: every message oldest to newest, older ones
/// collapsed, the newest expanded.
struct ConversationView: View {
    let row: ThreadRow

    @EnvironmentObject private var model: AppModel
    @ObservedObject private var ui = UIState.shared
    @Environment(\.openWindow) private var openWindow
    @State private var messages: [ThreadMessage] = []
    @State private var loadedRowID: String?
    @State private var isLoading = false
    @State private var expanded: Set<MessageRef> = []
    @Environment(\.controlActiveState) private var controlActiveState
    /// Unread messages that arrived while nobody was looking (the app in the
    /// background, or another window in front). Read once the reader is back.
    @State private var pendingRead: [MessageRef] = []

    /// Reloads when the conversation changes or gains/loses a message, not
    /// when a flag flips.
    private var loadKey: String {
        row.id + "|" + row.refs.map(\.id).sorted().joined(separator: ",")
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    heading
                    if messages.isEmpty {
                        if isLoading {
                            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                        } else {
                            Text("This conversation is no longer in the local cache.")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 120)
                        }
                    }
                    ForEach(messages) { message in
                        MessageCard(
                            message: message,
                            isExpanded: expanded.contains(message.id),
                            onToggle: { toggle(message.id) },
                            onRetry: { Task { await load(force: true) } },
                            onCompose: { mode in
                                ui.compose(mode, message: message, model: model, openWindow: openWindow)
                            },
                            onComposeTo: composeTo)
                            .id(message.id)
                    }
                    if !messages.isEmpty {
                        AIDraftBar(messages: messages)
                            .padding(.top, 6)
                            .padding(.horizontal, 2)
                    }
                }
                .padding(16)
                .frame(maxWidth: 900, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .task(id: loadKey) {
                await load(force: false)
                if let last = messages.last { proxy.scrollTo(last.id, anchor: .top) }
            }
            .onChange(of: controlActiveState) { markPendingRead() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                markPendingRead()
            }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(row.latest.subject.isEmpty ? "(No Subject)" : row.latest.subject)
                .font(.title2.weight(.semibold))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if let account = model.account(row.accountID) {
                    HStack(spacing: 5) {
                        AccountDot(account: account)
                        Text(account.email)
                    }
                }
                if messages.count > 1 {
                    Text("\(messages.count) messages")
                }
                if let triage = row.triage {
                    TriageChip(category: triage.category)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            labelLine
            if let triage = row.triage, !triage.summary.isEmpty {
                Label(triage.summary, systemImage: "sparkles")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 2)
        .padding(.bottom, 4)
    }

    /// The conversation's labels, each removable, and the menu that adds more.
    private var labelLine: some View {
        let labels = LabelDisplay.labels(on: row.messages, known: model.labels(for: row.accountID))
        return FlowLayout(spacing: 6, lineSpacing: 4) {
            ForEach(labels) { label in
                LabelChip(label: label, maxWidth: nil) {
                    ui.removeLabel(label, from: [row], model: model)
                }
            }
            LabelMenu(rows: [row], model: model)
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(.callout)
                .help("Add or remove labels")
        }
    }

    private func toggle(_ id: MessageRef) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    private func composeTo(_ url: URL) {
        guard let fields = Mailto.parse(url) else { return }
        var draft = ComposeDraft()
        draft.accountID = row.accountID
        draft.to = fields.to
        draft.cc = fields.cc
        draft.subject = fields.subject
        draft.body = fields.body
        ui.openCompose(draft, openWindow: openWindow)
    }

    private func load(force: Bool) async {
        let rowID = row.id
        let isNewRow = loadedRowID != rowID
        let alreadyShown = isNewRow ? [] : Set(messages.map(\.id))
        if isNewRow {
            messages = []
            expanded = []
            pendingRead = []
            ui.openConversation = nil
        }
        isLoading = true
        let loaded = await model.loadThread(accountID: row.accountID, threadID: row.threadID)
        guard !Task.isCancelled else { return }
        isLoading = false
        messages = loaded
        loadedRowID = rowID
        ui.openConversation = (rowID, loaded)

        if isNewRow {
            // Newest open, plus anything still unread; the rest collapsed.
            var open = Set(loaded.filter { !$0.summary.isRead }.map(\.id))
            if let last = loaded.last { open.insert(last.id) }
            expanded = open
        } else if let last = loaded.last, !messages.isEmpty {
            expanded.insert(last.id)
        }

        // Opening a conversation reads it. A message already on screen is
        // left alone, so one deliberately marked unread stays that way.
        let unread = loaded.filter { !$0.summary.isRead && !alreadyShown.contains($0.id) }.map(\.summary.ref)
        if !unread.isEmpty, !force {
            if isBeingRead {
                await model.perform(.markRead(true), on: unread)
            } else {
                pendingRead.append(contentsOf: unread.filter { !pendingRead.contains($0) })
            }
        }
    }

    /// Someone can be reading this: the app is frontmost and this window is key.
    private var isBeingRead: Bool {
        ConversationView.isBeingRead(appIsActive: NSApp.isActive, windowIsKey: controlActiveState == .key)
    }

    static func isBeingRead(appIsActive: Bool, windowIsKey: Bool) -> Bool {
        appIsActive && windowIsKey
    }

    private func markPendingRead() {
        guard isBeingRead, !pendingRead.isEmpty else { return }
        let refs = pendingRead
        pendingRead = []
        Task { await model.perform(.markRead(true), on: refs) }
    }
}
