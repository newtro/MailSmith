import SwiftUI

/// A To/Cc/Bcc field: committed addresses as tokens, then a text field for
/// the next one. Typing a comma, semicolon or Return — or leaving the field —
/// turns the text into tokens; an entry that is not an address stays, marked.
struct RecipientField: View {
    let label: String
    @Binding var tokens: [RecipientToken]
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        FlowLayout(spacing: 5, lineSpacing: 4) {
            ForEach(tokens) { token in
                TokenChip(token: token) { tokens.removeAll { $0.id == token.id } }
            }
            TextField(label, text: $text, prompt: Text(""))
                .labelsHidden()
                .textFieldStyle(.plain)
                .focused($focused)
                .frame(minWidth: 140, idealWidth: 220, maxWidth: 420)
                .onSubmit { commit() }
                .onChange(of: text) { commitCompletedEntries() }
                .onChange(of: focused) { if !focused { commit() } }
                .onKeyPress(.delete) {
                    guard text.isEmpty, !tokens.isEmpty else { return .ignored }
                    // Backspace in an empty field takes the last token back
                    // into the field for editing.
                    let last = tokens.removeLast()
                    text = last.raw
                    return .handled
                }
                .accessibilityLabel(label)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }

    /// Everything typed becomes tokens.
    func commit() {
        Self.commit(text: &text, into: &tokens, keepTrailing: false)
    }

    /// Entries that have been ended with a separator become tokens; the part
    /// still being typed stays in the field.
    private func commitCompletedEntries() {
        guard text.contains(where: { $0 == "," || $0 == ";" || $0.isNewline }) else { return }
        Self.commit(text: &text, into: &tokens, keepTrailing: true)
    }

    static func commit(text: inout String, into tokens: inout [RecipientToken], keepTrailing: Bool) {
        var source = text
        var remainder = ""
        if keepTrailing {
            // Only what precedes the last separator outside quotes/brackets is complete.
            guard let cut = lastSeparatorIndex(in: source) else { return }
            remainder = String(source[source.index(after: cut)...])
            source = String(source[..<cut])
        }
        let known = Set(tokens.compactMap { $0.address?.email.lowercased() })
        var seen = known
        for token in Recipients.tokens(from: source) {
            if let email = token.address?.email.lowercased() {
                guard seen.insert(email).inserted else { continue }
            }
            tokens.append(token)
        }
        let trimmed = remainder.drop(while: { $0 == " " })
        if text != String(trimmed) { text = String(trimmed) }
    }

    private static func lastSeparatorIndex(in raw: String) -> String.Index? {
        var inQuotes = false
        var depth = 0
        var last: String.Index?
        for index in raw.indices {
            switch raw[index] {
            case "\"": inQuotes.toggle()
            case "<" where !inQuotes: depth += 1
            case ">" where !inQuotes: depth = max(0, depth - 1)
            case ",", ";", "\n", "\r", "\r\n":
                if !inQuotes && depth == 0 { last = index }
            default: break
            }
        }
        return last
    }
}

private struct TokenChip: View {
    let token: RecipientToken
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 3) {
            if !token.isValid {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption)
            }
            Text(token.label)
                .lineLimit(1)
                .truncationMode(.middle)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
            }
            .buttonStyle(.plain)
            .opacity(0.6)
            .accessibilityLabel("Remove \(token.label)")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .foregroundStyle(token.isValid ? Color.primary : Color.red)
        .background((token.isValid ? Color.accentColor : Color.red).opacity(0.16), in: Capsule())
        .frame(maxWidth: 320)
        .help(token.tooltip)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(token.isValid ? token.tooltip : "Invalid address \(token.raw)")
    }
}
