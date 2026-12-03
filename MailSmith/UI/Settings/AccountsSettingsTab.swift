import SwiftUI

struct AccountsSettingsTab: View {
    @EnvironmentObject private var model: AppModel
    @State private var sheet: AccountSheetRequest?
    @State private var removing: Account?

    var body: some View {
        Form {
            Section {
                if model.accounts.isEmpty {
                    Text("No accounts yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.accounts) { account in
                    row(account)
                }
            } footer: {
                HStack {
                    Spacer()
                    Button("Add Account…") { sheet = .add }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $sheet) { AddAccountSheet(request: $0) }
        .confirmationDialog(
            "Remove \(removing?.email ?? "this account")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { account in
            Button("Remove Account", role: .destructive) {
                Task { await model.removeAccount(account.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its mail is removed from this Mac and its sign-in is forgotten. Nothing is deleted on the server.")
        }
    }

    private func row(_ account: Account) -> some View {
        let needsSignIn = model.accountsNeedingSignIn.contains(account.id)
        return HStack(spacing: 10) {
            AccountDot(account: account, size: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.email)
                HStack(spacing: 4) {
                    Text(account.displayName.isEmpty ? account.kind.displayName
                         : "\(account.displayName) — \(account.kind.displayName)")
                    if account.kind == .remail, let host = account.serverURL?.host {
                        Text("(\(host))")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                if needsSignIn {
                    Label("Sign-in expired", systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .font(.callout)
                }
            }
            Spacer()
            Button("Sign In Again…") { sheet = .reauth(account) }
                .buttonStyle(needsSignIn ? AnyButtonStyle(.borderedProminent) : AnyButtonStyle(.bordered))
            Button("Remove…", role: .destructive) { removing = account }
        }
        .padding(.vertical, 2)
    }
}

/// Lets a call site choose between two built-in button styles.
struct AnyButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView

    init<S: PrimitiveButtonStyle>(_ style: S) {
        make = { AnyView(style.makeBody(configuration: $0)) }
    }

    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}
