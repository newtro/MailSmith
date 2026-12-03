import Foundation

/// A label as the sidebar lists it: nested under its parent when the
/// provider's name says so (`Parent/Child`).
struct LabelNode: Identifiable, Hashable {
    var label: MailLabel
    /// The last path component when the parent is itself a label; otherwise the whole name.
    var title: String
    var depth: Int

    var id: String { label.id }
}

/// One account's labels in the sidebar.
struct LabelGroup: Identifiable, Hashable {
    var account: Account
    var nodes: [LabelNode]

    var id: String { account.id }
}

/// The chips a conversation row shows: the first few, and how many more.
struct LabelChips: Hashable {
    var shown: [MailLabel] = []
    var hidden: [MailLabel] = []

    var overflow: Int { hidden.count }
    var isEmpty: Bool { shown.isEmpty && hidden.isEmpty }
}

/// How much of a selection carries a label.
enum LabelCheck: Hashable {
    case none, some, all
}

/// What the "New Label…" sheet is asked to do.
struct NewLabelRequest: Identifiable, Hashable {
    var id = UUID()
    /// The account the label goes to; `nil` lets the sheet ask.
    var accountID: String?
    /// Messages that get the new label once it exists.
    var applyTo: [MessageRef] = []
}

/// The label logic the views share. Pure, so it can be tested.
enum LabelDisplay {
    // MARK: Sidebar

    /// One account's labels with children after their parents. A name only
    /// nests when the part before a `/` is itself a label of the account, so
    /// a label that merely contains a slash keeps its full name.
    static func tree(_ labels: [MailLabel]) -> [LabelNode] {
        var firstByName: [String: String] = [:]
        for label in labels where firstByName[label.name] == nil { firstByName[label.name] = label.id }

        func parentName(of name: String) -> String? {
            var prefix = Substring(name)
            while let slash = prefix.lastIndex(of: "/") {
                prefix = prefix[..<slash]
                if firstByName[String(prefix)] != nil { return String(prefix) }
            }
            return nil
        }

        var roots: [MailLabel] = []
        var children: [String: [MailLabel]] = [:]
        for label in labels {
            if let parent = parentName(of: label.name), firstByName[parent] != label.id {
                children[firstByName[parent]!, default: []].append(label)
            } else {
                roots.append(label)
            }
        }

        var out: [LabelNode] = []
        var seen: Set<String> = []
        func visit(_ label: MailLabel, parent: String?, depth: Int) {
            guard seen.insert(label.id).inserted else { return }
            var title = label.name
            if let parent {
                let rest = String(label.name.dropFirst(parent.count + 1))
                if !rest.isEmpty { title = rest }
            }
            out.append(LabelNode(label: label, title: title, depth: depth))
            for child in children[label.id] ?? [] { visit(child, parent: label.name, depth: depth + 1) }
        }
        for root in roots { visit(root, parent: nil, depth: 0) }
        return out
    }

    /// The sidebar's label groups: every account that has labels in the
    /// unified scope, just the one account otherwise.
    static func groups(labels: [MailLabel], accounts: [Account], scope: AccountScope) -> [LabelGroup] {
        let byAccount = Dictionary(grouping: labels, by: \.accountID)
        return accounts.compactMap { account in
            if let only = scope.accountID, only != account.id { return nil }
            guard let own = byAccount[account.id], !own.isEmpty else { return nil }
            return LabelGroup(account: account, nodes: tree(own))
        }
    }

    // MARK: Chips

    /// The labels on any of `messages`, in the account's label order. Ids the
    /// account no longer has a label for are dropped.
    static func labels(on messages: [MessageSummary], known: [MailLabel]) -> [MailLabel] {
        var ids: Set<String> = []
        for message in messages { ids.formUnion(message.labels) }
        guard !ids.isEmpty else { return [] }
        return known.filter { ids.contains($0.labelID) }
    }

    /// The chips for a row: at most `limit`, the rest counted. `excluding` is
    /// the label being viewed, which would be on every row.
    static func chips(on messages: [MessageSummary], known: [MailLabel],
                      excluding: String? = nil, limit: Int = 2) -> LabelChips {
        let all = labels(on: messages, known: known).filter { $0.labelID != excluding }
        let cap = max(0, limit)
        return LabelChips(shown: Array(all.prefix(cap)), hidden: Array(all.dropFirst(cap)))
    }

    /// A label view mixes folders, so a row whose newest message is not in
    /// the inbox says where it is.
    static func folderBadge(for folder: FolderRole, inLabelView: Bool) -> FolderRole? {
        inLabelView && folder != .inbox ? folder : nil
    }

    // MARK: Applying

    /// The one account a selection belongs to. Labels are per account, so a
    /// selection across accounts (or an empty one) has none.
    static func singleAccountID(of rows: [ThreadRow]) -> String? {
        guard let first = rows.first?.accountID, rows.allSatisfy({ $0.accountID == first }) else { return nil }
        return first
    }

    /// The account a "Label" menu works in, or `nil` when the menu is off.
    /// `applicable` is what the model says fits the whole selection. It is
    /// empty across accounts or mailboxes — and also for an account that has
    /// no labels yet, where the menu stays on so "New Label…" is reachable.
    static func menuAccountID(rows: [ThreadRow], applicable: [MailLabel],
                              accountHasLabels: (String) -> Bool) -> String? {
        guard let accountID = singleAccountID(of: rows) else { return nil }
        if applicable.isEmpty && accountHasLabels(accountID) { return nil }
        return accountID
    }

    static func check(_ labelID: String, in messages: [MessageSummary]) -> LabelCheck {
        let carrying = messages.filter { $0.labels.contains(labelID) }.count
        if carrying == 0 { return .none }
        return carrying == messages.count ? .all : .some
    }

    /// What choosing a label in the menu does: on every message → take it
    /// off; otherwise (none, or only some) → put it on the ones without it.
    static func toggle(_ labelID: String, in messages: [MessageSummary]) -> (action: MessageAction, refs: [MessageRef])? {
        guard !messages.isEmpty else { return nil }
        if check(labelID, in: messages) == .all {
            return (.removeLabel(labelID), messages.map(\.ref))
        }
        return (.addLabel(labelID), messages.filter { !$0.labels.contains(labelID) }.map(\.ref))
    }

    // MARK: New labels

    static func cleanName(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Why a name cannot be used, or `nil` when it can.
    static func nameProblem(_ raw: String, existing: [MailLabel]) -> String? {
        let name = cleanName(raw)
        if name.isEmpty { return "Enter a name for the label." }
        if existing.contains(where: { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) {
            return "A label named “\(name)” already exists."
        }
        return nil
    }
}
