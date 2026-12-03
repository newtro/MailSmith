import SwiftUI

/// Add an account, or sign in again to one whose credentials stopped
/// working (which keeps the account, its id and its cached mail).
struct AddAccountSheet: View {
    let request: AccountSheetRequest

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings

    @State private var kind: ProviderKind
    @State private var server: String
    @State private var email: String
    @State private var password = ""
    @State private var task: Task<Void, Never>?
    @State private var error: String?
    @State private var needsGmailSetup = false
    @FocusState private var focus: Field?

    enum Field { case server, email, password }

    static let defaultRemailServer = "https://mail.remail.foo"

    init(request: AccountSheetRequest) {
        self.request = request
        switch request {
        case .add:
            _kind = State(initialValue: .gmail)
            _server = State(initialValue: Self.defaultRemailServer)
            _email = State(initialValue: "")
        case .reauth(let account):
            _kind = State(initialValue: account.kind)
            _server = State(initialValue: account.serverURL?.absoluteString ?? Self.defaultRemailServer)
            _email = State(initialValue: account.email)
        }
    }

    private var existing: Account? {
        if case .reauth(let account) = request { return account }
        return nil
    }

    private var isWorking: Bool { task != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(existing == nil ? "Add Account" : "Sign In Again")
                    .font(.title3.weight(.semibold))
                if let existing {
                    Text("\(existing.email) — \(existing.kind.displayName)")
                        .foregroundStyle(.secondary)
                }
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 8)

            Form {
                if existing == nil {
                    Picker("Provider", selection: $kind) {
                        ForEach(ProviderKind.allCases, id: \.self) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .disabled(isWorking)
                }
                switch kind {
                case .gmail: gmailFields
                case .remail: remailFields
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            if let error {
                VStack(alignment: .leading, spacing: 8) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if needsGmailSetup {
                        Button("Open Settings…") {
                            dismiss()
                            openSettings()
                        }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 10)
            }

            Divider()
            HStack {
                if isWorking {
                    ProgressView().controlSize(.small)
                    Text(kind == .gmail ? "Waiting for Google sign-in in your browser…" : "Signing in…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(isWorking ? "Cancel" : "Close", role: .cancel) {
                    if isWorking { cancel() } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                Button(kind == .gmail ? "Sign In with Google" : "Sign In") { signIn() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || !canSubmit)
            }
            .padding(14)
        }
        .frame(width: 460)
        .onChange(of: kind) {
            error = nil
            needsGmailSetup = false
        }
        .onDisappear { task?.cancel() }
    }

    @ViewBuilder
    private var gmailFields: some View {
        Text("Google opens in your browser to ask for permission. MailSmith never sees your Google password.")
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var remailFields: some View {
        TextField("Server", text: $server, prompt: Text(Self.defaultRemailServer))
            .focused($focus, equals: .server)
            .disabled(isWorking)
            .autocorrectionDisabled()
        TextField("Email", text: $email, prompt: Text("you@example.com"))
            .focused($focus, equals: .email)
            .textContentType(.username)
            .disabled(isWorking || existing != nil)
            .autocorrectionDisabled()
        SecureField("Password", text: $password)
            .focused($focus, equals: .password)
            .textContentType(.password)
            .disabled(isWorking)
            .onSubmit { if canSubmit { signIn() } }
    }

    private var serverURL: URL? { Self.serverURL(from: server) }

    /// An http(s) URL with a host; a bare host name gets `https://`.
    static func serverURL(from raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private var canSubmit: Bool {
        switch kind {
        case .gmail: return true
        case .remail:
            return serverURL != nil && !password.isEmpty
                && Recipients.isValidEmail(email.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func cancel() {
        task?.cancel()
        task = nil
    }

    private func signIn() {
        guard task == nil, canSubmit else { return }
        error = nil
        needsGmailSetup = false
        let kind = kind
        let existing = existing
        let server = serverURL
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = password
        task = Task {
            do {
                let account: Account
                switch kind {
                case .gmail:
                    account = try await (existing == nil ? GmailAuth.signIn() : GmailAuth.signIn(reusing: existing))
                case .remail:
                    guard let server else { return }
                    account = try await (existing == nil
                        ? RemailAuth.signIn(server: server, email: email, password: password)
                        : RemailAuth.signIn(server: server, email: email, password: password, replacing: existing))
                }
                // A sign-in that finishes after Cancel is not added.
                guard !Task.isCancelled else { return }
                await model.addAccount(account)
                UIState.shared.forgetAddresses(accountID: account.id)
                task = nil
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                task = nil
                if error is CancellationError { return }
                if case MailError.notConfigured = error { needsGmailSetup = kind == .gmail }
                self.error = error.localizedDescription
            }
        }
    }
}
