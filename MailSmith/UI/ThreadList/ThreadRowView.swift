import SwiftUI

/// One conversation in the list.
struct ThreadRowView: View {
    let row: ThreadRow
    /// The account, shown as a colour dot — only in the unified view.
    let account: Account?
    let showAccount: Bool
    /// Sent and Drafts list who the mail is to, not who it is from.
    let showRecipients: Bool

    private var latest: MessageSummary { row.latest }

    private var who: String {
        if showRecipients {
            let names = latest.to.map(\.shortName)
            return names.isEmpty ? "(No Recipients)" : "To: " + names.joined(separator: ", ")
        }
        return latest.from.shortName
    }

    /// The display name is sender-controlled; the tooltip always carries the
    /// real address.
    private var whoTooltip: String {
        if showRecipients { return latest.to.map(\.formatted).joined(separator: ", ") }
        return latest.from.formatted
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(row.isUnread ? Color.accentColor : Color.clear)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(who)
                        .font(.headline.weight(row.isUnread ? .semibold : .regular))
                        .lineLimit(1)
                        .help(whoTooltip)
                    if row.messages.count > 1 {
                        Text("\(row.messages.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .background(.quaternary, in: Capsule())
                            .accessibilityLabel("\(row.messages.count) messages")
                    }
                    Spacer(minLength: 4)
                    if row.hasAttachments {
                        Image(systemName: "paperclip")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Has attachments")
                    }
                    if row.isStarred {
                        Image(systemName: "star.fill")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                            .accessibilityLabel("Starred")
                    }
                    Text(RelativeDate.string(for: latest.date))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(RelativeDate.full(latest.date))
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if showAccount {
                        AccountDot(account: account, size: 7)
                            .help(account?.email ?? "")
                    }
                    Text(latest.subject.isEmpty ? "(No Subject)" : latest.subject)
                        .font(.body)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let triage = row.triage {
                        TriageChip(category: triage.category)
                    }
                }
                if let summary = row.triage?.summary, !summary.isEmpty {
                    Label {
                        Text(summary)
                    } icon: {
                        Image(systemName: "sparkles")
                    }
                    .labelStyle(.titleAndIcon)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                } else {
                    Text(latest.snippet)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        if row.isUnread { parts.append("Unread") }
        parts.append(whoTooltip)
        parts.append(latest.subject.isEmpty ? "No subject" : latest.subject)
        parts.append(RelativeDate.string(for: latest.date))
        if row.isStarred { parts.append("Starred") }
        if row.hasAttachments { parts.append("Has attachments") }
        if let triage = row.triage { parts.append("Triage: \(triage.category.title). \(triage.summary)") }
        if showAccount, let account { parts.append("Account \(account.email)") }
        return parts.joined(separator: ", ")
    }
}
