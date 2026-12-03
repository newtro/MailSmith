import SwiftUI

/// "Draft reply with AI": an optional instruction, progress with Cancel, and
/// the result opened in a compose window above the quoted original.
struct AIDraftBar: View {
    let messages: [ThreadMessage]

    @EnvironmentObject private var model: AppModel
    @ObservedObject private var ui = UIState.shared
    @Environment(\.openWindow) private var openWindow
    @State private var instruction = ""
    @State private var task: Task<Void, Never>?
    @State private var error: String?

    private var isReady: Bool {
        if case .ready = model.aiStatus { return true }
        return false
    }

    private var unavailableReason: String? {
        if case .unavailable(let why) = model.aiStatus { return why }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                if task != nil {
                    ProgressView().controlSize(.small)
                    Text("Drafting a reply…")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel", role: .cancel) { cancel() }
                } else {
                    TextField("Instruction (optional) — e.g. decline politely", text: $instruction)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { if isReady { start() } }
                        .disabled(!isReady)
                    Button("Draft Reply with AI") { start() }
                        .disabled(!isReady || messages.isEmpty)
                        .help(unavailableReason ?? "Write a reply to the newest message and open it for editing")
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            } else if let unavailableReason {
                Text("AI is unavailable: \(unavailableReason)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .onDisappear { cancel() }
    }

    private func cancel() {
        task?.cancel()
        task = nil
    }

    private func start() {
        guard task == nil, let newest = messages.last else { return }
        error = nil
        let steer = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let thread = messages
        task = Task {
            let accountID = newest.summary.ref.accountID
            let own = await ui.ownAddresses(accountID: accountID, model: model)
            let addressedTo = Set((newest.summary.to + (newest.body?.cc ?? [])).map { $0.email.lowercased() })
            let sender = own.first { addressedTo.contains($0.email.lowercased()) }
                ?? own.first
                ?? EmailAddress(email: model.account(accountID)?.email ?? "")
            do {
                let text = try await model.draftReply(to: thread, sender: sender, instruction: steer.isEmpty ? nil : steer)
                guard !Task.isCancelled else { return }
                task = nil
                instruction = ""
                ui.compose(.reply, message: newest, prependText: text, model: model, openWindow: openWindow)
            } catch {
                guard !Task.isCancelled else { return }
                task = nil
                if error is CancellationError { return }
                if case AIError.cancelled = error { return }
                self.error = error.localizedDescription
            }
        }
    }
}
