import SwiftUI
import QuickLook
import UniformTypeIdentifiers

enum AttachmentFiles {
    /// A filename from a message, made safe to use as a path component: the
    /// name is sender-controlled, so separators, control characters and
    /// leading dots go.
    static func safeFilename(_ raw: String) -> String {
        var name = String(raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }.map(Character.init))
        name = name.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.count > 200 {
            let ext = (name as NSString).pathExtension
            let stem = String((name as NSString).deletingPathExtension.prefix(180))
            name = ext.isEmpty || ext.count > 16 ? stem : stem + "." + ext
        }
        return name.isEmpty ? "attachment" : name
    }

    static func formattedSize(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static func systemImage(mimeType: String, filename: String) -> String {
        let type = UTType(mimeType: mimeType) ?? UTType(filenameExtension: (filename as NSString).pathExtension)
        guard let type else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .spreadsheet) { return "tablecells" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }

    /// Where previewed attachments are written: `$TMPDIR/MailSmith-Attachments`.
    static var temporaryRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(AppIdentity.isRelease ? "MailSmith-Attachments" : "MailSmith-Dev-Attachments", isDirectory: true)
    }

    /// Deletes every attachment written for preview. Run at launch and at
    /// quit, so decrypted mail attachments do not pile up in the temp folder.
    static func purgeTemporary() {
        try? FileManager.default.removeItem(at: temporaryRoot)
    }

    /// Once per launch: clears what an earlier run (or a crash) left behind.
    /// Touched at launch by the app delegate and before the first write, so
    /// it happens whichever comes first.
    static let purgeStaleOnce: Void = purgeTemporary()

    /// Marks a file as having come from mail (`com.apple.quarantine`), so
    /// Gatekeeper checks it when it is opened, as it does for Apple Mail.
    /// Set by hand as well as through `LSFileQuarantineEnabled`: the Info.plist
    /// key does not cover every way a file gets written.
    static func quarantine(_ url: URL) throws {
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeEmailAttachment as String,
            kLSQuarantineAgentNameKey as String: "MailSmith",
        ]
        var target = url
        try target.setResourceValues(values)
    }

    /// Writes attachment data to a private temporary folder for Quick Look.
    static func writeTemporary(_ data: Data, filename: String) throws -> URL {
        _ = purgeStaleOnce
        let folder = temporaryRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(safeFilename(filename))
        do {
            try data.write(to: url, options: .atomic)
            try quarantine(url)
        } catch {
            // Never leave an unflagged attachment behind for Quick Look to open.
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return url
    }

    /// Copies a previewed attachment to where the user chose, replacing what
    /// is there, and flags the copy the same way.
    static func save(_ source: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        // The copy carries the source's flag where the volume keeps extended
        // attributes; this makes sure of it. A volume that cannot store one
        // (FAT, some network shares) still gets the file.
        try? quarantine(destination)
    }
}

/// A message's attachments as chips: click to Quick Look, or save.
struct AttachmentChips: View {
    let attachments: [AttachmentInfo]
    let ref: MessageRef
    @EnvironmentObject private var model: AppModel
    @State private var busy: Set<String> = []
    @State private var previewURL: URL?
    @State private var cached: [String: URL] = [:]
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FlowLayout(spacing: 6) {
                ForEach(attachments) { attachment in
                    chip(attachment)
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
        .quickLookPreview($previewURL)
    }

    private func chip(_ attachment: AttachmentInfo) -> some View {
        Button {
            Task { await preview(attachment) }
        } label: {
            HStack(spacing: 6) {
                if busy.contains(attachment.id) {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: AttachmentFiles.systemImage(mimeType: attachment.mimeType, filename: attachment.filename))
                        .foregroundStyle(.secondary)
                }
                Text(AttachmentFiles.safeFilename(attachment.filename))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(AttachmentFiles.formattedSize(attachment.size))
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(maxWidth: 280)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help("\(attachment.filename) — click to preview")
        .contextMenu {
            Button("Quick Look") { Task { await preview(attachment) } }
            Button("Save As…") { Task { await save(attachment) } }
        }
        .accessibilityLabel("Attachment \(attachment.filename), \(AttachmentFiles.formattedSize(attachment.size))")
    }

    private func file(for attachment: AttachmentInfo) async -> URL? {
        if let url = cached[attachment.id], FileManager.default.fileExists(atPath: url.path) { return url }
        busy.insert(attachment.id)
        defer { busy.remove(attachment.id) }
        do {
            let data = try await model.attachmentData(attachment, in: ref)
            let url = try AttachmentFiles.writeTemporary(data, filename: attachment.filename)
            cached[attachment.id] = url
            error = nil
            return url
        } catch {
            self.error = "Could not load \(AttachmentFiles.safeFilename(attachment.filename)): \(error.localizedDescription)"
            return nil
        }
    }

    private func preview(_ attachment: AttachmentInfo) async {
        guard let url = await file(for: attachment) else { return }
        previewURL = url
    }

    private func save(_ attachment: AttachmentInfo) async {
        guard let url = await file(for: attachment) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = AttachmentFiles.safeFilename(attachment.filename)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try AttachmentFiles.save(url, to: destination)
        } catch {
            self.error = "Could not save: \(error.localizedDescription)"
        }
    }
}
