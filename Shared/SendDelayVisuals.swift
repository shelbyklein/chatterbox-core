import SwiftUI

/// Renders a pending delayed-send user bubble using the chosen countdown animation style.
/// Shared between Mac (`solidBubble: false`, translucent tint) and iOS (`solidBubble: true`).
struct DelayedPromptBubble<Content: View>: View {
    let style: SendDelayStyle
    let progress: Double
    let bubbleColor: Color
    let fillOpacity: Double
    let cornerRadius: CGFloat
    var solidBubble: Bool = false
    @ViewBuilder let content: () -> Content

    private var clamped: Double { min(max(progress, 0), 1) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        switch style {
        case .loadingBar:
            content()
                .opacity(solidBubble ? (0.86 + 0.14 * clamped) : (0.72 + 0.28 * clamped))
                .background {
                    ZStack(alignment: .leading) {
                        shape.fill(bubbleColor.opacity(solidBubble ? 0.32 : max(0.05, fillOpacity * 0.26)))
                        GeometryReader { geo in
                            let fillWidth = max(0, geo.size.width * clamped)
                            ZStack(alignment: .trailing) {
                                Rectangle()
                                    .fill(bubbleColor.opacity(solidBubble ? 1.0 : min(1.0, max(0.28, fillOpacity * 1.45))))
                                    .frame(width: fillWidth)
                                if clamped > 0.02 && clamped < 0.99 {
                                    Rectangle()
                                        .fill(solidBubble ? Color.white.opacity(0.35) : bubbleColor.opacity(0.75))
                                        .frame(width: 2)
                                }
                            }
                            .frame(width: fillWidth, height: geo.size.height, alignment: .leading)
                        }
                    }
                    .clipShape(shape)
                    .overlay(
                        shape.strokeBorder(bubbleColor.opacity(solidBubble ? 0.55 : 0.36), lineWidth: 1)
                    )
                }

        case .fadeIn:
            content()
                .background(shape.fill(bubbleColor.opacity(fillOpacity)))
                .opacity(0.10 + 0.90 * clamped)

        case .traceBorder:
            let traceEnd = 0.82
            let tracePhase = min(clamped / traceEnd, 1.0)
            let rawFill = max(0, (clamped - traceEnd) / (1.0 - traceEnd))
            let fillPhase = rawFill * rawFill * (3.0 - 2.0 * rawFill)
            let interiorOpacity = solidBubble
                ? (0.28 + 0.72 * fillPhase)
                : (fillOpacity * (0.24 + 0.76 * fillPhase))
            let textOpacity = solidBubble
                ? (0.62 + 0.38 * fillPhase)
                : (0.45 + 0.15 * tracePhase + 0.40 * fillPhase)
            content()
                .opacity(textOpacity)
                .background(shape.fill(bubbleColor.opacity(interiorOpacity)))
                .overlay(
                    shape.strokeBorder(bubbleColor.opacity(solidBubble ? 0.25 : 0.14), lineWidth: 1)
                )
                .overlay(
                    shape
                        .inset(by: 1)
                        .trim(from: 0, to: tracePhase)
                        .stroke(
                            bubbleColor.opacity(solidBubble ? max(0.35, 1.0 - fillPhase * 0.4) : max(0.20, 0.90 - fillPhase * 0.55)),
                            style: StrokeStyle(lineWidth: solidBubble ? 2.5 : 2, lineCap: .round, lineJoin: .round)
                        )
                )

        case .grow:
            let scale = 0.50 + 0.50 * clamped
            content()
                .background(shape.fill(bubbleColor.opacity(fillOpacity)))
                .scaleEffect(scale, anchor: .bottomTrailing)
                .opacity(0.62 + 0.38 * clamped)

        case .steady:
            content()
                .background(shape.fill(bubbleColor.opacity(fillOpacity)))
                .opacity(0.5)
        }
    }
}

/// Applies matching countdown treatment to pending attachments above or below a delayed prompt bubble.
struct DelayedAttachmentsModifier: ViewModifier {
    let style: SendDelayStyle
    let progress: Double

    private var clamped: Double { min(max(progress, 0), 1) }

    func body(content: Content) -> some View {
        switch style {
        case .loadingBar:
            content.opacity(0.50 + 0.50 * clamped)
        case .fadeIn:
            content.opacity(0.10 + 0.90 * clamped)
        case .traceBorder:
            let fillPhase = max(0, (clamped - 0.82) / 0.18)
            content.opacity(0.42 + 0.58 * fillPhase)
        case .grow:
            content
                .scaleEffect(0.50 + 0.50 * clamped, anchor: .bottomTrailing)
                .opacity(0.62 + 0.38 * clamped)
        case .steady:
            content.opacity(0.5)
        }
    }
}

extension View {
    func delayedAttachmentsStyle(_ style: SendDelayStyle, progress: Double) -> some View {
        modifier(DelayedAttachmentsModifier(style: style, progress: progress))
    }
}

/// Live looping preview of the chosen send-delay animation style for Settings (Mac & iOS).
struct SendDelayStylePreview: View {
    let style: SendDelayStyle
    let durationSeconds: Int
    let bubbleColor: Color
    let fillOpacity: Double
    let cornerRadius: CGFloat
    var solidBubble: Bool = false
    @State private var cycleStart = Date()

    /// Keep the preview brisk enough to evaluate quickly even if the user chose a 20s delay.
    private var previewDuration: Double { min(Double(max(1, durationSeconds)), 4.0) }
    private let holdDuration: Double = 0.9

    var body: some View {
        TimelineView(.animation) { context in
            let cycleLength = previewDuration + holdDuration
            let elapsed = max(0, context.date.timeIntervalSince(cycleStart)).truncatingRemainder(dividingBy: cycleLength)
            let progress = min(elapsed / previewDuration, 1.0)
            let remaining = max(0, Int(ceil(previewDuration - elapsed)))

            VStack(alignment: .trailing, spacing: 6) {
                DelayedPromptBubble(
                    style: style,
                    progress: progress,
                    bubbleColor: bubbleColor,
                    fillOpacity: fillOpacity,
                    cornerRadius: cornerRadius,
                    solidBubble: solidBubble
                ) {
                    Text("Actually, make the header slightly larger too")
                        .font(.callout)
                        .foregroundStyle(solidBubble ? Color.white : Color.primary)
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, solidBubble ? 14 : 13)
                        .padding(.vertical, 9)
                }

                HStack(spacing: 10) {
                    if remaining > 0 {
                        Label("Sending in \(remaining)s", systemImage: "clock")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Label("Sent", systemImage: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button("Replay") { cycleStart = Date() }
                        .buttonStyle(.borderless)
                        .font(.caption2.weight(.semibold))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.vertical, 6)
        }
        .onChange(of: style) { _, _ in cycleStart = Date() }
        .onChange(of: durationSeconds) { _, _ in cycleStart = Date() }
    }
}
