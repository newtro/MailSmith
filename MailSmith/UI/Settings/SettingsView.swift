import SwiftUI

/// The Settings window.
struct SettingsView: View {
    var body: some View {
        TabView {
            AccountsSettingsTab()
                .tabItem { Label("Accounts", systemImage: "person.crop.circle") }
            GmailSettingsTab()
                .tabItem { Label("Gmail", systemImage: "envelope") }
            AISettingsTab()
                .tabItem { Label("AI", systemImage: "sparkles") }
            PrivacySettingsTab()
                .tabItem { Label("Privacy", systemImage: "hand.raised") }
        }
        .frame(width: 540)
        .frame(minHeight: 320)
    }
}
