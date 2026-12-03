import SwiftUI

/// One message of a conversation: a one-line summary when collapsed, the
/// full header, body and attachments when expanded.
struct MessageCard: View {
    let message: ThreadMessage
    let isExpanded: Bool
    let onToggle: () -> Void
    let onRetry: () -> Void
    let onCompose: (ComposeMode) -> Void
    let onComposeTo: (URL) -> Void

    @EnvironmentObject private var model: AppModel
    @State private var showDetails = false

    private var summary: MessageSummary { message.summary }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isExpanded {
                Divider().padding(.vertical, 10)
                content
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator.opacity(0.6)))
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if !summary.isRead {
                        Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                            .accessibilityLabel("Unread")
                    }
                    Text(summary.from.shortName)
                        .font(.headline)
                        .lineLimit(1)
                    // The name is whatever the sender typed; the address is
                    // the identity, so it is always on screen beside it.
                    if summary.from.name != nil {
                        Text(summary.from.email)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                if isExpanded {
                    recipients
                } else {
                    Text(summary.snippet)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if summary.hasAttachments && !isExpanded {
                Image(systemName: "paperclip").foregroundStyle(.secondary).font(.callout)
                    .accessibilityLabel("Has attachments")
            }
            Text(isExpanded ? RelativeDate.full(summary.date) : RelativeDate.string(for: summary.date))
                .font(.callout)
                .foregroundStyle(.secondary)
                .help(RelativeDate.full(summary.date))
            if isExpanded {
                Menu {
                    Button("Reply") { onCompose(.reply) }
                    Button("Reply All") { onCompose(.replyAll) }
                    Button("Forward") { onCompose(.forward) }
                } label: {
                    Image(systemName: "arrowshape.turn.up.left")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Reply to this message")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(isExpanded ? "Collapses this message" : "Expands this message")
    }

    @ViewBuilder
    private var recipients: some View {
        let cc = message.body?.cc ?? []
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(recipientLine("To", summary.to, detailed: showDetails))
                    .lineLimit(showDetails ? nil : 1)
                if !summary.to.isEmpty || !cc.isEmpty {
                    Button(showDetails ? "Hide" : "Details") { showDetails.toggle() }
                        .buttonStyle(.link)
                }
            }
            if !cc.isEmpty {
                Text(recipientLine("Cc", cc, detailed: showDetails))
                    .lineLimit(showDetails ? nil : 1)
            }
            if showDetails, let replyTo = message.body?.replyTo, !replyTo.isEmpty {
                Text(recipientLine("Reply-To", replyTo, detailed: true))
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
    }

    private func recipientLine(_ label: String, _ addresses: [EmailAddress], detailed: Bool) -> String {
        if addresses.isEmpty { return "\(label): —" }
        return "\(label): " + addresses.map { detailed ? $0.formatted : $0.shortName }.joined(separator: ", ")
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let body = message.body {
            VStack(alignment: .leading, spacing: 12) {
                MessageBodyView(
                    message: message, mailBody: body,
                    loadAttachment: { attachment in
                        try? await model.attachmentData(attachment, in: summary.ref)
                    },
                    onComposeTo: onComposeTo)
                let listed = InlineImages.listed(body)
                if !listed.isEmpty {
                    AttachmentChips(attachments: listed, ref: summary.ref)
                }
            }
        } else if let error = message.loadError {
            HStack(spacing: 10) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Try Again", action: onRetry)
            }
            .font(.callout)
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 40)
        }
    }
}
