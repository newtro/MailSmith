import SwiftUI
import AppKit

extension MailLabel {
    /// The label's own colour, or a neutral one when it has none.
    var color: Color {
        guard let colorHex, let c = HexColor.components(colorHex) else { return Color.secondary }
        return Color(red: c.red, green: c.green, blue: c.blue)
    }
}

/// The colour dot that stands for a label.
struct LabelDot: View {
    let label: MailLabel
    var size: CGFloat = 9

    var body: some View {
        Circle()
            .fill(label.color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A label's dot as an image. Menus draw SF Symbols as templates and lose
/// the colour; a drawn image keeps it.
@MainActor
enum LabelSwatch {
    private static var cache: [String: NSImage] = [:]

    static func image(for label: MailLabel) -> NSImage {
        let key = label.colorHex ?? ""
        if let cached = cache[key] { return cached }
        let components = label.colorHex.flatMap(HexColor.components)
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            let color = components.map { NSColor(srgbRed: $0.red, green: $0.green, blue: $0.blue, alpha: 1) }
                ?? NSColor.secondaryLabelColor
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5)).fill()
            return true
        }
        image.isTemplate = false
        cache[key] = image
        return image
    }
}

/// A label on a conversation: dot and name, optionally removable.
struct LabelChip: View {
    let label: MailLabel
    /// Row chips are capped so two of them and a subject still fit.
    var maxWidth: CGFloat? = 110
    var onRemove: (() -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            LabelDot(label: label, size: 6)
            Text(label.name)
                .lineLimit(1)
                .truncationMode(.middle)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove the label “\(label.name)”")
                .accessibilityLabel("Remove label \(label.name)")
            }
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.secondary)
        // Its natural width, up to the cap; a longer name truncates.
        .frame(maxWidth: maxWidth)
        .fixedSize(horizontal: maxWidth != nil, vertical: true)
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(.quaternary, in: Capsule())
        .help(label.name)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Label: \(label.name)")
    }
}

/// "+N": the labels a row had no room for.
struct LabelOverflowChip: View {
    let hidden: [MailLabel]

    var body: some View {
        Text("+\(hidden.count)")
            .font(.caption2.weight(.medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(.quaternary, in: Capsule())
            .fixedSize()
            .help(hidden.map(\.name).joined(separator: ", "))
            .accessibilityLabel("\(hidden.count) more label\(hidden.count == 1 ? "" : "s")")
    }
}

/// Where a row's newest message is, in a view that mixes folders.
struct FolderBadge: View {
    let folder: FolderRole

    var body: some View {
        Label(folder.title, systemImage: folder.systemImage)
            .labelStyle(.titleAndIcon)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .help("In \(folder.title)")
    }
}

// MARK: - Menu

/// One menu item's check state. Two sources that disagree make the native
/// mixed mark.
private struct LabelCheckSource: Identifiable {
    let id: Int
    var isOn: Bool

    static func sources(for check: LabelCheck) -> [LabelCheckSource] {
        switch check {
        case .none: return [LabelCheckSource(id: 0, isOn: false)]
        case .all: return [LabelCheckSource(id: 0, isOn: true)]
        case .some: return [LabelCheckSource(id: 0, isOn: true), LabelCheckSource(id: 1, isOn: false)]
        }
    }
}

/// The labels that can go on the whole selection, checked when every
/// selected message carries them, and "New Label…". Choosing one toggles it.
struct LabelMenuItems: View {
    let rows: [ThreadRow]
    let labels: [MailLabel]
    let accountID: String
    @ObservedObject var model: AppModel
    @ObservedObject private var ui = UIState.shared

    var body: some View {
        let messages = rows.flatMap(\.messages)
        ForEach(labels) { label in
            let sources = LabelCheckSource.sources(for: LabelDisplay.check(label.labelID, in: messages))
            // What the toggle wants set is ignored: the action follows the
            // selection's real state, and `toggleLabel` drops repeats.
            Toggle(sources: Binding(get: { sources }, set: { _ in ui.toggleLabel(label, on: rows, model: model) }),
                   isOn: \.isOn) {
                Label {
                    Text(label.name)
                } icon: {
                    Image(nsImage: LabelSwatch.image(for: label))
                }
            }
        }
        if !labels.isEmpty { Divider() }
        Button("New Label…") {
            ui.labelSheet = NewLabelRequest(accountID: accountID, applyTo: rows.flatMap(\.refs))
        }
    }
}

/// "Label" as a submenu — in the context menu, the toolbar, the conversation
/// heading and the Message menu. Which labels fit a selection is the
/// model's call (`labels(applicableTo:)`): a selection across accounts or
/// mailboxes has none, and the menu is off.
struct LabelMenu: View {
    let rows: [ThreadRow]
    @ObservedObject var model: AppModel
    var isBlocked = false

    var body: some View {
        let labels = model.labels(applicableTo: rows.flatMap(\.refs))
        let accountID = LabelDisplay.menuAccountID(rows: rows, applicable: labels,
                                                   accountHasLabels: { !model.labels(for: $0).isEmpty })
        Menu {
            if let accountID {
                LabelMenuItems(rows: rows, labels: labels, accountID: accountID, model: model)
            }
        } label: {
            Label("Label", systemImage: "tag")
        }
        .disabled(accountID == nil || isBlocked)
    }

    /// The tooltip for the toolbar's copy.
    static func help(for rows: [ThreadRow], model: AppModel) -> String {
        if rows.isEmpty { return "Label" }
        let labels = model.labels(applicableTo: rows.flatMap(\.refs))
        let enabled = LabelDisplay.menuAccountID(rows: rows, applicable: labels,
                                                 accountHasLabels: { !model.labels(for: $0).isEmpty }) != nil
        return enabled ? "Add or remove labels"
            : "Labels belong to one mailbox; this selection spans several"
    }
}

// MARK: - New label

/// Asks for a label's name (and its account, when that is open), creates it,
/// and puts it on the messages the request names.
struct NewLabelSheet: View {
    let request: NewLabelRequest

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var accountID = ""
    @State private var error: String?
    @State private var isWorking = false
    @FocusState private var nameFocused: Bool

    private var account: Account? { model.account(accountID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("New Label")
                    .font(.title3.weight(.semibold))
                if request.accountID != nil, let account {
                    Text("\(account.email) — \(account.kind.displayName)")
                        .foregroundStyle(.secondary)
                }
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 8)

            Form {
                if request.accountID == nil {
                    Picker("Account", selection: $accountID) {
                        ForEach(model.accounts) { account in
                            Text(account.email).tag(account.id)
                        }
                    }
                    .disabled(isWorking)
                }
                TextField("Name", text: $name, prompt: Text("Label name"))
                    .focused($nameFocused)
                    .disabled(isWorking)
                    .onSubmit(create)
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 10)
            }

            Divider()
            HStack {
                if isWorking {
                    ProgressView().controlSize(.small)
                    Text("Creating label…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(request.applyTo.isEmpty ? "Create" : "Create and Apply", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || account == nil || LabelDisplay.cleanName(name).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 420)
        .onAppear {
            accountID = request.accountID ?? model.scope.accountID ?? model.accounts.first?.id ?? ""
            nameFocused = true
        }
        .onChange(of: name) { error = nil }
        .onChange(of: accountID) { error = nil }
    }

    private func create() {
        guard !isWorking, account != nil else { return }
        if let problem = LabelDisplay.nameProblem(name, existing: model.labels(for: accountID)) {
            error = problem
            return
        }
        let accountID = accountID
        let name = LabelDisplay.cleanName(name)
        let refs = request.applyTo.filter { $0.accountID == accountID }
        error = nil
        isWorking = true
        Task {
            do {
                let label = try await model.createLabel(accountID: accountID, name: name)
                if !refs.isEmpty {
                    // The provider decides which mailbox a new label lands in;
                    // it may not be the selection's.
                    if model.labels(applicableTo: refs).contains(where: { $0.id == label.id }) {
                        await model.perform(.addLabel(label.labelID), on: refs)
                    } else {
                        model.errorMessage = "Created the label “\(label.name)”, but it belongs to a different mailbox than the selected mail, so it was not applied."
                    }
                }
                isWorking = false
                dismiss()
            } catch {
                isWorking = false
                self.error = error.localizedDescription
            }
        }
    }
}
