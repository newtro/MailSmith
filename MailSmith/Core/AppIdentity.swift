import Foundation

/// Which build this is. Debug builds are "MailSmith Dev" with their own bundle id, so
/// everything keyed off it (defaults, Keychain items, the mail cache) stays apart from
/// the installed app's.
enum AppIdentity {
    static let releaseBundleID = "ai.johnnycode.mailsmith"

    static let bundleID = Bundle.main.bundleIdentifier ?? releaseBundleID

    static var isRelease: Bool { bundleID == releaseBundleID }

    /// Folder under Application Support.
    static var dataFolderName: String { isRelease ? "MailSmith" : "MailSmith Dev" }
}
