import SwiftUI

/// A message body with what the reader needs around it: the "load remote
/// images" affordance, inline-image resolution, quoted-text folding, and a
/// self-sizing frame.
struct MessageBodyView: View {
    let message: ThreadMessage
    let mailBody: MessageBody
    /// Fetches one inline part through the account's provider.
    let loadAttachment: (AttachmentInfo) async -> Data?
    let onComposeTo: (URL) -> Void

    @AppStorage(Settings.loadRemoteImagesKey) private var alwaysLoadRemoteImages = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var loadRemoteForThisMessage = false
    @State private var showQuoted = false
    @State private var height: CGFloat = 60
    @State private var rendered: Rendered?
    @State private var inlineImages: [String: String]?

    struct Rendered: Equatable {
        let key: String
        let content: SanitizedHTML
        let isHTML: Bool
        let hasQuote: Bool
    }

    /// The largest inline part worth turning into a `data:` URL, and the most
    /// of them in one message.
    static let maxInlineImageBytes = 8 * 1024 * 1024
    static let maxInlineImagesTotal = 24 * 1024 * 1024

    private var allowRemote: Bool { alwaysLoadRemoteImages || loadRemoteForThisMessage }

    private var html: String? {
        guard let html = mailBody.html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return html
    }

    private var renderKey: String {
        "\(message.summary.ref.key)|\(allowRemote)|\(inlineImages?.count ?? -1)|\(showQuoted)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let rendered {
                if rendered.content.blockedRemoteResources > 0 {
                    blockedBanner(rendered.content.blockedRemoteResources)
                }
                if rendered.content.truncated {
                    Label("Part of this message was too large to show.", systemImage: "scissors")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                let surface = HTMLSanitizer.surface(for: rendered.content, isHTML: rendered.isHTML)
                let dark = colorScheme == .dark
                let allow = allowRemote
                let content = rendered.content
                let isPlain = !rendered.isHTML
                let hide = rendered.isHTML && rendered.hasQuote && !showQuoted
                MessageWebView(
                    documentKey: "\(rendered.key)|\(dark)|\(surface)|\(hide)",
                    makeDocument: {
                        HTMLSanitizer.document(
                            body: content.html,
                            styles: hide ? content.styles + "\n" + QuotedText.hideQuotedCSS : content.styles,
                            dark: dark, surface: surface, allowRemoteImages: allow, isPlainText: isPlain)
                    },
                    surface: surface, dark: dark, onComposeTo: onComposeTo, measuredHeight: $height)
                    .frame(height: height)

                if rendered.hasQuote {
                    Button {
                        showQuoted.toggle()
                    } label: {
                        Image(systemName: "ellipsis")
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(showQuoted ? "Hide quoted text" : "Show quoted text")
                    .accessibilityLabel(showQuoted ? "Hide quoted text" : "Show quoted text")
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 60)
            }
        }
        .task(id: renderKey) { await render() }
    }

    private func blockedBanner(_ count: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "photo")
                .accessibilityHidden(true)
            Text("\(count) remote image\(count == 1 ? "" : "s") blocked to protect your privacy.")
            Spacer(minLength: 8)
            Button("Load Remote Images") { loadRemoteForThisMessage = true }
                .controlSize(.small)
                .help("Loading images can tell the sender that you opened this message.")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }

    private func render() async {
        let key = renderKey
        guard let html else {
            let full = mailBody.text ?? message.summary.snippet
            let split = QuotedText.split(full.replacingOccurrences(of: "\r\n", with: "\n"))
            let shown = (split != nil && !showQuoted) ? split!.main : full
            rendered = Rendered(
                key: key,
                content: SanitizedHTML(html: HTMLSanitizer.plainTextBody(shown), blockedRemoteResources: 0),
                isHTML: false, hasQuote: split != nil)
            return
        }
        if inlineImages == nil {
            let resolved = await resolveInlineImages(in: html)
            guard !Task.isCancelled else { return }
            // Changing this changes `renderKey`, which restarts this task
            // with the images in hand.
            inlineImages = resolved
            return
        }
        let block = !allowRemote
        let inline = inlineImages ?? [:]
        // A newsletter can run to megabytes; none of that belongs on the main thread.
        let (content, hasQuote) = await Task.detached(priority: .userInitiated) {
            (HTMLSanitizer.sanitize(html, blockRemoteImages: block, inlineImages: inline),
             QuotedText.htmlHasQuote(html))
        }.value
        guard !Task.isCancelled else { return }
        rendered = Rendered(key: key, content: content, isHTML: true, hasQuote: hasQuote)
    }

    /// Fetches the inline parts the body refers to and turns each into a
    /// `data:` URL. Raster types only: an SVG part is a script delivery
    /// vehicle, not a picture.
    private func resolveInlineImages(in html: String) async -> [String: String] {
        let referenced = HTMLSanitizer.referencedContentIDs(in: html)
        guard !referenced.isEmpty else { return [:] }
        var map: [String: String] = [:]
        var total = 0
        for attachment in mailBody.attachments {
            guard let cid = attachment.contentID,
                  referenced.contains(HTMLSanitizer.normalizeContentID(cid)),
                  let type = InlineImages.dataURLType(attachment.mimeType),
                  attachment.size <= Self.maxInlineImageBytes,
                  total + attachment.size <= Self.maxInlineImagesTotal
            else { continue }
            guard let data = await loadAttachment(attachment) else { continue }
            if Task.isCancelled { break }
            guard data.count <= Self.maxInlineImageBytes else { continue }
            total += data.count
            map[HTMLSanitizer.normalizeContentID(cid)] = "data:\(type);base64,\(data.base64EncodedString())"
        }
        return map
    }
}

enum InlineImages {
    /// The MIME type to put in a `data:` URL for an inline part, or nil when
    /// the part is not a raster image the renderer should show.
    static func dataURLType(_ contentType: String) -> String? {
        let type = contentType.lowercased()
            .split(separator: ";").first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let allowed = ["image/png", "image/jpeg", "image/jpg", "image/gif", "image/webp",
                       "image/bmp", "image/heic", "image/avif"]
        if type == "image/pjpeg" { return "image/jpeg" }
        return allowed.contains(type) ? (type == "image/jpg" ? "image/jpeg" : type) : nil
    }

    /// Attachments to list under a message: everything that is not an inline
    /// picture the body already shows.
    static func listed(_ body: MessageBody) -> [AttachmentInfo] {
        guard let html = body.html, !html.isEmpty else { return body.attachments }
        let referenced = HTMLSanitizer.referencedContentIDs(in: html)
        guard !referenced.isEmpty else { return body.attachments }
        return body.attachments.filter { attachment in
            guard let cid = attachment.contentID else { return true }
            return !(referenced.contains(HTMLSanitizer.normalizeContentID(cid)) && dataURLType(attachment.mimeType) != nil)
        }
    }
}
