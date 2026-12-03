import SwiftUI

extension TriageCategory {
    var tint: Color {
        switch self {
        case .needsReply: return .orange
        case .important: return .red
        case .fyi: return .blue
        case .receipt: return .green
        case .newsletter: return .purple
        case .promotion: return .pink
        case .noise: return .gray
        }
    }

    var systemImage: String {
        switch self {
        case .needsReply: return "arrowshape.turn.up.left"
        case .important: return "exclamationmark.circle"
        case .fyi: return "info.circle"
        case .receipt: return "doc.plaintext"
        case .newsletter: return "newspaper"
        case .promotion: return "tag"
        case .noise: return "speaker.slash"
        }
    }
}

/// The small label that says what the AI made of a conversation.
struct TriageChip: View {
    let category: TriageCategory

    var body: some View {
        Text(category.title)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .foregroundStyle(category.tint)
            .background(category.tint.opacity(0.14), in: Capsule())
            .fixedSize()
            .accessibilityLabel("Triage: \(category.title)")
    }
}
