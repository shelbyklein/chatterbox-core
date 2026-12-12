import Foundation

/// One budget for the original files in a single prompt. 55 MB encodes to 73.34 MB
/// of base64, leaving room in the companion's 80 MB request for text, JSON and headers.
struct PromptUpload: Equatable {
    static let limit = 55_000_000
    let bytes: Int
    var isOver: Bool { bytes > Self.limit }
    var fraction: Double { min(1, Double(bytes) / Double(Self.limit)) }
    var label: String { "\(Self.size(bytes)) / \(Self.size(Self.limit))" }
    var warning: String? {
        guard isOver else { return nil }
        return "\(Self.size(bytes - Self.limit)) over the limit. Remove files or send them separately."
    }

    static func size(_ bytes: Int) -> String {
        if bytes < 1_000 { return "\(bytes) B" }
        if bytes < 1_000_000 { return "\(bytes / 1_000) KB" }
        return (Double(bytes) / 1_000_000).formatted(.number.precision(.fractionLength(0...2))) + " MB"
    }
}

#if !CHATTERBOX_HEADLESS
import SwiftUI

/// Fixed below the scrolling file chips so the total stays visible even with a long list.
struct PromptUploadMeter: View {
    let usage: PromptUpload
    let accent: Color
    var includesDelayed = false

    private var tint: Color { usage.isOver ? .red : usage.fraction >= 0.9 ? .orange : accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 9) {
                Image(systemName: usage.isOver ? "exclamationmark.triangle.fill" : "arrow.up.circle")
                    .foregroundStyle(tint)
                GeometryReader { proxy in
                    Capsule().fill(Color.primary.opacity(0.12))
                        .overlay(alignment: .leading) {
                            Capsule().fill(tint)
                                .frame(width: max(2, proxy.size.width * usage.fraction))
                        }
                }
                .frame(minWidth: 20).frame(height: 5)
                Text(usage.label).monospacedDigit().fontWeight(.medium).fixedSize()
                    .foregroundStyle(usage.isOver ? Color.red : .secondary)
            }
            if let warning = usage.warning {
                Text(warning).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if includesDelayed {
                Text("Includes files in the send countdown.").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("prompt-upload-meter")
    }
}
#endif
