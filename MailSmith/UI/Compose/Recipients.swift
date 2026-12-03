import Foundation

/// One entry of a To/Cc/Bcc field: an address that parsed and validated, or
/// the text that did not.
struct RecipientToken: Identifiable, Hashable {
    let id = UUID()
    var raw: String
    var address: EmailAddress?

    var isValid: Bool { address != nil }
    var label: String { address?.shortName ?? raw }
    var tooltip: String { address?.formatted ?? "Not a valid address: \(raw)" }

    static func == (a: RecipientToken, b: RecipientToken) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Recipient parsing and validation. Pure.
enum Recipients {
    /// Splits on commas, semicolons and newlines that sit outside quotes and
    /// angle brackets — the same rule `EmailAddress.parseList` uses, kept here
    /// too so that an entry which does NOT parse is reported instead of
    /// silently dropped.
    static func split(_ raw: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var depth = 0
        for ch in raw {
            switch ch {
            case "\"": inQuotes.toggle(); current.append(ch)
            case "<" where !inQuotes: depth += 1; current.append(ch)
            case ">" where !inQuotes: depth = max(0, depth - 1); current.append(ch)
            case ",", ";", "\n", "\r", "\r\n":
                if inQuotes || depth > 0 { current.append(ch) } else { parts.append(current); current = "" }
            default: current.append(ch)
            }
        }
        parts.append(current)
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Every entry of a field, valid or not, in order.
    static func tokens(from raw: String) -> [RecipientToken] {
        split(raw).map { part in
            let parsed = EmailAddress.parseList(part)
            if parsed.count == 1, let address = parsed.first, isValidEmail(address.email) {
                return RecipientToken(raw: part, address: address)
            }
            return RecipientToken(raw: part, address: nil)
        }
    }

    /// The addresses that are good to send to, and the entries that are not.
    static func parse(_ raw: String) -> (valid: [EmailAddress], invalid: [String]) {
        let all = tokens(from: raw)
        return (all.compactMap(\.address), all.filter { !$0.isValid }.map(\.raw))
    }

    /// A deliberately plain check: one `@`, a local part, and a dotted domain
    /// with no whitespace or header-breaking characters anywhere.
    static func isValidEmail(_ email: String) -> Bool {
        guard email.count <= 254, email.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }) else {
            return false
        }
        let pattern = #"^[^\s@<>(),;:"\\\[\]]+@[\p{L}\p{N}](?:[\p{L}\p{N}-]*[\p{L}\p{N}])?(?:\.[\p{L}\p{N}](?:[\p{L}\p{N}-]*[\p{L}\p{N}])?)+$"#
        return email.range(of: pattern, options: .regularExpression) != nil
    }

    /// Case-insensitive de-duplication that keeps the first spelling.
    static func unique(_ addresses: [EmailAddress], excluding excluded: Set<String> = []) -> [EmailAddress] {
        var seen = excluded
        var out: [EmailAddress] = []
        for address in addresses {
            let key = address.email.lowercased()
            if seen.insert(key).inserted { out.append(address) }
        }
        return out
    }
}
