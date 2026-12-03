import SwiftUI

struct PrivacySettingsTab: View {
    @AppStorage(Settings.loadRemoteImagesKey) private var loadRemoteImages = false

    var body: some View {
        Form {
            Section {
                Toggle("Load remote images automatically", isOn: $loadRemoteImages)
            } footer: {
                Text("Remote images can tell a sender that you opened their message, when, and roughly where. When this is off, each message offers a Load Remote Images button instead.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }
}
