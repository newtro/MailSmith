import SwiftUI

struct AISettingsTab: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(Settings.autoTriageKey) private var autoTriage = false
    @State private var task: Task<Void, Never>?
    @State private var working: Working?
    @State private var error: String?

    enum Working { case signIn, signOut }

    private var isReady: Bool {
        if case .ready = model.aiStatus { return true }
        return false
    }

    var body: some View {
        Form {
            Section("Status") {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: isReady ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(isReady ? Color.green : Color.secondary)
                    Text(statusText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Check Again") { Task { await model.refreshAIStatus() } }
                        .disabled(working != nil)
                }
                HStack(spacing: 8) {
                    if let working {
                        ProgressView().controlSize(.small)
                        Text(working == .signIn ? "Waiting for ChatGPT sign-in in your browser…" : "Signing out…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if working == .signIn {
                            Button("Cancel", role: .cancel) { cancel() }
                        }
                    } else {
                        Button("Sign In with ChatGPT") { run(.signIn) }
                        Button("Sign Out") { run(.signOut) }
                            .disabled(!isReady)
                        Spacer()
                    }
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Section {
                Toggle("Triage new inbox mail automatically", isOn: $autoTriage)
            } footer: {
                Text("After each check for new mail, untriaged inbox messages are classified and summarized. The sender, subject and preview of each message are sent to the AI engine.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .task { await model.refreshAIStatus() }
        .onDisappear { task?.cancel() }
    }

    private var statusText: String {
        switch model.aiStatus {
        case .ready(let what): return what
        case .unavailable(let why): return why
        }
    }

    private func cancel() {
        task?.cancel()
        task = nil
        working = nil
    }

    private func run(_ what: Working) {
        guard task == nil else { return }
        error = nil
        working = what
        task = Task {
            do {
                switch what {
                case .signIn: try await CodexEngine.signIn()
                case .signOut: try await CodexEngine.signOut()
                }
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    self.error = error.localizedDescription
                }
            }
            guard !Task.isCancelled else { return }
            await model.refreshAIStatus()
            task = nil
            working = nil
        }
    }
}
