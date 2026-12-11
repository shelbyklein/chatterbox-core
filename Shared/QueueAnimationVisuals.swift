import SwiftUI

/// One queued-prompt submission event used to drive composer & tray feedback animations.
struct QueueEnqueueEvent: Equatable, Identifiable {
    let id = UUID()
    let previewText: String
    let queueNumber: Int
    let style: QueueAnimationStyle

    static func make(text: String, attachmentCount: Int, nextCount: Int, style: QueueAnimationStyle = QueueAnimationPreference.style) -> QueueEnqueueEvent {
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        let label: String
        if !firstLine.isEmpty {
            label = firstLine.count > 48 ? String(firstLine.prefix(48)) + "\u{2026}" : firstLine
        } else if attachmentCount > 0 {
            label = attachmentCount == 1 ? "Attachment" : "\(attachmentCount) attachments"
        } else {
            label = "Queued prompt"
        }
        return QueueEnqueueEvent(previewText: label, queueNumber: max(1, nextCount), style: style)
    }
}

/// Flying pill / ticket-stub overlay placed over the stacked composer card when a prompt enters the queue.
struct QueueComposerFeedbackOverlay: View {
    let event: QueueEnqueueEvent?
    let accent: Color

    @State private var activeEvent: QueueEnqueueEvent?
    @State private var lifted = false
    @State private var faded = false
    @State private var clearTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let ev = activeEvent {
                switch ev.style {
                case .ghostLift:
                    HStack(spacing: 6) {
                        Image(systemName: "clock.fill")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(accent)
                        Text(ev.previewText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(.ultraThinMaterial)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(accent.opacity(0.16))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(accent.opacity(0.65), lineWidth: 1)
                            )
                    )
                    .shadow(color: accent.opacity(0.28), radius: 8, y: 4)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 16)
                    .scaleEffect(lifted ? 0.86 : 1.0)
                    .offset(y: lifted ? -56 : 0)
                    .opacity(faded ? 0 : 0.96)

                case .ticketStub:
                    HStack {
                        Spacer(minLength: 0)
                        HStack(spacing: 6) {
                            Text("#\(ev.queueNumber)")
                                .font(.caption2.weight(.heavy).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(accent))
                            Text(ev.previewText)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .frame(maxWidth: 180, alignment: .leading)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(.ultraThinMaterial)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(accent.opacity(0.14))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(accent.opacity(0.75), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                )
                        )
                        .shadow(color: .black.opacity(0.25), radius: 7, y: 3)
                        .rotationEffect(.degrees(lifted ? 0 : 3.5))
                        .scaleEffect(lifted ? 0.88 : 1.02)
                        .offset(x: lifted ? -10 : 12, y: lifted ? -56 : -8)
                        .opacity(faded ? 0 : 1)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 16)

                case .peekAndTuck, .shimmerCheck, .none:
                    EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .allowsHitTesting(false)
        .onChange(of: event?.id) { _, _ in
            guard let event, event.style == .ghostLift || event.style == .ticketStub else { return }
            play(event)
        }
        .onDisappear { clearTask?.cancel() }
    }

    private func play(_ event: QueueEnqueueEvent) {
        clearTask?.cancel()
        activeEvent = event
        lifted = false
        faded = false
        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            lifted = true
        }
        clearTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(210))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                faded = true
            }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            if activeEvent?.id == event.id {
                activeEvent = nil
            }
        }
    }
}

/// Luminous horizontal shimmer sweep across the queue tray for the `shimmerCheck` style.
struct QueueShimmerOverlay: View {
    let triggerID: UUID?
    let accent: Color
    @State private var phase: CGFloat = -1.2
    @State private var active = false

    var body: some View {
        GeometryReader { geo in
            if active {
                LinearGradient(
                    colors: [.clear, accent.opacity(0.32), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: max(80, geo.size.width * 0.45))
                .offset(x: phase * geo.size.width)
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .onChange(of: triggerID) { _, newID in
            guard newID != nil else { return }
            active = true
            phase = -0.6
            withAnimation(.easeOut(duration: 0.55)) {
                phase = 1.2
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(580))
                active = false
            }
        }
    }
}

/// Live interactive preview of the chosen `QueueAnimationStyle` inside Settings (Mac and iPhone/Duo).
struct QueueAnimationStylePreview: View {
    let style: QueueAnimationStyle
    let accent: Color

    @State private var count = 2
    @State private var event: QueueEnqueueEvent?
    @State private var pulse = false
    @State private var peeking = false
    @State private var shimmerID: UUID?
    @State private var checkFlash = false
    @State private var flashText: String?
    @State private var pendingTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            VStack(spacing: 0) {
                // Mini queue tray
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(pulse ? accent : .secondary)
                        Text("\(count) queued")
                            .font(.caption.weight(.semibold))
                            .contentTransition(.numericText())
                        if let flashText {
                            Text(flashText)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(accent)
                                .transition(.opacity.combined(with: .move(edge: .leading)))
                        }
                        Spacer()
                        Image(systemName: peeking ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)

                    if peeking {
                        Divider().opacity(0.4)
                        HStack(spacing: 6) {
                            Text("\(count)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .frame(width: 16, height: 16)
                                .background(Circle().fill(accent))
                            Text("Polish spacing on the Settings view")
                                .font(.caption)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(accent.opacity(0.14))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .background(accent.opacity(pulse ? 0.16 : 0.08))
                .overlay(QueueShimmerOverlay(triggerID: shimmerID, accent: accent))

                Divider().opacity(0.5)

                // Mini composer bar
                HStack(spacing: 8) {
                    Text("Polish spacing on the Settings view")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        triggerPreview()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: checkFlash ? "checkmark" : "clock.fill")
                                .font(.caption2.weight(.bold))
                            Text(checkFlash ? "Queued" : "Preview")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(checkFlash ? Color.green : accent))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(pulse ? accent.opacity(0.65) : Color.primary.opacity(0.12), lineWidth: pulse ? 1.5 : 1)
            )
            .scaleEffect(pulse ? 1.012 : 1.0)

            QueueComposerFeedbackOverlay(event: event, accent: accent)
        }
        .padding(.top, 2)
        .onChange(of: style) { _, _ in
            count = 2
            triggerPreview()
        }
        .onDisappear { pendingTask?.cancel() }
    }

    private func triggerPreview() {
        pendingTask?.cancel()
        let nextCount = count >= 5 ? 2 : count + 1
        let ev = QueueEnqueueEvent(previewText: "Polish spacing on the Settings view", queueNumber: nextCount, style: style)
        event = ev

        guard style != .none else {
            withAnimation(.snappy(duration: 0.18)) { count = nextCount }
            return
        }

        let impactDelay: UInt64 = (style == .ghostLift || style == .ticketStub) ? 160 : 0
        pendingTask = Task { @MainActor in
            if style == .shimmerCheck {
                withAnimation(.snappy(duration: 0.16)) { checkFlash = true }
            }
            if impactDelay > 0 {
                try? await Task.sleep(for: .milliseconds(impactDelay))
                guard !Task.isCancelled else { return }
            }
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                count = nextCount
                pulse = true
                flashText = style.flashText(for: nextCount)
                if style == .peekAndTuck { peeking = true }
            }
            if style == .shimmerCheck {
                shimmerID = ev.id
            }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) { pulse = false }
            if style == .shimmerCheck {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.18)) { checkFlash = false }
            }
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.24)) {
                peeking = false
                flashText = nil
            }
        }
    }
}
