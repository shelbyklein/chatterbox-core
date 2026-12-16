import Foundation

/// A regular transcript notice, readable by older clients without special rendering.
enum ContextEdit {
    static let marker = "context-edit"
}

#if !CHATTERBOX_HEADLESS
import SwiftUI

struct ContextEditCard: View {
    let text: String

    var body: some View {
        let parts = text.split(separator: "\n", maxSplits: 1)
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "doc.badge.ellipsis")
                .font(.body.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 32)
                .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: String(parts.first ?? "CONTEXT.md updated"))
                    .font(.subheadline.weight(.semibold))
                if parts.count > 1 {
                    Text(verbatim: String(parts[1])).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                }
            }
        }
        .padding(.vertical, 9).padding(.horizontal, 12)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color.primary.opacity(0.09)))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("context-edit-card")
    }
}
#endif
