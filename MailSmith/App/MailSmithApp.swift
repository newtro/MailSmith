import SwiftUI

@main
struct MailSmithApp: App {
    @NSApplicationDelegateAdaptor(MailSmithAppDelegate.self) private var appDelegate
    @StateObject private var model: AppModel

    init() {
        let store: MailStore
        do {
            store = try MailStore(path: try MailStore.defaultPath())
        } catch {
            // A broken cache must not stop the app from opening; fall back to memory.
            store = try! MailStore(path: nil)
        }
        _model = StateObject(wrappedValue: AppModel(store: store, ai: CodexEngine()))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .task { await model.start() }
        }
        .commands { MailCommands(model: model) }

        WindowGroup("New Message", id: UIState.composeWindowID, for: UUID.self) { $draftID in
            ComposeWindow(draftID: draftID)
                .environmentObject(model)
        }
        .defaultSize(width: 660, height: 580)
        .restorationBehavior(.disabled)

        SwiftUI.Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}
