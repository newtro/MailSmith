import SwiftUI

struct GmailSettingsTab: View {
    @AppStorage(Settings.gmailClientIDKey) private var clientID = ""
    @AppStorage(Settings.gmailClientSecretKey) private var clientSecret = ""

    var body: some View {
        Form {
            Section {
                TextField("Client ID", text: $clientID, prompt: Text("…apps.googleusercontent.com"))
                    .autocorrectionDisabled()
                    .onChange(of: clientID) {
                        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed != clientID { clientID = trimmed }
                    }
                SecureField("Client Secret (optional)", text: $clientSecret)
                    .onChange(of: clientSecret) {
                        let trimmed = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed != clientSecret { clientSecret = trimmed }
                    }
            } header: {
                Text("Google OAuth Client")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("In Google Cloud Console, enable the Gmail API, then create an OAuth client of type “Desktop app” under APIs & Services → Credentials.")
                    Text("Paste its client ID here (and its secret, if Google issued one), then add your Gmail accounts from the Accounts tab.")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }
}
