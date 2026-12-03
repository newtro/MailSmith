import SwiftUI

/// `#RRGGBB` / `RRGGBB` / `#RGB` → components. Pure, so it can be tested.
enum HexColor {
    static func components(_ hex: String) -> (red: Double, green: Double, blue: Double)? {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6, s.allSatisfy(\.isHexDigit), let value = UInt32(s, radix: 16) else { return nil }
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }
}

extension Color {
    /// An account colour; falls back to the accent colour when the stored
    /// string is not a colour.
    init(hex: String) {
        if let c = HexColor.components(hex) {
            self.init(red: c.red, green: c.green, blue: c.blue)
        } else {
            self = .accentColor
        }
    }
}

/// The small colour dot that says which account something belongs to.
struct AccountDot: View {
    let account: Account?
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(account.map { Color(hex: $0.colorHex) } ?? Color.secondary)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

extension Account {
    /// What the sidebar calls this account. The address is always the
    /// identity; a display name only ever sits beside it.
    var title: String { email }
}
