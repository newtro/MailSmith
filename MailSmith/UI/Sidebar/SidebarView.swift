import SwiftUI

/// The sidebar: which accounts, which folder, which filter — and, at the
/// bottom, what the app is doing.
struct SidebarView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var ui = UIState.shared
    @Environment(\.openSettings) private var openSettings

    private var scopeUnread: Int {
        switch model.scope {
        case .all: return model.totalUnread
        case .account(let id): return model.unreadCounts[id] ?? 0
        }
    }

    var body: some View {
        List {
            Section("Accounts") {
                SidebarRow(title: "All Inboxes", systemImage: "tray.2",
                           badge: model.totalUnread, isSelected: model.scope == .all) {
                    model.scope = .all
                }
                ForEach(model.accounts) { account in
                    accountRow(account)
                }
                Button {
                    ui.accountSheet = .add
                } label: {
                    Label("Add Account…", systemImage: "plus")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Section("Mailboxes") {
                ForEach(FolderRole.allCases) { folder in
                    SidebarRow(title: folder.title, systemImage: folder.systemImage,
                               badge: folder == .inbox ? scopeUnread : 0,
                               isSelected: model.folder == folder) {
                        model.folder = folder
                    }
                }
                SidebarRow(title: "Starred Only", systemImage: model.starredOnly ? "star.fill" : "star",
                           iconTint: model.starredOnly ? .yellow : nil,
                           isSelected: model.starredOnly) {
                    model.starredOnly.toggle()
                }
                .help("Show only starred mail in the selected mailbox")
                .accessibilityAddTraits(.isToggle)
            }

            if model.folder == .inbox {
                Section("Triage") {
                    SidebarRow(title: "Everything", systemImage: "line.3.horizontal.decrease.circle",
                               isSelected: model.categoryFilter == nil) {
                        model.categoryFilter = nil
                    }
                    ForEach(TriageCategory.allCases) { category in
                        SidebarRow(title: category.title, systemImage: category.systemImage,
                                   iconTint: category.tint,
                                   isSelected: model.categoryFilter == category) {
                            model.categoryFilter = category
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { status }
        .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
    }

    private func accountRow(_ account: Account) -> some View {
        let needsSignIn = model.accountsNeedingSignIn.contains(account.id)
        return SidebarRow(title: account.email, badge: model.unreadCounts[account.id] ?? 0,
                          isSelected: model.scope == .account(account.id),
                          leading: { AccountDot(account: account, size: 9).frame(width: 18) },
                          trailing: {
                              if needsSignIn {
                                  Button {
                                      ui.accountSheet = .reauth(account)
                                  } label: {
                                      Image(systemName: "exclamationmark.triangle.fill")
                                          .foregroundStyle(.yellow)
                                  }
                                  .buttonStyle(.plain)
                                  .help("Sign in again to \(account.email)")
                                  .accessibilityLabel("Sign in again to \(account.email)")
                              }
                          }) {
            model.scope = .account(account.id)
        }
        .help(account.displayName.isEmpty
              ? "\(account.email) — \(account.kind.displayName)"
              : "\(account.displayName) <\(account.email)> — \(account.kind.displayName)")
        .contextMenu {
            if needsSignIn {
                Button("Sign In Again…") { ui.accountSheet = .reauth(account) }
            }
            Button("Account Settings…") { openSettings() }
        }
    }

    // MARK: Status

    private var status: some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider()
            HStack(spacing: 6) {
                if model.isSyncing {
                    ProgressView().controlSize(.small)
                    Text("Checking for mail…")
                } else if !model.accountsNeedingSignIn.isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(model.accountsNeedingSignIn.count == 1
                         ? "1 account needs sign-in" : "\(model.accountsNeedingSignIn.count) accounts need sign-in")
                } else if model.accounts.isEmpty {
                    Image(systemName: "person.crop.circle.badge.plus")
                    Text("No accounts")
                } else {
                    Image(systemName: "checkmark.circle")
                    Text("Up to date")
                }
            }
            .padding(.horizontal, 12)
            Button {
                openSettings()
            } label: {
                HStack(spacing: 6) {
                    if model.isTriaging {
                        ProgressView().controlSize(.small)
                        Text("Triaging inbox…")
                    } else {
                        Image(systemName: "sparkles")
                        Text(aiLine).lineLimit(1).truncationMode(.tail)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(aiHelp)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.clear)
    }

    private var aiLine: String {
        switch model.aiStatus {
        case .ready: return "AI ready"
        case .unavailable: return "AI unavailable"
        }
    }

    private var aiHelp: String {
        switch model.aiStatus {
        case .ready(let what): return "\(what). Click to open Settings."
        case .unavailable(let why): return "\(why) Click to open Settings."
        }
    }
}

/// A sidebar row that acts on click and shows whether its filter is active.
/// The sidebar expresses several independent choices at once (accounts,
/// mailbox, starred, triage), so each section highlights its own active row
/// rather than the list holding one selection.
struct SidebarRow<Leading: View, Trailing: View>: View {
    let title: String
    var badge: Int = 0
    let isSelected: Bool
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                leading()
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                trailing()
                if badge > 0 {
                    Text("\(badge)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("\(badge) unread")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fontWeight(isSelected ? .semibold : .regular)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.primary.opacity(0.11) : Color.clear)
                .padding(.horizontal, 10))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension SidebarRow where Leading == SidebarIcon, Trailing == EmptyView {
    init(title: String, systemImage: String, iconTint: Color? = nil, badge: Int = 0,
         isSelected: Bool, action: @escaping () -> Void) {
        self.init(title: title, badge: badge, isSelected: isSelected,
                  leading: { SidebarIcon(systemImage: systemImage, tint: iconTint) },
                  trailing: { EmptyView() }, action: action)
    }
}

struct SidebarIcon: View {
    let systemImage: String
    var tint: Color?

    var body: some View {
        Image(systemName: systemImage)
            .foregroundStyle(tint ?? Color.accentColor)
            .frame(width: 18)
            .accessibilityHidden(true)
    }
}
