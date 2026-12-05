import SwiftUI

/// Fluid rounded-bubble fill whose leading edge ripples gently like liquid instead of a hard straight line.
private struct LiquidWaveFillShape: Shape {
    var progress: Double
    var phase: Double

    func path(in rect: CGRect) -> Path {
        let p = min(max(progress, 0), 1)
        if p <= 0.001 { return Path() }
        if p >= 0.995 { return Path(rect) }

        // Taper the wave amplitude at the very start and very end so it enters and settles cleanly.
        let edgeFade = sin(p * .pi)
        let amp = min(rect.height * 0.12, 5.0) * edgeFade
        let baseX = rect.minX + rect.width * p
        let steps = 20

        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        let topWave = sin(phase) * amp
        path.addLine(to: CGPoint(x: max(rect.minX, min(rect.maxX, baseX + topWave)), y: rect.minY))

        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let y = rect.minY + rect.height * t
            let wave = sin(t * .pi * 1.65 + phase) * amp
            let x = max(rect.minX, min(rect.maxX, baseX + wave))
            path.addLine(to: CGPoint(x: x, y: y))
        }

        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Renders a pending delayed-send user bubble using the chosen countdown animation style.
/// Shared between Mac (`solidBubble: false`, translucent tint) and iOS (`solidBubble: true`).
struct DelayedPromptBubble<Content: View>: View {
    let style: SendDelayStyle
    let progress: Double
    let bubbleColor: Color
    let fillOpacity: Double
    let cornerRadius: CGFloat
    var solidBubble: Bool = false
    /// Continuous animation clock (seconds) for secondary motion like the liquid wave.
    var animationTime: Double = 0
    @ViewBuilder let content: () -> Content

    private var clamped: Double { min(max(progress, 0), 1) }

    /// Ease-out growth to 102% size and vivid saturation peak, then smooth bounce back to 100%.
    static func growMetrics(for clamped: Double) -> (scale: Double, saturation: Double, opacity: Double) {
        let peakAt = 0.80
        if clamped <= peakAt {
            let t = clamped / peakAt
            let easeOut = 1.0 - pow(1.0 - t, 2.4)
            return (
                scale: 0.52 + 0.50 * easeOut,   // 0.52 → 1.02
                saturation: 0.72 + 0.56 * easeOut, // 0.72 → 1.28
                opacity: 0.58 + 0.42 * easeOut  // 0.58 → 1.00
            )
        } else {
            let t = (clamped - peakAt) / (1.0 - peakAt)
            let settle = t * t * (3.0 - 2.0 * t)
            return (
                scale: 1.02 - 0.02 * settle,
                saturation: 1.28 - 0.28 * settle,
                opacity: 1.0
            )
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        switch style {
        case .loadingBar:
            // Smooth liquid wave sweep + gentle glow & completion pulse instead of a hard straight line.
            let eased = 1.0 - pow(1.0 - clamped, 1.35)
            let wavePhase = animationTime * 4.2 + clamped * 5.0
            let finishPulse = clamped > 0.88 ? sin(((clamped - 0.88) / 0.12) * .pi) : 0.0
            let fillAlpha = solidBubble ? 1.0 : min(1.0, max(0.26, fillOpacity * 1.42))

            content()
                .opacity(solidBubble ? (0.86 + 0.14 * clamped) : (0.74 + 0.26 * clamped))
                .background {
                    ZStack(alignment: .leading) {
                        shape.fill(bubbleColor.opacity(solidBubble ? 0.30 : max(0.05, fillOpacity * 0.24)))

                        // Soft trailing wave layer for liquid depth
                        LiquidWaveFillShape(progress: min(1.0, eased + 0.025 * sin(eased * .pi)), phase: wavePhase - 1.1)
                            .fill(bubbleColor.opacity(fillAlpha * 0.45))

                        // Main liquid fill with a soft luminous gradient toward the leading crest
                        LiquidWaveFillShape(progress: eased, phase: wavePhase)
                            .fill(
                                LinearGradient(
                                    stops: [
                                        .init(color: bubbleColor.opacity(fillAlpha * 0.92), location: 0.0),
                                        .init(color: bubbleColor.opacity(fillAlpha), location: 0.78),
                                        .init(color: bubbleColor.opacity(min(1.0, fillAlpha * 1.15)), location: 1.0)
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .overlay {
                                // Subtle gliding sheen across the filled liquid
                                LinearGradient(
                                    colors: [.clear, Color.white.opacity(solidBubble ? 0.16 : 0.14), .clear],
                                    startPoint: UnitPoint(x: max(-0.4, eased - 0.35), y: 0.0),
                                    endPoint: UnitPoint(x: min(1.4, eased + 0.05), y: 1.0)
                                )
                                .mask(LiquidWaveFillShape(progress: eased, phase: wavePhase))
                            }
                    }
                    .clipShape(shape)
                    .overlay(
                        shape.strokeBorder(
                            bubbleColor.opacity((solidBubble ? 0.48 : 0.32) + 0.18 * finishPulse),
                            lineWidth: 1
                        )
                    )
                }
                .saturation(1.0 + 0.14 * finishPulse)
                .scaleEffect(1.0 + 0.014 * finishPulse, anchor: .center)
                .shadow(color: bubbleColor.opacity((solidBubble ? 0.26 : 0.18) * clamped), radius: 5 * clamped, y: 1)

        case .fadeIn:
            // Starts at 10% opacity → 100%, with a gentle upward float, focus sharpen, and color warm-up.
            let eased = 1.0 - pow(1.0 - clamped, 1.8)
            let blurClear = min(clamped / 0.72, 1.0)
            let blurRadius = (1.0 - blurClear) * (1.0 - blurClear) * 1.6
            let yOffset = (1.0 - eased) * 5.0
            let sat = 0.68 + 0.38 * eased - 0.06 * max(0, (clamped - 0.85) / 0.15)

            content()
                .background(shape.fill(bubbleColor.opacity(fillOpacity)))
                .opacity(0.10 + 0.90 * clamped)
                .blur(radius: blurRadius)
                .saturation(sat)
                .offset(y: yOffset)

        case .traceBorder:
            // Inner bubble opacity rises steadily as the border traces around, then floods full with a crisp glow.
            let traceEnd = 0.82
            let tracePhase = min(clamped / traceEnd, 1.0)
            let rawFill = max(0, (clamped - traceEnd) / (1.0 - traceEnd))
            let fillPhase = rawFill * rawFill * (3.0 - 2.0 * rawFill)
            let finishPop = sin(fillPhase * .pi)

            let innerLevel = 0.14 + 0.46 * tracePhase + 0.40 * fillPhase
            let interiorOpacity = solidBubble ? innerLevel : (fillOpacity * innerLevel)
            let textOpacity = solidBubble
                ? (0.55 + 0.25 * tracePhase + 0.20 * fillPhase)
                : (0.42 + 0.34 * tracePhase + 0.24 * fillPhase)

            content()
                .opacity(textOpacity)
                .background(shape.fill(bubbleColor.opacity(interiorOpacity)))
                .overlay(
                    shape.strokeBorder(bubbleColor.opacity(solidBubble ? 0.22 : 0.14), lineWidth: 1)
                )
                .overlay(
                    shape
                        .inset(by: 1)
                        .trim(from: 0, to: tracePhase)
                        .stroke(
                            bubbleColor.opacity(solidBubble ? max(0.35, 1.0 - fillPhase * 0.45) : max(0.18, 0.92 - fillPhase * 0.58)),
                            style: StrokeStyle(lineWidth: solidBubble ? 2.5 : 2, lineCap: .round, lineJoin: .round)
                        )
                )
                .saturation(1.0 + 0.18 * finishPop)
                .scaleEffect(1.0 + 0.012 * finishPop, anchor: .center)

        case .grow:
            let m = Self.growMetrics(for: clamped)
            content()
                .background(shape.fill(bubbleColor.opacity(fillOpacity)))
                .scaleEffect(m.scale, anchor: .bottomTrailing)
                .saturation(m.saturation)
                .opacity(m.opacity)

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

    /// Ease-out growth to 102% size and vivid saturation peak, then smooth bounce back to 100%.
    static func growMetrics(for clamped: Double) -> (scale: Double, saturation: Double, opacity: Double) {
        let peakAt = 0.80
        if clamped <= peakAt {
            let t = clamped / peakAt
            let easeOut = 1.0 - pow(1.0 - t, 2.4)
            return (
                scale: 0.52 + 0.50 * easeOut,   // 0.52 → 1.02
                saturation: 0.72 + 0.56 * easeOut, // 0.72 → 1.28
                opacity: 0.58 + 0.42 * easeOut  // 0.58 → 1.00
            )
        } else {
            let t = (clamped - peakAt) / (1.0 - peakAt)
            let settle = t * t * (3.0 - 2.0 * t)
            return (
                scale: 1.02 - 0.02 * settle,
                saturation: 1.28 - 0.28 * settle,
                opacity: 1.0
            )
        }
    }

    func body(content: Content) -> some View {
        switch style {
        case .loadingBar:
            content.opacity(0.50 + 0.50 * clamped)
        case .fadeIn:
            let eased = 1.0 - pow(1.0 - clamped, 1.8)
            content
                .opacity(0.10 + 0.90 * clamped)
                .offset(y: (1.0 - eased) * 4.0)
        case .traceBorder:
            let tracePhase = min(clamped / 0.82, 1.0)
            let fillPhase = max(0, (clamped - 0.82) / 0.18)
            content.opacity(0.24 + 0.46 * tracePhase + 0.30 * fillPhase)
        case .grow:
            let m = DelayedPromptBubble<EmptyView>.growMetrics(for: clamped)
            content
                .scaleEffect(m.scale, anchor: .bottomTrailing)
                .saturation(m.saturation)
                .opacity(m.opacity)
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
            let rawElapsed = max(0, context.date.timeIntervalSince(cycleStart))
            let elapsed = rawElapsed.truncatingRemainder(dividingBy: cycleLength)
            let progress = min(elapsed / previewDuration, 1.0)
            let remaining = max(0, Int(ceil(previewDuration - elapsed)))

            VStack(alignment: .trailing, spacing: 6) {
                DelayedPromptBubble(
                    style: style,
                    progress: progress,
                    bubbleColor: bubbleColor,
                    fillOpacity: fillOpacity,
                    cornerRadius: cornerRadius,
                    solidBubble: solidBubble,
                    animationTime: rawElapsed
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
            .padding(.vertical, 8)
            .padding(.trailing, 4)
        }
        .onChange(of: style) { _, _ in cycleStart = Date() }
        .onChange(of: durationSeconds) { _, _ in cycleStart = Date() }
    }
}
