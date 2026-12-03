import SwiftUI
import UniformTypeIdentifiers

/// One address the user can send from, and the account it belongs to.
struct SenderOption: Identifiable, Hashable {
    var accountID: String
    var address: EmailAddress
    var id: String { accountID + "|" + address.email.lowercased() }
}

/// The root of a compose window. The scene hands over a draft id; the draft
/// itself waits in `UIState` (it is not something to encode into a scene value).
struct ComposeWindow: View {
    let draftID: UUID?
    @State private var draft: ComposeDraft?

    var body: some View {
        Group {
            if let draft {
                ComposeView(draft: draft)
            } else {
                Color.clear
            }
        }
        .frame(minWidth: 520, minHeight: 420)
        .onAppear {
            if draft == nil {
                draft = draftID.flatMap { UIState.shared.takeDraft($0) } ?? ComposeDraft()
            }
        }
    }
}

struct ComposeView: View {
    let draft: ComposeDraft

    @EnvironmentObject private var model: AppModel
    @ObservedObject private var ui = UIState.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.controlActiveState) private var controlActiveState

    @State private var senders: [SenderOption] = []
    @State private var senderID: String?
    @State private var to: [RecipientToken]
    @State private var cc: [RecipientToken]
    @State private var bcc: [RecipientToken]
    @State private var toText = ""
    @State private var ccText = ""
    @State private var bccText = ""
    @State private var showCcBcc: Bool
    @State private var subject: String
    @State private var bodyText: String
    @State private var attachments: [OutgoingAttachment] = []
    @State private var loadingForwarded = false
    @State private var isSending = false
    @State private var error: String?
    @State private var confirmDiscard = false
    @State private var confirmNoSubject = false
    @State private var allowClose = false
    @State private var showFileImporter = false
    @State private var isDropTarget = false
    @FocusState private var focus: Field?

    enum Field { case subject, body }

    init(draft: ComposeDraft) {
        self.draft = draft
        _to = State(initialValue: draft.to.map { RecipientToken(raw: $0.formatted, address: $0) })
        _cc = State(initialValue: draft.cc.map { RecipientToken(raw: $0.formatted, address: $0) })
        _bcc = State(initialValue: draft.bcc.map { RecipientToken(raw: $0.formatted, address: $0) })
        _showCcBcc = State(initialValue: !draft.cc.isEmpty || !draft.bcc.isEmpty)
        _subject = State(initialValue: draft.subject)
        _bodyText = State(initialValue: draft.body)
    }

    private var sender: SenderOption? { senders.first { $0.id == senderID } }

    private var windowTitle: String {
        let trimmed = subject.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "New Message" : trimmed
    }

    /// Whether closing would lose something the user (or the AI, at their
    /// request) wrote.
    private var isDirty: Bool {
        if draft.hasUnsavedContent { return true }
        if !attachments.isEmpty && draft.forwardedAttachments.isEmpty { return true }
        if attachments.count != draft.forwardedAttachments.count && !loadingForwarded { return true }
        if !toText.isEmpty || !ccText.isEmpty || !bccText.isEmpty { return true }
        if to.compactMap(\.address) != draft.to || to.contains(where: { !$0.isValid }) { return true }
        if cc.compactMap(\.address) != draft.cc || cc.contains(where: { !$0.isValid }) { return true }
        if bcc.compactMap(\.address) != draft.bcc || bcc.contains(where: { !$0.isValid }) { return true }
        return subject != draft.subject || bodyText != draft.body
    }

    var body: some View {
        VStack(spacing: 0) {
            headerFields
            Divider()
            if let error {
                errorBar(error)
                Divider()
            }
            TextEditor(text: $bodyText)
                .font(.body)
                .scrollContentBackground(.hidden)
                .focused($focus, equals: .body)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .accessibilityLabel("Message body")
            if !attachments.isEmpty || loadingForwarded {
                Divider()
                attachmentStrip
            }
        }
        .background(.background)
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            addFiles(urls)
            return !urls.isEmpty
        } isTargeted: { isDropTarget = $0 }
        .navigationTitle(windowTitle)
        .toolbar { toolbar }
        .disabled(isSending)
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): addFiles(urls)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .confirmationDialog("Discard this message?", isPresented: $confirmDiscard) {
            Button("Discard", role: .destructive) { close() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("The message has not been sent and will be lost.")
        }
        .confirmationDialog("Send without a subject?", isPresented: $confirmNoSubject) {
            Button("Send Anyway") { Task { await send(skipSubjectCheck: true) } }
            Button("Cancel", role: .cancel) { focus = .subject }
        }
        .background(WindowCloseGuard(shouldClose: {
            if allowClose || !isDirty { return true }
            if !isSending { confirmDiscard = true }
            return false
        }))
        .task { await prepare() }
        .onChange(of: controlActiveState) { ui.composeWindowIsKey = controlActiveState == .key }
        .onAppear {
            ui.composeWindowIsKey = true
            ComposeRegistry.shared.set(draft.id, hasUnsentContent: isDirty || isSending)
        }
        .onChange(of: isDirty || isSending) {
            ComposeRegistry.shared.set(draft.id, hasUnsentContent: isDirty || isSending)
        }
        .onDisappear {
            ui.composeWindowIsKey = false
            ComposeRegistry.shared.set(draft.id, hasUnsentContent: false)
        }
    }

    // MARK: Header

    private var headerFields: some View {
        VStack(spacing: 0) {
            fieldRow("To:") {
                HStack(alignment: .top) {
                    RecipientField(label: "To", tokens: $to, text: $toText)
                    if !showCcBcc {
                        Button("Cc/Bcc") { showCcBcc = true }
                            .buttonStyle(.link)
                            .font(.callout)
                    }
                }
            }
            if showCcBcc {
                Divider().padding(.leading, 12)
                fieldRow("Cc:") { RecipientField(label: "Cc", tokens: $cc, text: $ccText) }
                Divider().padding(.leading, 12)
                fieldRow("Bcc:") { RecipientField(label: "Bcc", tokens: $bcc, text: $bccText) }
            }
            Divider().padding(.leading, 12)
            fieldRow("Subject:") {
                TextField("Subject", text: $subject, prompt: Text(""))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .focused($focus, equals: .subject)
                    .onSubmit { focus = .body }
            }
            Divider().padding(.leading, 12)
            fieldRow("From:") {
                if senders.isEmpty {
                    Text(model.accounts.isEmpty ? "No accounts" : "Loading addresses…")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("From", selection: $senderID) {
                        ForEach(senders) { option in
                            Text(senderLabel(option)).tag(Optional(option.id))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
            }
        }
    }

    private func senderLabel(_ option: SenderOption) -> String {
        let kind = model.account(option.accountID)?.kind.displayName
        let multipleAccounts = model.accounts.count > 1
        return multipleAccounts && kind != nil ? "\(option.address.formatted) — \(kind!)" : option.address.formatted
    }

    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func errorBar(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(message)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button {
                error = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.yellow.opacity(0.12))
    }

    // MARK: Attachments

    private var attachmentStrip: some View {
        let total = attachments.reduce(0) { $0 + $1.data.count }
        return VStack(alignment: .leading, spacing: 6) {
            FlowLayout(spacing: 6) {
                ForEach(Array(attachments.enumerated()), id: \.offset) { index, attachment in
                    HStack(spacing: 5) {
                        Image(systemName: AttachmentFiles.systemImage(mimeType: attachment.mimeType, filename: attachment.filename))
                            .foregroundStyle(.secondary)
                        Text(attachment.filename).lineLimit(1).truncationMode(.middle)
                        Text(AttachmentFiles.formattedSize(attachment.data.count)).foregroundStyle(.secondary)
                        Button {
                            attachments.remove(at: index)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Remove \(attachment.filename)")
                    }
                    .font(.callout)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .frame(maxWidth: 300)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                }
                if loadingForwarded {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Loading original attachments…").foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
            }
            if total > 25 * 1024 * 1024 {
                Label("Attachments total \(AttachmentFiles.formattedSize(total)). Many servers refuse mail over 25 MB.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func addFiles(_ urls: [URL]) {
        Task {
            var failures: [String] = []
            for url in urls {
                let loaded: OutgoingAttachment? = await Task.detached {
                    var isDirectory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                          !isDirectory.boolValue,
                          let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                    let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    return OutgoingAttachment(filename: url.lastPathComponent, mimeType: mime, data: data)
                }.value
                if let loaded {
                    attachments.append(loaded)
                } else {
                    failures.append(url.lastPathComponent)
                }
            }
            if !failures.isEmpty {
                error = "Could not attach \(failures.joined(separator: ", ")). Folders cannot be attached."
            }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                Task { await send(skipSubjectCheck: false) }
            } label: {
                if isSending {
                    ProgressView().controlSize(.small).accessibilityLabel("Sending")
                } else {
                    Label("Send", systemImage: "paperplane.fill")
                }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .help("Send message (⇧⌘D)")
            .disabled(isSending || senders.isEmpty)
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                showFileImporter = true
            } label: {
                Label("Attach", systemImage: "paperclip")
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .help("Attach files (⇧⌘A)")
        }
    }

    // MARK: Lifecycle

    private func prepare() async {
        focus = draft.mode == .reply || draft.mode == .replyAll ? .body : nil
        var options: [SenderOption] = []
        for account in model.accounts {
            let addresses = await model.sendAddresses(accountID: account.id)
            for address in addresses {
                let option = SenderOption(accountID: account.id, address: address)
                if !options.contains(where: { $0.id == option.id }) { options.append(option) }
            }
        }
        senders = options
        if senderID == nil || sender == nil {
            let inAccount = options.filter { $0.accountID == draft.accountID }
            let preferred = draft.from.flatMap { from in
                inAccount.first { $0.address.email.lowercased() == from.email.lowercased() }
            }
            senderID = (preferred ?? inAccount.first ?? options.first)?.id
        }
        await loadForwardedAttachments()
    }

    private func loadForwardedAttachments() async {
        guard let ref = draft.inReplyTo, !draft.forwardedAttachments.isEmpty, attachments.isEmpty else { return }
        loadingForwarded = true
        defer { loadingForwarded = false }
        var failed: [String] = []
        for info in draft.forwardedAttachments {
            do {
                let data = try await model.attachmentData(info, in: ref)
                attachments.append(OutgoingAttachment(filename: AttachmentFiles.safeFilename(info.filename),
                                                      mimeType: info.mimeType, data: data))
            } catch {
                failed.append(AttachmentFiles.safeFilename(info.filename))
            }
        }
        if !failed.isEmpty {
            error = "Could not include the original's attachment\(failed.count == 1 ? "" : "s"): \(failed.joined(separator: ", "))."
        }
    }

    private func send(skipSubjectCheck: Bool) async {
        guard !isSending else { return }
        RecipientField.commit(text: &toText, into: &to, keepTrailing: false)
        RecipientField.commit(text: &ccText, into: &cc, keepTrailing: false)
        RecipientField.commit(text: &bccText, into: &bcc, keepTrailing: false)

        guard let sender else {
            error = "Choose an address to send from."
            return
        }
        let invalid = (to + cc + bcc).filter { !$0.isValid }.map(\.raw)
        guard invalid.isEmpty else {
            if !cc.allSatisfy(\.isValid) || !bcc.allSatisfy(\.isValid) { showCcBcc = true }
            error = invalid.count == 1
                ? "“\(invalid[0])” is not a valid email address."
                : "These are not valid email addresses: \(invalid.joined(separator: ", "))."
            return
        }
        let toAddresses = Recipients.unique(to.compactMap(\.address))
        let ccAddresses = Recipients.unique(cc.compactMap(\.address))
        let bccAddresses = Recipients.unique(bcc.compactMap(\.address))
        guard !(toAddresses + ccAddresses + bccAddresses).isEmpty else {
            error = "Add at least one recipient."
            return
        }
        if loadingForwarded {
            error = "The original's attachments are still loading."
            return
        }
        if !skipSubjectCheck, subject.trimmingCharacters(in: .whitespaces).isEmpty {
            confirmNoSubject = true
            return
        }

        let message = draft.outgoing(
            accountID: sender.accountID, from: sender.address, to: toAddresses, cc: ccAddresses,
            bcc: bccAddresses, subject: subject.trimmingCharacters(in: .whitespaces), body: bodyText,
            attachments: attachments)
        isSending = true
        error = nil
        do {
            try await model.send(message)
            isSending = false
            close()
        } catch {
            isSending = false
            self.error = "Could not send: \(error.localizedDescription)"
        }
    }

    private func close() {
        allowClose = true
        dismiss()
    }
}
